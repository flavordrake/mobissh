'use strict';
// scripts/testflight.sh + scripts/asc.py: hub, ssh, rsync and the asc tool are stubbed;
// nothing here contacts the Mac, the hub or App Store Connect.
const { test, beforeEach } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const ROOT = path.resolve(__dirname, '..', '..');
const SCRIPT = path.join(ROOT, 'scripts', 'testflight.sh');
const ASC = path.join(ROOT, 'scripts', 'asc.py');
const TOKEN = 'TOKSECRET123';
const P8 = 'P8-SECRET-MARKER-9f3a';

let tmp;
let binDir;
let out;
let calls;
let stdinLog;
let pubspec;

function stub(name, body) {
  fs.writeFileSync(path.join(binDir, name), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
}

// asc stub: exit code per ASC_RC; preflight prints the identifiers, p8 prints the marker.
function ascStub(rc) {
  stub('asc', `echo "asc $*" >> "${calls}"
cat > /dev/null
case "$1" in
  preflight) if [ ${rc} -eq 0 ]; then printf 'key_id=KID1\\nissuer_id=ISS1\\nteam_id=TEAM123\\n'; else echo "stub failure" >&2; fi; exit ${rc};;
  p8) printf '%s' '${P8}';;
esac`);
}

function run(args, env = {}) {
  return spawnSync(SCRIPT, args, {
    encoding: 'utf8',
    env: {
      ...process.env,
      PATH: `${binDir}:${process.env.PATH}`,
      TESTFLIGHT_OUT: out,
      TESTFLIGHT_PUBSPEC: pubspec,
      ASC_TOOL: path.join(binDir, 'asc'),
      ...env,
    },
  });
}

function logs() {
  const parts = [];
  for (const f of fs.readdirSync(out)) parts.push(fs.readFileSync(path.join(out, f), 'utf8'));
  return parts.join('\n');
}

beforeEach(() => {
  tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'testflight-'));
  binDir = path.join(tmp, 'bin');
  out = path.join(tmp, 'out');
  calls = path.join(tmp, 'calls.log');
  stdinLog = path.join(tmp, 'ssh-stdin.log');
  pubspec = path.join(tmp, 'pubspec.yaml');
  fs.mkdirSync(binDir);
  fs.writeFileSync(pubspec, 'name: x\nversion: 0.1.14-dev+212\n');
  stub('hub', `echo "hub $*" >> "${calls}"
case "$1" in
  secret) echo '{"APPSTORE_CONNECT_KEY_P8":"${P8}"}';;
  *) echo ${TOKEN};;
esac`);
  stub('ssh', `echo "ssh $*" >> "${calls}"; env >> "${calls}"
cat >> "${stdinLog}"
echo remote-ok`);
  stub('rsync', `echo "rsync $*" >> "${calls}"`);
  ascStub(0);
});

test('bash -n is clean', () => {
  const r = spawnSync('bash', ['-n', SCRIPT], { encoding: 'utf8' });
  assert.strictEqual(r.status, 0, r.stderr);
});

test('dry-run prints the steps in order and contacts nothing', () => {
  const r = run(['--dry-run']);
  assert.strictEqual(r.status, 0, r.stdout + r.stderr);
  const s = r.stdout;
  const idx = ['1. preflight', '2. sync', '3. archive', '4. export+upload'].map((m) => s.indexOf(m));
  assert.ok(idx.every((i) => i >= 0), s);
  assert.deepStrictEqual([...idx].sort((a, b) => a - b), idx);
  assert.ok(!fs.existsSync(calls), 'dry-run must not call hub/ssh/rsync/asc');
});

test('build number comes from +B and the stage is stripped', () => {
  const r = run([]);
  assert.strictEqual(r.status, 0, r.stdout + r.stderr);
  const log = fs.readFileSync(calls, 'utf8');
  assert.match(log, /--build-name 0\.1\.14 --build-number 212/);
  assert.doesNotMatch(log, /build-name 0\.1\.14-dev/);
  assert.match(fs.readFileSync(path.join(out, 'summary.txt'), 'utf8'), /version 0\.1\.14 build 212/);
});

test('full run: tokens lead every remote call, order is preflight, sync, archive, export', () => {
  const r = run([]);
  assert.strictEqual(r.status, 0, r.stdout + r.stderr);
  const lines = fs.readFileSync(calls, 'utf8').split('\n');
  const sshLines = lines.filter((l) => l.startsWith('ssh '));
  assert.strictEqual(sshLines.length, 3, 'mkdir, archive, export');
  for (const l of sshLines) assert.match(l, new RegExp(`RELAYGENT_CAPTOKEN=${TOKEN} `));
  assert.ok(lines.some((l) => l.includes(`--rsync-path=RELAYGENT_CAPTOKEN=${TOKEN} rsync`)));
  const order = ['asc preflight', 'rsync ', 'xcodebuild archive', '-exportArchive'].map((m) => lines.findIndex((l) => l.includes(m)));
  assert.ok(order.every((i) => i >= 0), order.join());
  assert.deepStrictEqual([...order].sort((a, b) => a - b), order);
  const exp = sshLines[2];
  assert.match(exp, /-authenticationKeyPath/);
  assert.match(exp, /-authenticationKeyID KID1 -authenticationKeyIssuerID ISS1/);
  assert.match(exp, /s\/__TEAM_ID__\/TEAM123\//);
  assert.match(exp, /trap "rm -rf \$K" EXIT/);
  assert.match(exp, /umask 077/);
});

test('the .p8 reaches only the export ssh stdin, never argv, env or logs', () => {
  const r = run([]);
  assert.strictEqual(r.status, 0, r.stdout + r.stderr);
  assert.ok(fs.readFileSync(stdinLog, 'utf8').includes(P8), 'key piped to the export call');
  assert.ok(!fs.readFileSync(calls, 'utf8').includes(P8), 'key in argv/env of a stubbed call');
  assert.ok(!(r.stdout + r.stderr).includes(P8));
  assert.ok(!logs().includes(P8), 'key in results dir');
  assert.ok(!logs().includes(TOKEN), 'token in results dir');
});

test('401 preflight stops before any Mac call and names the owner action', () => {
  ascStub(3);
  const r = run([]);
  assert.notStrictEqual(r.status, 0);
  const log = fs.readFileSync(calls, 'utf8');
  assert.match(log, /asc preflight/);
  assert.doesNotMatch(log, /^(hub acquire|ssh|rsync)/m);
  assert.strictEqual(log.split('\n').filter((l) => l.startsWith('asc preflight')).length, 1, 'no retry loop');
  assert.match(r.stdout, /Team key with the Admin role/);
  assert.match(r.stdout, /vault/);
});

test('missing app record stops before any Mac call and names the bundle id', () => {
  ascStub(4);
  const r = run([]);
  assert.notStrictEqual(r.status, 0);
  assert.doesNotMatch(fs.readFileSync(calls, 'utf8'), /^(hub acquire|ssh|rsync)/m);
  assert.match(r.stdout, /create the app in App Store Connect with bundle id dev\.flavordrake\.mobissh/);
});

test('asc.py self-test (JWT ES256 signature, 401/403/no-app/ok against a local server)', (t) => {
  const probe = spawnSync('python3', ['-I', '-c', 'import cryptography'], { encoding: 'utf8' });
  if (probe.status !== 0) {
    t.skip('SKIPPED LOUDLY: python3 cryptography is not installed; asc.py cannot sign ES256');
    return;
  }
  const r = spawnSync(ASC, ['--self-test'], { encoding: 'utf8' });
  assert.strictEqual(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, /self-test ok/);
});

test('ios-fix-ghostty-framework.py self-test (minos, LC_ENCRYPTION_INFO_64, fat wrapper, plist)', () => {
  const r = spawnSync(path.join(ROOT, 'scripts', 'ios-fix-ghostty-framework.py'), ['--self-test'], { encoding: 'utf8' });
  assert.strictEqual(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, /self-test ok/);
});

test('the archive step patches ghostty.framework before export and prints the evidence', () => {
  const r = run([]);
  assert.strictEqual(r.status, 0, r.stdout + r.stderr);
  const lines = fs.readFileSync(calls, 'utf8').split('\n');
  const arch = lines.find((l) => l.includes('xcodebuild archive'));
  assert.match(arch, /ios-fix-ghostty-framework\.py .*Runner\.app/);
  assert.match(arch, /otool -l .*ghostty\.framework\/ghostty/);
  assert.ok(arch.indexOf('xcodebuild archive') < arch.indexOf('ios-fix-ghostty-framework'));
});
