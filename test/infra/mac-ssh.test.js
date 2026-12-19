'use strict';
// scripts/mac-ssh.sh: the stdin-token transport to mobissh's own account on the fleet Mac.
// hub and ssh are stubbed via PATH; nothing here contacts the hub or the Mac.
const { test, beforeEach } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const crypto = require('node:crypto');
const { spawnSync } = require('node:child_process');

const ROOT = path.resolve(__dirname, '..', '..');
const SCRIPT = path.join(ROOT, 'scripts', 'mac-ssh.sh');
const TOKEN = 'TOKSECRET123';
const HOST = 'hubbuild-mobissh@matts-macbook-air.tailbe5094.ts.net';

let tmp;
let binDir;
let calls;
let stdinFile;
let events;

function stub(name, body) {
  fs.writeFileSync(path.join(binDir, name), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
}

function run(args, input, env = {}) {
  return spawnSync(SCRIPT, args, {
    input,
    env: { ...process.env, PATH: `${binDir}:${process.env.PATH}`, EVENTS: events, MAC_KEY: '/k/hubbuild-mobissh_ed25519', ...env },
  });
}

beforeEach(() => {
  tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'mac-ssh-'));
  binDir = path.join(tmp, 'bin');
  calls = path.join(tmp, 'calls.log');
  stdinFile = path.join(tmp, 'stdin.bin');
  events = path.join(tmp, 'events.log');
  fs.mkdirSync(binDir);
  stub('hub', `echo "hub $*" >> "${calls}"; echo ${TOKEN}`);
  stub('ssh', `echo "ssh $*" >> "${calls}"; cat > "${stdinFile}"; echo remote-ok`);
});

test('bash -n is clean', () => {
  const r = spawnSync('bash', ['-n', SCRIPT], { encoding: 'utf8' });
  assert.strictEqual(r.status, 0, r.stderr);
});

test('the token is the first stdin line, then the caller stdin byte for byte', () => {
  const payload = crypto.randomBytes(70000);
  const r = run([HOST, 'shasum'], payload);
  assert.strictEqual(r.status, 0, String(r.stderr));
  const got = fs.readFileSync(stdinFile);
  const head = Buffer.from(`${TOKEN}\n`);
  assert.ok(got.subarray(0, head.length).equals(head), 'token + exactly one newline first');
  assert.ok(got.subarray(head.length).equals(payload), 'binary stdin unchanged after the token line');
  assert.match(String(r.stdout), /remote-ok/);
});

test('the token never reaches argv; the project key and host pass through', () => {
  run([HOST, 'echo hi'], '');
  const log = fs.readFileSync(calls, 'utf8');
  const sshLine = log.split('\n').find((l) => l.startsWith('ssh '));
  assert.ok(!sshLine.includes(TOKEN), 'token in ssh argv');
  assert.doesNotMatch(sshLine, /RELAYGENT_CAPTOKEN/);
  assert.match(sshLine, /-i \/k\/hubbuild-mobissh_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes/);
  assert.match(sshLine, new RegExp(`${HOST} echo hi$`));
  assert.match(log, /^hub acquire --name mobissh host@matts-macbook-air mac-build$/m);
});

test('rsync transport form: ssh options and the remote rsync command pass through', () => {
  run(['-l', 'hubbuild-mobissh', 'matts-macbook-air.tailbe5094.ts.net', 'rsync', '--server', '-logDtpre.iLsfxCIvu', '.', 'rt/'], '');
  const sshLine = fs.readFileSync(calls, 'utf8').split('\n').find((l) => l.startsWith('ssh '));
  assert.match(sshLine, /-l hubbuild-mobissh matts-macbook-air\.tailbe5094\.ts\.net rsync --server/);
});

test('the remote exit code is returned', () => {
  stub('ssh', 'cat > /dev/null; exit 5');
  const r = run([HOST, 'false'], '');
  assert.strictEqual(r.status, 5);
});

test('a failing acquire is retried once, recorded with UTC time, then stops before ssh', () => {
  stub('hub', `echo "hub $*" >> "${calls}"; echo cap_bad_sig >&2; exit 1`);
  const r = run([HOST, 'true'], '');
  assert.strictEqual(r.status, 70);
  const log = fs.readFileSync(calls, 'utf8');
  assert.strictEqual(log.split('\n').filter((l) => l.startsWith('hub acquire')).length, 2);
  assert.doesNotMatch(log, /^ssh /m);
  const ev = fs.readFileSync(events, 'utf8');
  assert.match(ev, /\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ acquire attempt 2 failed \(hub: hub\)/);
  assert.match(ev, /cap_bad_sig/);
});
