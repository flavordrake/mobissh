'use strict';
// scripts/mac-build-via-hub.sh MAC_REF validation: hub and ssh are stubbed, nothing
// contacts the Mac. A leading '-' must never reach the remote git checkout.
const { test, before } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const SCRIPT = path.resolve(__dirname, '..', '..', 'scripts', 'mac-build-via-hub.sh');
let tmp;
let binDir;

before(() => {
  tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'macref-'));
  binDir = path.join(tmp, 'bin');
  fs.mkdirSync(binDir);
  fs.writeFileSync(path.join(binDir, 'hub'), '#!/bin/sh\necho mac-build\n', { mode: 0o755 });
  fs.writeFileSync(path.join(binDir, 'ssh'), '#!/bin/sh\nexit 1\n', { mode: 0o755 });
});

function run(ref) {
  return spawnSync(SCRIPT, [], {
    encoding: 'utf8',
    env: {
      ...process.env,
      PATH: `${binDir}:${process.env.PATH}`,
      MOBISSH_TMPDIR: path.join(tmp, 'tmp'),
      MOBISSH_LOGDIR: path.join(tmp, 'logs'),
      EVENTS: path.join(tmp, 'events.log'),
      MAC_REF: ref,
    },
  });
}

for (const bad of ['--orphan', '-x', 'v1;id', 'a b', '$(id)']) {
  test(`MAC_REF ${JSON.stringify(bad)} is rejected`, () => {
    const r = run(bad);
    assert.notStrictEqual(r.status, 0);
    assert.match(r.stdout + r.stderr, /MAC_REF has unexpected characters/);
  });
}

for (const good of ['native-v0.1.14', 'a1b2c3d', 'release/1.0+b2']) {
  test(`MAC_REF ${JSON.stringify(good)} passes validation`, () => {
    const r = run(good);
    assert.doesNotMatch(r.stdout + r.stderr, /MAC_REF has unexpected characters/);
  });
}
