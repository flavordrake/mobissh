#!/usr/bin/env bash
# scripts/mac/build-libghostty-vt-ios.sh - App Store valid ghostty.framework binary (#1317, #1331).
# Runs ON the Mac (testflight.sh calls it in the archive step); authored on fd-dev.
#
# Why: libghostty 0.0.9 ships its iOS device dylib linked by Zig, which places __text at file
# offset 3824 inside the first 16KB page. App Store Connect rejects that ("Mismatched Encryption
# Extents"); Apple's ld pads so __text and cryptoff are both 16384. A header patch cannot move
# code, so this builds libghostty-vt as a STATIC archive from the same Ghostty commit the
# package pins (ghostty.version) and links it into a dylib with Apple's toolchain.
#
# Usage:
#   build-libghostty-vt-ios.sh build               fetch pinned Zig + Ghostty source, build the
#                                                  static lib, clang-link $WORK/out/ghostty
#   build-libghostty-vt-ios.sh install <Runner.app>  swap the Apple-linked binary into
#                                                  Frameworks/ghostty.framework of an archived app
# Idempotent: downloads, the extracted trees and the built dylib are cached under $WORK and
# reused while the pins below are unchanged.
# Env: LIBGHOSTTY_WORK (default ~/code/mobissh-libghostty), IOS_MIN (default 16.0)
set -euo pipefail

# Pins. GHOSTTY_REV must equal libghostty's ghostty.version (test/infra/libghostty-pins.test.js
# checks it against the pub cache); ZIG_VERSION is Ghostty's minimum_zig_version at that commit.
GHOSTTY_REV="10c6121458c8a03e7b7804c00291292d7a811ecf"
GHOSTTY_SHA256="76eb264ee3cb01215957533b17f6a394d4b384b52c6a36ac3cd4a0e7c59762fb"
ZIG_VERSION="0.15.2"
ZIG_SHA256="3cc2bab367e185cdfb27501c4b30b1b0653c28d9f73df8dc91488e66ece5fa6b"

WORK="${LIBGHOSTTY_WORK:-$HOME/code/mobissh-libghostty}"
IOS_MIN="${IOS_MIN:-16.0}"
OUT="${WORK}/out"
# Bump SCRIPT_REV when the build/link steps below change: it invalidates the cached dylib.
SCRIPT_REV="2"
STAMP="${GHOSTTY_REV} ${ZIG_VERSION} ${IOS_MIN} ${SCRIPT_REV}"

log() { echo "> [libghostty-ios] $*"; }
die() { echo "! [libghostty-ios] $*" >&2; exit 1; }

# fetch_verified <url> <sha256> <dest>: download once, always verify.
fetch_verified() {
  mkdir -p "$(dirname "$3")"
  if [[ ! -f "$3" ]]; then
    curl -fsSL -m 600 -o "$3.part" "$1"
    mv "$3.part" "$3"
  fi
  local got
  got="$(shasum -a 256 "$3" | cut -d' ' -f1)"
  if [[ "$got" != "$2" ]]; then
    rm -f "$3"
    die "checksum mismatch for $1 (want $2, got $got)"
  fi
}

# unpack <tarball> <dir> [tar flags]: extract once (marker file), stripping the top directory.
unpack() {
  if [[ ! -f "$2/.unpacked" ]]; then
    rm -rf "$2"
    mkdir -p "$2"
    tar -xf "$1" -C "$2" --strip-components=1
    touch "$2/.unpacked"
  fi
}

# Zig 0.15.2 links its own build runner against the HOST macOS SDK, and every installed SDK
# (26.x, 27.x) lists libSystem for arm64e only, so the link dies with "undefined symbol: _abort"
# and friends. An `xcrun` shim, first on PATH for the zig build only, fails the macOS
# `--show-sdk-path` query so Zig falls back to its own bundled libSystem stub for the runner;
# everything else (the iPhoneOS SDK, clang) goes to the real xcrun. Rejected: installing an
# older Xcode (shared host) or a newer Zig (Ghostty pins 0.15.2 at this commit).
host_sdk_shim() {
  mkdir -p "${WORK}/shims"
  printf '%s\n' '#!/bin/sh' \
    'case " $* " in *" --show-sdk-path "*) case " $* " in *" iphoneos "*|*" iphonesimulator "*) ;; *) exit 1 ;; esac ;; esac' \
    'exec /usr/bin/xcrun "$@"' > "${WORK}/shims/xcrun"
  chmod +x "${WORK}/shims/xcrun"
}

# The pinned build always builds the Zig-linked shared libghostty-vt too, and its libcxx
# sub-compile fails against the iOS 27 SDK headers (INFINITY undeclared). We only want the static
# archive, so drop the one line that installs the shared lib. Fails if the line is not exactly
# there, so a pin bump cannot silently skip this.
skip_shared_lib() {
  local f="$1/build.zig" line='    libghostty_vt_shared.install(b.getInstallStep());'
  # Zig rejects an unused local, hence `_ =` instead of just deleting the call.
  local repl='    _ = libghostty_vt_shared;'
  if grep -qxF "$repl" "$f"; then return 0; fi
  [[ "$(grep -cxF "$line" "$f")" == "1" ]] || die "build.zig has no single shared-lib install line: re-check the pin"
  sed -i '' "s|^    libghostty_vt_shared\.install(b\.getInstallStep());\$|${repl}|" "$f"
}

build() {
  if [[ -f "${OUT}/ghostty" && "$(cat "${OUT}/stamp" 2>/dev/null)" == "$STAMP" ]]; then
    log "cached: ${OUT}/ghostty ($STAMP)"
    return 0
  fi
  fetch_verified "https://ziglang.org/download/${ZIG_VERSION}/zig-aarch64-macos-${ZIG_VERSION}.tar.xz" "$ZIG_SHA256" "${WORK}/dl/zig-${ZIG_VERSION}.tar.xz"
  fetch_verified "https://github.com/ghostty-org/ghostty/archive/${GHOSTTY_REV}.tar.gz" "$GHOSTTY_SHA256" "${WORK}/dl/ghostty-${GHOSTTY_REV}.tar.gz"
  unpack "${WORK}/dl/zig-${ZIG_VERSION}.tar.xz" "${WORK}/zig-${ZIG_VERSION}"
  unpack "${WORK}/dl/ghostty-${GHOSTTY_REV}.tar.gz" "${WORK}/ghostty-${GHOSTTY_REV}"
  local zig="${WORK}/zig-${ZIG_VERSION}/zig"
  [[ "$("$zig" version)" == "$ZIG_VERSION" ]] || die "zig version is not ${ZIG_VERSION}"

  # The same invocation libghostty's compile-from-source hook uses, but only the static archive
  # (libghostty-vt.a) is built; no Zig-linked dylib. Target carries the iOS floor so the objects
  # are not tagged newer than the link.
  log "zig build (Ghostty ${GHOSTTY_REV:0:12}, zig ${ZIG_VERSION}, aarch64-ios.${IOS_MIN})"
  rm -rf "${WORK}/zig-out"
  host_sdk_shim
  skip_shared_lib "${WORK}/ghostty-${GHOSTTY_REV}"
  (cd "${WORK}/ghostty-${GHOSTTY_REV}" && PATH="${WORK}/shims:${PATH}" ZIG_GLOBAL_CACHE_DIR="${WORK}/zig-cache" "$zig" build -Demit-lib-vt=true -Dtarget="aarch64-ios.${IOS_MIN}" -p "${WORK}/zig-out" --release=fast)
  local archive="${WORK}/zig-out/lib/libghostty-vt.a"
  [[ -f "$archive" ]] || die "zig build did not produce ${archive}"

  # Only the C API is exported (ghostty_*): the archive also bundles compiler-rt/ubsan helpers
  # that the prebuilt dylib never needed to expose.
  log "link with Apple's toolchain (arm64-apple-ios${IOS_MIN})"
  mkdir -p "$OUT"
  xcrun --sdk iphoneos clang -dynamiclib -target "arm64-apple-ios${IOS_MIN}" \
    -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" \
    -Wl,-all_load "$archive" \
    -Wl,-exported_symbol,'_ghostty_*' \
    -install_name @rpath/ghostty.framework/ghostty \
    -o "${OUT}/ghostty"
  echo "$STAMP" > "${OUT}/stamp"
  log "built ${OUT}/ghostty"
}

# exported <binary>: the exported _ghostty_* symbol names, sorted.
exported() { nm -gU "$1" | awk '$2 ~ /^[TDSBtdsb]$/ && $3 ~ /^_ghostty_/ {print $3}' | sort -u; }

install_into() {
  local app="$1" fw gbin new want
  fw="${app}/Frameworks/ghostty.framework"
  gbin="${fw}/ghostty"
  [[ -f "$gbin" ]] || die "no ${gbin}"
  new="${OUT}/ghostty"
  [[ -f "$new" ]] || die "no ${new}: run build first"
  want="$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "${app}/Info.plist")"

  # Symbol parity: every ghostty_* symbol of the binary being replaced must still be exported.
  local oldsyms newsyms missing
  oldsyms="$(mktemp)"; newsyms="$(mktemp)"
  exported "$gbin" > "$oldsyms"
  exported "$new" > "$newsyms"
  if [[ ! -s "$oldsyms" ]]; then
    die "no ghostty_* symbols in the prebuilt ${gbin}: refusing to compare against nothing"
  fi
  missing="$(comm -23 "$oldsyms" "$newsyms")"
  log "symbols: prebuilt $(wc -l < "$oldsyms" | tr -d ' ') ghostty_*, new $(wc -l < "$newsyms" | tr -d ' ')"
  if [[ -n "$missing" ]]; then
    echo "$missing" >&2
    rm -f "$oldsyms" "$newsyms"
    die "new dylib is missing the symbols above"
  fi
  rm -f "$oldsyms" "$newsyms"

  # Keep the framework's install name (Flutter rewrote it), swap the binary, then fix the
  # framework Info.plist floor and re-sign ad hoc (export re-signs with the real identity).
  local id
  id="$(otool -D "$gbin" | tail -n1)"
  cp "$new" "$gbin"
  install_name_tool -id "$id" "$gbin"
  /usr/libexec/PlistBuddy -c "Set :MinimumOSVersion ${want}" "${fw}/Info.plist"
  codesign --force --sign - "$gbin"
  codesign --force --sign - "$fw"
  codesign --verify --strict "$fw"
  log "installed Apple-linked binary into ${fw} (MinimumOSVersion ${want})"
}

# verify_layout <binary>: the App Store Connect checks, from the binary itself.
verify_layout() {
  local bin="$1" l text_off crypt
  l="$(otool -l "$bin")"
  text_off="$(awk '/sectname __text/ {f=1} f && /offset/ {print $2; exit}' <<< "$l")"
  crypt="$(awk '/LC_ENCRYPTION_INFO_64/ {f=1} f && /cryptoff|cryptsize|cryptid/ {printf "%s=%s ", $1, $2} f && /cryptid/ {exit}' <<< "$l")"
  log "__text offset ${text_off}; ${crypt}"
  echo "$l" | grep -A5 LC_BUILD_VERSION
  [[ "$text_off" == "16384" ]] || die "__text is at ${text_off}, expected 16384"
  [[ "$crypt" == *"cryptoff=16384"* && "$crypt" == *"cryptid=0"* ]] || die "unexpected LC_ENCRYPTION_INFO_64: ${crypt}"
}

case "${1:-}" in
  build) build; verify_layout "${OUT}/ghostty" ;;
  install) [[ $# -eq 2 ]] || die "usage: install <Runner.app>"; build; install_into "$2"; verify_layout "$2/Frameworks/ghostty.framework/ghostty" ;;
  *) echo "usage: $0 build | install <Runner.app>" >&2; exit 2 ;;
esac
