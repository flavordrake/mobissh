#!/usr/bin/env python3
"""scripts/ios-fix-ghostty-framework.py - make ghostty.framework App Store valid (#1317).

libghostty (hosted, Dart build hook) ships a prebuilt Zig-linked dylib; Flutter wraps it in
Runner.app/Frameworks/ghostty.framework. App Store Connect rejects that bundle at export:
  1. "does not support the minimum OS Version specified in the Info.plist": the dylib's
     LC_BUILD_VERSION minos is 17.0 while the framework Info.plist says 13.0 and the app 16.0.
  2. "encryption info in LC_ENCRYPTION_INFO ... missing or invalid": Zig's linker never emits
     LC_ENCRYPTION_INFO_64, Apple's ld always does for iOS images.
No libghostty release ships a static archive or an App-Store-clean iOS binary, and no Apple tool
adds LC_ENCRYPTION_INFO to an existing image, so this rewrites the Mach-O header in place:
  - LC_BUILD_VERSION minos is lowered to the app's MinimumOSVersion (a pure VT library links
    only libSystem; lowering the floor is safe),
  - an LC_ENCRYPTION_INFO_64 with cryptid 0 (what Apple's ld writes for an unencrypted build;
    the App Store encrypts at distribution) is appended in the header padding, covering __TEXT
    from the second 16KB page like ld does,
  - the framework Info.plist MinimumOSVersion is set to the same value.
Run it on the .app inside the archive BEFORE export (export re-signs, so the
ad-hoc signature Flutter leaves on the framework going stale is harmless). Idempotent. Device
(platform IOS) binaries only; simulator and non-Mach-O inputs are left alone.

Usage: ios-fix-ghostty-framework.py <Runner.app> | --self-test
Python 3.9 compatible (the Mac's /usr/bin/python3).
"""
import os
import plistlib
import struct
import sys
import tempfile

MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19
LC_ENCRYPTION_INFO_64 = 0x2C
LC_BUILD_VERSION = 0x32
PLATFORM_IOS = 2
HEADER = 32
CRYPT_PAGE = 16384
ENC_SIZE = 24


def parse_ver(s):
    parts = [int(p) for p in s.split(".")] + [0, 0]
    return (parts[0] << 16) | (parts[1] << 8) | parts[2]


def fix_macho(data, min_os):
    """Return (new_bytes or None if unchanged, list of change notes). Raises ValueError.
    Accepts a thin image or Flutter's single-arch fat wrapper (lipo output)."""
    if data[:4] == b"\xca\xfe\xba\xbe":
        if struct.unpack_from(">I", data, 4)[0] != 1:
            raise ValueError("fat binary with more than one architecture")
        offset, size = struct.unpack_from(">II", data, 16)
        new, notes = _fix_thin(data[offset:offset + size], min_os)
        if new is None:
            return None, notes
        return data[:offset] + new + data[offset + size:], notes
    return _fix_thin(data, min_os)


def _fix_thin(data, min_os):
    b = bytearray(data)
    if len(b) < HEADER or struct.unpack_from("<I", b, 0)[0] != MH_MAGIC_64:
        raise ValueError("not a thin 64-bit little-endian Mach-O")
    ncmds, sizeofcmds = struct.unpack_from("<II", b, 16)
    off, build_off, has_enc, text = HEADER, None, False, None
    first_content = len(b)
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", b, off)
        if cmd == LC_BUILD_VERSION:
            build_off = off
        elif cmd == LC_ENCRYPTION_INFO_64:
            has_enc = True
        # An LC_CODE_SIGNATURE (Flutter ad-hoc signs the wrapper) goes stale on patching; export
        # re-signs every embedded framework with --force, so it is left alone.
        elif cmd == LC_SEGMENT_64:
            name = bytes(b[off + 8:off + 24]).rstrip(b"\0")
            fileoff, filesize = struct.unpack_from("<QQ", b, off + 40)
            if name == b"__TEXT":
                text = (fileoff, filesize)
            nsects = struct.unpack_from("<I", b, off + 64)[0]
            for i in range(nsects):
                soff = struct.unpack_from("<I", b, off + 72 + i * 80 + 48)[0]
                if soff:
                    first_content = min(first_content, soff)
        off += size
    if build_off is None or struct.unpack_from("<I", b, build_off + 8)[0] != PLATFORM_IOS:
        return None, ["not an iOS device image: skipped"]
    notes = []
    want = parse_ver(min_os)
    if struct.unpack_from("<I", b, build_off + 12)[0] > want:
        struct.pack_into("<I", b, build_off + 12, want)
        notes.append("minos -> %s" % min_os)
    if not has_enc:
        if text is None or text[0] != 0:
            raise ValueError("no __TEXT segment at file offset 0")
        end = HEADER + sizeofcmds
        if end + ENC_SIZE > first_content or any(b[end:end + ENC_SIZE]):
            raise ValueError("no room for LC_ENCRYPTION_INFO_64 in the header padding")
        cryptsize = (text[1] - CRYPT_PAGE) // CRYPT_PAGE * CRYPT_PAGE
        if cryptsize <= 0:
            raise ValueError("__TEXT too small for a 16KB-aligned crypt range")
        struct.pack_into("<IIIIII", b, end, LC_ENCRYPTION_INFO_64, ENC_SIZE, CRYPT_PAGE, cryptsize, 0, 0)
        struct.pack_into("<II", b, 16, ncmds + 1, sizeofcmds + ENC_SIZE)
        notes.append("added LC_ENCRYPTION_INFO_64 cryptid 0 (cryptoff %d cryptsize %d)" % (CRYPT_PAGE, cryptsize))
    return (bytes(b) if notes else None), notes


def fix_framework(fw, min_os):
    binary = os.path.join(fw, "ghostty")
    plist = os.path.join(fw, "Info.plist")
    with open(binary, "rb") as f:
        data = f.read()
    new, notes = fix_macho(data, min_os)
    if new is not None:
        with open(binary, "wb") as f:
            f.write(new)
    with open(plist, "rb") as f:
        info = plistlib.load(f)
    if info.get("MinimumOSVersion") != min_os:
        info["MinimumOSVersion"] = min_os
        with open(plist, "wb") as f:
            plistlib.dump(info, f, fmt=plistlib.FMT_XML)
        notes.append("Info.plist MinimumOSVersion -> %s" % min_os)
    return notes


def fix_app(app):
    with open(os.path.join(app, "Info.plist"), "rb") as f:
        min_os = plistlib.load(f)["MinimumOSVersion"]
    fw = os.path.join(app, "Frameworks", "ghostty.framework")
    if not os.path.isdir(fw):
        raise ValueError("no ghostty.framework in %s" % app)
    notes = fix_framework(fw, min_os)
    for n in notes or ["already valid"]:
        print("ghostty.framework: " + n)


def synthetic_dylib(platform=PLATFORM_IOS, minos=parse_ver("17.0")):
    """A minimal arm64 dylib shaped like the Zig output: header padding, no encryption command."""
    text_size = 5 * CRYPT_PAGE
    img = bytearray(text_size)
    seg = struct.pack("<II16sQQQQiiII", LC_SEGMENT_64, 72 + 80, b"__TEXT", 0, text_size, 0, text_size, 5, 5, 1, 0)
    sect = struct.pack("<16s16sQQIIIIIIII", b"__text", b"__TEXT", 0x4000, 16, 0x4000, 4, 0, 0, 0x80000400, 0, 0, 0)
    build = struct.pack("<IIIIIIII", LC_BUILD_VERSION, 24, platform, minos, parse_ver("18.5"), 0, 0, 0)[:24]
    cmds = seg + sect + build
    struct.pack_into("<IiiIIIII", img, 0, MH_MAGIC_64, 0x0100000C, 0, 6, 2, len(cmds), 0, 0)
    img[HEADER:HEADER + len(cmds)] = cmds
    return bytes(img)


def self_test():
    new, notes = fix_macho(synthetic_dylib(), "16.0")
    assert new is not None and len(notes) == 2, notes
    ncmds, size = struct.unpack_from("<II", new, 16)
    assert ncmds == 3, ncmds
    enc = HEADER + size - ENC_SIZE
    assert struct.unpack_from("<IIIIII", new, enc) == (LC_ENCRYPTION_INFO_64, 24, 16384, 4 * 16384, 0, 0)
    build = HEADER + 72 + 80
    assert struct.unpack_from("<I", new, build + 12)[0] == parse_ver("16.0")
    again, notes2 = fix_macho(new, "16.0")
    assert again is None and notes2 == [], notes2
    sim, notes3 = fix_macho(synthetic_dylib(platform=7), "16.0")
    assert sim is None and "skipped" in notes3[0]
    keep, _ = fix_macho(synthetic_dylib(minos=parse_ver("15.0")), "16.0")
    assert struct.unpack_from("<I", keep, build + 12)[0] == parse_ver("15.0"), "never raises minos"
    thin = synthetic_dylib()
    fat = b"\xca\xfe\xba\xbe" + struct.pack(">IIIIII", 1, 0x0100000C, 0, CRYPT_PAGE, len(thin), 14)
    fat = fat.ljust(CRYPT_PAGE, b"\0") + thin
    fixed, _ = fix_macho(fat, "16.0")
    assert fixed[:CRYPT_PAGE] == fat[:CRYPT_PAGE] and fixed[CRYPT_PAGE:] == new, "fat wrapper patched in place"
    with tempfile.TemporaryDirectory() as d:
        app = os.path.join(d, "Runner.app")
        fw = os.path.join(app, "Frameworks", "ghostty.framework")
        os.makedirs(fw)
        with open(os.path.join(app, "Info.plist"), "wb") as f:
            plistlib.dump({"MinimumOSVersion": "16.0"}, f)
        with open(os.path.join(fw, "Info.plist"), "wb") as f:
            plistlib.dump({"MinimumOSVersion": "13.0", "CFBundleExecutable": "ghostty"}, f)
        with open(os.path.join(fw, "ghostty"), "wb") as f:
            f.write(synthetic_dylib())
        fix_app(app)
        with open(os.path.join(fw, "Info.plist"), "rb") as f:
            assert plistlib.load(f)["MinimumOSVersion"] == "16.0"
    print("self-test ok")


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        self_test()
    elif len(sys.argv) == 2:
        try:
            fix_app(sys.argv[1])
        except (ValueError, OSError, KeyError) as e:
            print("ios-fix-ghostty-framework: %s" % e, file=sys.stderr)
            sys.exit(1)
    else:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
