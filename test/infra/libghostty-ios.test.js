'use strict';
// scripts/mac/build-libghostty-vt-ios.sh runs on the Mac. Here: pins, usage, the checksum guard,
// the build cache and the layout verification, with curl/shasum/otool stubbed (no Mac, no network).
const { test, beforeEach } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const ROOT = path.resolve(__dirname, '..', '..');
const SCRIPT = path.join(ROOT, 'scripts', 'mac', 'build-libghostty-vt-ios.sh');
const src = fs.readFileSync(SCRIPT, 'utf8');
const pin = (name) => src.match(new RegExp(`^${name}="([^"]+)"`, 'm'))[1];

let tmp;
let binDir;
let work;

function stub(name, body) {
  fs.writeFileSync(path.join(binDir, name), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
}

function run(args) {
  return spawnSync(SCRIPT, args, {
    encoding: 'utf8',
    env: { ...process.env, PATH: `${binDir}:${process.env.PATH}`, LIBGHOSTTY_WORK: work },
  });
}

// otool -l output shaped like Apple's ld: __text at `textOff`, encryption info at 16384.
function otoolStub(textOff) {
  stub('otool', `cat <<'EOF'
Section
  sectname __text
   segname __TEXT
      addr 0x0000000000004000
      size 0x00000000000a0000
    offset ${textOff}
      cmd LC_ENCRYPTION_INFO_64
  cmdsize 24
 cryptoff 16384
cryptsize 1228800
  cryptid 0
      cmd LC_BUILD_VERSION
 platform 2
    minos 16.0
EOF`);
}

beforeEach(() => {
  tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'libghostty-ios-'));
  binDir = path.join(tmp, 'bin');
  work = path.join(tmp, 'work');
  fs.mkdirSync(binDir);
});

test('the Ghostty pin equals the commit libghostty 0.0.9 builds from (ghostty.version)', (t) => {
  const cached = path.join(os.homedir(), '.pub-cache', 'hosted', 'pub.dev', 'libghostty-0.0.9', 'ghostty.version');
  if (!fs.existsSync(cached)) {
    t.skip('SKIPPED LOUDLY: libghostty 0.0.9 is not in the pub cache, so the pin was not compared');
    return;
  }
  assert.strictEqual(pin('GHOSTTY_REV'), fs.readFileSync(cached, 'utf8').trim());
});

test('pins are full commit and sha256 values', () => {
  assert.match(pin('GHOSTTY_REV'), /^[0-9a-f]{40}$/);
  assert.match(pin('GHOSTTY_SHA256'), /^[0-9a-f]{64}$/);
  assert.match(pin('ZIG_SHA256'), /^[0-9a-f]{64}$/);
  assert.match(pin('ZIG_VERSION'), /^\d+\.\d+\.\d+$/);
});

test('no subcommand prints usage and exits 2', () => {
  const r = run([]);
  assert.strictEqual(r.status, 2);
  assert.match(r.stderr, /usage:/);
});

test('a download whose checksum differs is rejected and removed before anything is built', () => {
  stub('curl', 'for last; do :; done; while [ "$1" != "-o" ]; do shift; done; echo tampered > "$2"');
  stub('shasum', 'echo 0000000000000000000000000000000000000000000000000000000000000000  "$3"');
  stub('zig', 'echo "zig must not run" >&2; exit 99');
  const r = run(['build']);
  assert.notStrictEqual(r.status, 0);
  assert.match(r.stderr, /checksum mismatch/);
  assert.ok(!fs.existsSync(path.join(work, 'dl', `zig-${pin('ZIG_VERSION')}.tar.xz`)), 'bad download removed');
  assert.doesNotMatch(r.stderr, /zig must not run/);
});

function cachedBuild(textOff) {
  const out = path.join(work, 'out');
  fs.mkdirSync(out, { recursive: true });
  fs.writeFileSync(path.join(out, 'ghostty'), 'dylib');
  fs.writeFileSync(path.join(out, 'stamp'), `${pin('GHOSTTY_REV')} ${pin('ZIG_VERSION')} 16.0 ${pin('SCRIPT_REV')}\n`);
  stub('curl', 'echo "curl must not run" >&2; exit 99');
  otoolStub(textOff);
}

test('a built dylib with an unchanged pin is reused without downloading or building', () => {
  cachedBuild(16384);
  const r = run(['build']);
  assert.strictEqual(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, /cached:/);
  assert.match(r.stdout, /__text offset 16384; cryptoff=16384 cryptsize=1228800 cryptid=0/);
});

test('a binary whose __text is not at 16384 fails the layout check', () => {
  cachedBuild(3824);
  const r = run(['build']);
  assert.notStrictEqual(r.status, 0);
  assert.match(r.stderr, /__text is at 3824, expected 16384/);
});

test('a changed pin invalidates the cached dylib', () => {
  cachedBuild(16384);
  fs.writeFileSync(path.join(work, 'out', 'stamp'), 'old-rev 0.14.0 16.0\n');
  stub('curl', 'echo "curl called" >&2; exit 22');
  const r = run(['build']);
  assert.notStrictEqual(r.status, 0);
  assert.doesNotMatch(r.stdout, /cached:/);
});
