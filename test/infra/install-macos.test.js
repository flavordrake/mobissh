'use strict';
// public/install-macos.sh: the one-line macOS installer. Runs on Linux by stubbing
// uname/defaults/xattr/unzip/osascript via PATH and serving a fake manifest + zip
// from a local http server. Real macOS behaviour is only verifiable on a Mac.
const { test, before, after } = require('node:test');
const assert = require('node:assert');
const http = require('node:http');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const crypto = require('node:crypto');
const { spawnSync, spawn } = require('node:child_process');

const ROOT = path.resolve(__dirname, '..', '..');
const INSTALLER = path.join(ROOT, 'public', 'install-macos.sh');
const ONELINER = 'curl -fsSL https://mobissh.tailbe5094.ts.net/install-macos.sh | sh';

const ZIP_BYTES = Buffer.from('fake-zip-payload');
const GOOD_SHA = crypto.createHash('sha256').update(ZIP_BYTES).digest('hex');
let manifest;
let server;
let base;
let tmp;
let binDir;
let xattrLog;

function stub(name, body) {
  const p = path.join(binDir, name);
  fs.writeFileSync(p, `#!/bin/sh\n${body}\n`, { mode: 0o755 });
}

before(async () => {
  tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'install-macos-'));
  binDir = path.join(tmp, 'bin');
  fs.mkdirSync(binDir);
  xattrLog = path.join(tmp, 'xattr.log');
  stub('uname', 'echo Darwin');
  stub('defaults', 'echo "${FAKE_BUNDLE_ID:-com.flavordrake.mobissh}"');
  stub('xattr', `echo "$@" >> "${xattrLog}"`);
  // The fake "unzip -q zip -d dir" just creates dir/mobissh.app.
  stub('unzip', 'mkdir -p "$4/mobissh.app/Contents"; echo bin > "$4/mobissh.app/Contents/marker"');
  stub('osascript', 'exit 0');
  server = http.createServer((req, res) => {
    if (req.url === '/macos-latest.json') {
      res.end(JSON.stringify(manifest, null, 2) + '\n');
    } else if (req.url === '/mobissh-native-macos-1.2.3-x.zip') {
      res.end(ZIP_BYTES);
    } else {
      res.statusCode = 404;
      res.end();
    }
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  base = `http://127.0.0.1:${server.address().port}`;
});

after(() => {
  server.close();
  fs.rmSync(tmp, { recursive: true, force: true });
});

// Async spawn: the fixture server lives in this process, so a sync spawn would deadlock it.
function run(env) {
  return new Promise((resolve) => {
    const home = fs.mkdtempSync(path.join(tmp, 'home-'));
    const apps = path.join(home, 'Applications');
    const child = spawn('sh', [INSTALLER], {
      env: {
        PATH: `${binDir}:${process.env.PATH}`,
        HOME: home,
        TMPDIR: tmp,
        MOBISSH_BASE_URL: base,
        MOBISSH_INSTALL_DIR: apps,
        ...env,
      },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let out = '';
    child.stdout.on('data', (d) => { out += d; });
    child.stderr.on('data', (d) => { out += d; });
    child.on('close', (code) => resolve({ code, out, apps }));
  });
}

function goodManifest(over = {}) {
  return { version: '1.2.3+9', stamped: 'mobissh-native-macos-1.2.3-x.zip', sha256: GOOD_SHA, ...over };
}

test('installer passes sh -n and is executable', () => {
  const r = spawnSync('sh', ['-n', INSTALLER], { encoding: 'utf8' });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.ok(fs.statSync(INSTALLER).mode & 0o111, 'exec bit');
});

test('sha mismatch aborts before touching the app dir', async () => {
  manifest = goodManifest({ sha256: 'deadbeef' });
  const r = await run({});
  assert.notStrictEqual(r.code, 0);
  assert.match(r.out, /sha256 mismatch/);
  assert.deepStrictEqual(fs.readdirSync(r.apps), []);
});

test('missing sha256 in the manifest fails closed', async () => {
  manifest = goodManifest();
  delete manifest.sha256;
  const r = await run({});
  assert.notStrictEqual(r.code, 0);
  assert.match(r.out, /no sha256/);
  assert.deepStrictEqual(fs.readdirSync(r.apps), []);
});

test('wrong bundle id installs nothing', async () => {
  manifest = goodManifest();
  const r = await run({ FAKE_BUNDLE_ID: 'com.evil.app' });
  assert.notStrictEqual(r.code, 0);
  assert.match(r.out, /unexpected bundle id/);
  assert.deepStrictEqual(fs.readdirSync(r.apps), []);
});

test('non-macOS is refused', async () => {
  manifest = goodManifest();
  stub('uname', 'echo Linux');
  const r = await run({});
  stub('uname', 'echo Darwin');
  assert.notStrictEqual(r.code, 0);
  assert.match(r.out, /macOS only/);
});

test('happy path installs, clears quarantine on the app only, prints version', async () => {
  manifest = goodManifest();
  fs.rmSync(xattrLog, { force: true });
  const r = await run({});
  assert.strictEqual(r.code, 0, r.out);
  const dest = path.join(r.apps, 'mobissh.app');
  assert.ok(fs.existsSync(path.join(dest, 'Contents', 'marker')));
  assert.deepStrictEqual(fs.readdirSync(r.apps), ['mobissh.app'], 'no staging leftovers');
  assert.strictEqual(fs.readFileSync(xattrLog, 'utf8').trim(), `-dr com.apple.quarantine ${dest}`);
  assert.match(r.out, /Installed MobiSSH 1\.2\.3\+9/);
});

test('install page shows the one-liner and no right-click text', () => {
  const jsonPath = path.join(tmp, 'm.json');
  fs.writeFileSync(jsonPath, JSON.stringify({ stable: 'mobissh-native-macos.zip', version: '1' }));
  const r = spawnSync('scripts/render-macos-slot.sh', [jsonPath], { cwd: ROOT, encoding: 'utf8' });
  assert.strictEqual(r.status, 0, r.stderr);
  assert.ok(r.stdout.includes(`<code>${ONELINER}</code>`));
  assert.ok(!/style=/.test(r.stdout), 'no inline styles');
  assert.ok(!/then right-click/i.test(r.stdout));
});

test('server serves .sh as text/plain', () => {
  const src = fs.readFileSync(path.join(ROOT, 'server', 'index.js'), 'utf8');
  assert.match(src, /'\.sh':\s+'text\/plain; charset=utf-8'/);
});
