/**
 * test/infra/fleet-lease-chunking.test.js
 *
 * #1313: on 2026-12-07 the device tier took the shared emulator lease, ran build work
 * inside it, overran EMU_LEASE_MAXHOLD, and kept driving the emulator over adb inside
 * another project's lease. Covered here, all with fakes (hub, ssh, the lease wrapper):
 *   - with-fleet-emulator.sh kills an over-MAXHOLD command AND its children before
 *     the lease is released, and reports NOT VALIDATED
 *   - the chunk planner covers every expect test exactly once
 *   - the merged chunk verdict matches the single-suite rules
 *   - the lease is not taken until the build step has finished
 */

const { describe, it } = require('node:test');
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const { mkdtempSync, writeFileSync, chmodSync, readFileSync, existsSync, mkdirSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { join, resolve } = require('node:path');

const ROOT = resolve(__dirname, '../..');
const WITH_FLEET = join(ROOT, 'scripts/with-fleet-emulator.sh');
const CHUNKED = join(ROOT, 'scripts/integration-chunked.sh');
const FAST_GATE = join(ROOT, 'scripts/native-fast-gate.sh');

function script(path, body) {
  writeFileSync(path, `#!/usr/bin/env bash\n${body}\n`);
  chmodSync(path, 0o755);
}

function pidAlive(pid) {
  try { process.kill(pid, 0); return true; } catch { return false; }
}

describe('with-fleet-emulator.sh never outlives the lease', () => {
  function run(commandBody, env) {
    const dir = mkdtempSync(join(tmpdir(), 'fleet-'));
    const bin = join(dir, 'bin');
    mkdirSync(bin);
    const released = join(dir, 'released');
    const childPid = join(dir, 'child.pid');
    script(join(bin, 'hub'), 'echo faketoken');
    // The fake ssh holder: prints READY, holds, and on release (TERM) records whether
    // the command's child was still alive at that moment.
    script(join(bin, 'ssh'), `
trap 'if kill -0 "$(cat "${childPid}" 2>/dev/null)" 2>/dev/null; then echo child-alive > "${released}"; else echo child-gone > "${released}"; fi; exit 0' TERM
echo READY
sleep 300 &
wait`);
    const cmd = join(dir, 'cmd.sh');
    script(cmd, commandBody.replace(/CHILDPID/g, childPid));
    const started = Date.now();
    const r = spawnSync(WITH_FLEET, ['--', cmd], {
      encoding: 'utf-8',
      timeout: 60000,
      env: {
        ...process.env,
        PATH: `${bin}:${process.env.PATH}`,
        MOBISSH_LOGDIR: join(dir, 'logs'),
        AGENTHUB_CONFIG: join(dir, 'none'),
        ...env,
      },
    });
    // The holder reacts to TERM asynchronously after the wrapper exits: poll, bounded.
    const deadline = Date.now() + 5000;
    while (!existsSync(released) && Date.now() < deadline) spawnSync('sleep', ['0.1']);
    return { r, released, childPid, secs: (Date.now() - started) / 1000 };
  }

  it('kills a command that outlives MAXHOLD, children included, before releasing the lease', () => {
    const { r, released, childPid, secs } = run(
      // a grandchild that would outlive the command and keep driving adb
      'sleep 300 &\necho $! > CHILDPID\nwait',
      { EMU_LEASE_MAXHOLD: '6', EMU_LEASE_MARGIN: '2', EMU_KILL_AFTER: '1' },
    );
    assert.equal(r.status, 3, `timed out run exits non-zero (3): ${r.stderr}`);
    assert.match(r.stderr, /NOT VALIDATED/);
    assert.ok(secs < 20, `bounded by MAXHOLD - margin, not the 300s sleep (took ${secs}s)`);
    assert.ok(existsSync(released), 'the lease holder was released');
    assert.equal(readFileSync(released, 'utf-8').trim(), 'child-gone', 'children died BEFORE the lease was released');
    assert.equal(pidAlive(Number(readFileSync(childPid, 'utf-8'))), false);
  });

  it('kills leftover children even when the command exits on its own', () => {
    const { r, released, childPid } = run(
      'sleep 300 &\necho $! > CHILDPID\nexit 0',
      { EMU_LEASE_MAXHOLD: '60', EMU_LEASE_MARGIN: '5' },
    );
    assert.equal(r.status, 0, r.stderr);
    assert.equal(readFileSync(released, 'utf-8').trim(), 'child-gone');
    assert.equal(pidAlive(Number(readFileSync(childPid, 'utf-8'))), false);
  });

  it('passes the command exit code through when it finishes in time', () => {
    const { r } = run('exit 7', { EMU_LEASE_MAXHOLD: '60', EMU_LEASE_MARGIN: '5' });
    assert.equal(r.status, 7);
    assert.doesNotMatch(r.stderr, /NOT VALIDATED/);
  });
});

describe('integration-chunked.sh', () => {
  function fixture(manifestLines) {
    const dir = mkdtempSync(join(tmpdir(), 'chunked-'));
    const tdir = join(dir, 'native/integration_test');
    mkdirSync(tdir, { recursive: true });
    for (const l of manifestLines) {
      const name = l.split('|')[1].trim();
      const runner = l.startsWith('elsewhere') ? '// Runner: scripts/x.sh\n' : '// no declarations\n';
      writeFileSync(join(tdir, name), runner);
    }
    const manifest = join(tdir, 'BASELINE.manifest');
    const exp = manifestLines.filter((l) => l.startsWith('expect')).length;
    const red = manifestLines.filter((l) => l.startsWith('known-red')).length;
    const els = manifestLines.filter((l) => l.startsWith('elsewhere')).length;
    writeFileSync(manifest, `accepted | run | expect=${exp} | known-red=${red} | elsewhere=${els}\n${manifestLines.join('\n')}\n`);
    return { dir, tdir, manifest };
  }

  const LINES = [
    ...Array.from({ length: 7 }, (_, i) => `expect | e${i}_test.dart`),
    'known-red | r0_test.dart | #1 | broken',
    'known-red | r1_test.dart | #2 | broken',
    'elsewhere | x_test.dart | scripts/x.sh',
  ];

  function plan(manifest, size) {
    const r = spawnSync(CHUNKED, ['--plan'], {
      encoding: 'utf-8',
      env: { ...process.env, INTEGRATION_MANIFEST: manifest, INTEGRATION_CHUNK_SIZE: String(size) },
    });
    assert.equal(r.status, 0, r.stderr);
    return r.stdout.trim().split('\n').filter(Boolean).map((l) => l.split(' '));
  }

  it('plans chunks covering every expect test exactly once, none over the size', () => {
    const { manifest } = fixture(LINES);
    const chunks = plan(manifest, 4);
    const flat = chunks.flat();
    for (let i = 0; i < 7; i++) {
      assert.equal(flat.filter((t) => t === `integration_test/e${i}_test.dart`).length, 1);
    }
    assert.equal(flat.length, new Set(flat).size, 'no test in two chunks');
    assert.ok(chunks.every((c) => c.length <= 4));
    assert.ok(!flat.some((t) => t.includes('x_test')), 'elsewhere tests are not planned');
    assert.equal(flat.length, 9, 'expect + known-red');
  });

  it('defaults to 15 tests per chunk for the real manifest, covering every expect test once', () => {
    const real = join(ROOT, 'native/integration_test/BASELINE.manifest');
    const chunks = plan(real, 15);
    assert.ok(chunks.every((c) => c.length <= 15));
    const expects = readFileSync(real, 'utf-8').split('\n')
      .filter((l) => /^expect\s*\|/.test(l)).map((l) => `integration_test/${l.split('|')[1].trim()}`);
    const flat = chunks.flat();
    for (const t of expects) assert.equal(flat.filter((x) => x === t).length, 1, t);
  });

  // Fake build step and lease wrapper. The wrapper stands in for
  // with-fleet-emulator.sh -- integration-subset.sh <tests...>: it logs the chunk and
  // prints the subset's roster, failing the tests named in FAKE_FAIL.
  function harness(extraEnv) {
    const f = fixture(LINES);
    const events = join(f.dir, 'events');
    const prebuild = join(f.dir, 'prebuild.sh');
    script(prebuild, `echo build-start >> "${events}"; sleep 1; echo build-done >> "${events}"`);
    const wrapper = join(f.dir, 'lease.sh');
    script(wrapper, `
shift 2   # -- and the subset script
echo "lease-taken $*" >> "${events}"
n=$(grep -c lease-taken "${events}")
if [[ "\${FAKE_LEASE_FAIL_AT:-0}" == "$n" ]]; then echo "lease NOT acquired" >&2; exit 1; fi
for t in "$@"; do
  base=$(basename "$t")
  case " \${FAKE_FAIL:-} " in *" $base "*) echo "  ! $t" ;; *) echo "  + $t" ;; esac
done
echo "> [subset] SUBSET RESULT: x"
[[ -z "\${FAKE_FAIL:-}" ]]`);
    const r = spawnSync(CHUNKED, [], {
      encoding: 'utf-8',
      timeout: 60000,
      env: {
        ...process.env,
        INTEGRATION_MANIFEST: f.manifest,
        INTEGRATION_TEST_DIR: f.tdir,
        INTEGRATION_CHUNK_SIZE: '4',
        INTEGRATION_PREBUILD: prebuild,
        INTEGRATION_LEASE_WRAPPER: wrapper,
        INTEGRATION_SUBSET: 'unused',
        MOBISSH_TMPDIR: join(f.dir, 'tmp'),
        MOBISSH_LOGDIR: join(f.dir, 'logs'),
        ...extraEnv,
      },
    });
    const ev = existsSync(events) ? readFileSync(events, 'utf-8').trim().split('\n') : [];
    return { r, ev };
  }

  it('does not take the lease until the build step has finished', () => {
    const { r, ev } = harness({ FAKE_FAIL: 'r0_test.dart r1_test.dart' });
    assert.equal(r.status, 0, r.stdout + r.stderr);
    assert.equal(ev[0], 'build-start');
    assert.equal(ev[1], 'build-done');
    assert.match(ev[2], /^lease-taken /);
    assert.equal(ev.filter((e) => e.startsWith('lease-taken')).length, 3, '9 tests in chunks of 4');
  });

  it('merged verdict: all expect pass, known-red fail -> PASS', () => {
    const { r } = harness({ FAKE_FAIL: 'r0_test.dart r1_test.dart' });
    assert.equal(r.status, 0);
    assert.match(r.stdout, /SUITE PASSED/);
  });

  it('merged verdict: an expect test failing in a later chunk -> FAIL', () => {
    const { r } = harness({ FAKE_FAIL: 'e6_test.dart r0_test.dart r1_test.dart' });
    assert.equal(r.status, 1);
    assert.match(r.stdout, /EXPECTED-PASS TEST FAILED/);
    assert.match(r.stdout, /SUITE FAILED/);
  });

  it('merged verdict: a known-red test passing -> FAIL', () => {
    const { r } = harness({ FAKE_FAIL: 'r0_test.dart' });
    assert.equal(r.status, 1);
    assert.match(r.stdout, /KNOWN-RED TEST PASSED/);
  });

  it('stops NOT VALIDATED when a chunk lease cannot be acquired, without running later chunks', () => {
    const { r, ev } = harness({ FAKE_LEASE_FAIL_AT: '2' });
    assert.equal(r.status, 3);
    assert.match(r.stderr, /NOT VALIDATED/);
    assert.equal(ev.filter((e) => e.startsWith('lease-taken')).length, 2, 'chunk 3 never attempted');
    assert.doesNotMatch(r.stdout, /SUITE PASSED/);
  });
});

describe('the fast gate stays out of the lease', () => {
  it('refuses --with-integration inside a leased environment', () => {
    const r = spawnSync(FAST_GATE, ['--with-integration'], {
      encoding: 'utf-8',
      timeout: 30000,
      env: { ...process.env, EMU_ADBD_ENDPOINT: 'emu.test:5556', EMU_ENSURE: '0', MOBISSH_LOGDIR: mkdtempSync(join(tmpdir(), 'gate-')) },
    });
    assert.equal(r.status, 2);
    assert.match(r.stdout + r.stderr, /refusing to run inside an emulator lease/);
  });
});
