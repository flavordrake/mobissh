'use strict';
// scripts/ios-check.sh: the fd-dev driver for the iOS simulator check on the fleet Mac.
// hub, ssh and rsync are stubbed via PATH; the real Mac is only reachable by the script itself.
const { test, beforeEach } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const ROOT = path.resolve(__dirname, '..', '..');
const SCRIPT = path.join(ROOT, 'scripts', 'ios-check.sh');
const TOKEN = 'TOKSECRET123';

let tmp;
let binDir;
let out;
let calls;

function stub(name, body) {
  fs.writeFileSync(path.join(binDir, name), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
}

function run(args, env = {}) {
  return spawnSync(SCRIPT, args, {
    encoding: 'utf8',
    env: { ...process.env, PATH: `${binDir}:${process.env.PATH}`, IOS_CHECK_OUT: out, ...env },
  });
}

beforeEach(() => {
  tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'ios-check-'));
  binDir = path.join(tmp, 'bin');
  out = path.join(tmp, 'out');
  calls = path.join(tmp, 'calls.log');
  fs.mkdirSync(binDir);
  stub('hub', `echo "hub $*" >> "${calls}"; echo ${TOKEN}`);
  stub('ssh', `echo "ssh $*" >> "${calls}"; IFS= read -r first; echo "stdin1 $first" >> "${calls}"; echo remote-ok`);
  stub('rsync', `echo "rsync $*" >> "${calls}"`);
});

test('bash -n is clean', () => {
  const r = spawnSync('bash', ['-n', SCRIPT], { encoding: 'utf8' });
  assert.strictEqual(r.status, 0, r.stderr);
});

test('--build-only: a fresh token is the first stdin line of every remote call, never argv, never persisted', () => {
  const r = run(['--build-only']);
  assert.strictEqual(r.status, 0, r.stdout + r.stderr);
  const log = fs.readFileSync(calls, 'utf8');
  const sshLines = log.split('\n').filter((l) => l.startsWith('ssh '));
  assert.ok(sshLines.length >= 2, 'mkdir + build calls expected');
  for (const l of sshLines) {
    assert.ok(!l.includes(TOKEN), 'token in ssh argv');
    assert.match(l, /-o IdentitiesOnly=yes .*hubbuild-mobissh@matts-macbook-air/);
  }
  assert.strictEqual(log.split('\n').filter((l) => l === `stdin1 ${TOKEN}`).length, sshLines.length);
  assert.doesNotMatch(log, /RELAYGENT_CAPTOKEN|--rsync-path/);
  assert.match(log, /^rsync .*-e \S*\/scripts\/mac-ssh\.sh /m);
  assert.match(log, /\/Users\/hubbuild-mobissh\/code\/mobissh-ios-check/);
  assert.match(log, /flutter build ios --simulator --debug/);
  assert.doesNotMatch(log, /mac-connect-test/);
  // one hub acquire per ssh connection (mkdir, build; the stubbed rsync opens none)
  assert.strictEqual(log.split('\n').filter((l) => l.startsWith('hub acquire')).length, 2);
  const summary = fs.readFileSync(path.join(out, 'summary.txt'), 'utf8');
  assert.match(summary, /PASS: flutter build ios --simulator/);
  for (const f of fs.readdirSync(out)) {
    assert.ok(!fs.readFileSync(path.join(out, f), 'utf8').includes(TOKEN), `token leaked into ${f}`);
  }
});

test('a failing acquire is retried once, recorded with UTC time and hub path, then stops', () => {
  stub('hub', `echo "hub $*" >> "${calls}"; echo cap_bad_sig >&2; exit 1`);
  const r = run(['--build-only']);
  assert.notStrictEqual(r.status, 0);
  const log = fs.readFileSync(calls, 'utf8');
  assert.strictEqual(log.split('\n').filter((l) => l.startsWith('hub acquire')).length, 2);
  assert.doesNotMatch(log, /^ssh /m);
  const events = fs.readFileSync(path.join(out, 'token-events.log'), 'utf8');
  assert.match(events, /\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ acquire attempt 2 failed \(hub: .*\/hub\)/);
  assert.match(events, /cap_bad_sig/);
  assert.match(fs.readFileSync(path.join(out, 'summary.txt'), 'utf8'), /FAIL/);
});

test('a failing remote build fails the run and records a DENY as a token event', () => {
  stub('ssh', `echo "ssh $*" >> "${calls}"
case "$*" in *flutter*) echo "DENY: build access requires a capability token"; exit 1;; esac
echo remote-ok`);
  const r = run(['--build-only']);
  assert.notStrictEqual(r.status, 0);
  assert.match(fs.readFileSync(path.join(out, 'summary.txt'), 'utf8'), /FAIL: flutter build ios/);
  assert.match(fs.readFileSync(path.join(out, 'token-events.log'), 'utf8'), /remote rejected the token/);
});
