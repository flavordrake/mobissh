/**
 * test/infra/approval-bridge-fail-closed.test.js
 *
 * #1251: even when enabled, hooks/mobissh-bridge.sh must fail CLOSED. Every
 * fallback that used to emit `allow` (server unreachable, no requestId, poll
 * timeout, resolved poll with no decision) now prints nothing so Claude Code
 * asks the user. Only an explicit server `allow` or `deny` is ever emitted.
 */

const { describe, it, before, after } = require('node:test');
const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const http = require('node:http');
const { mkdtempSync, rmSync } = require('node:fs');
const { resolve, join } = require('node:path');
const { tmpdir } = require('node:os');

const HOOK = resolve(__dirname, '../../hooks/mobissh-bridge.sh');
const PERMISSION_REQUEST = JSON.stringify({
  hook_event_name: 'PermissionRequest',
  tool_name: 'Bash',
  tool_input: { command: 'rm -rf /tmp/x' },
});

// The hook is async-spawned: a sync spawn would block the in-process server.
function runHook(url, extraEnv = {}) {
  return new Promise((done, fail) => {
    const home = mkdtempSync(join(tmpdir(), 'bridge-home-'));
    const child = spawn('bash', [HOOK], {
      env: {
        PATH: process.env.PATH,
        HOME: home,
        MOBISSH_APPROVAL_BRIDGE: '1',
        MOBISSH_BRIDGE_URL: url,
        ...extraEnv,
      },
    });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (d) => { stdout += d; });
    child.stderr.on('data', (d) => { stderr += d; });
    child.on('error', fail);
    child.on('close', (status) => {
      rmSync(home, { recursive: true, force: true });
      done({ status, stdout, stderr });
    });
    child.stdin.end(PERMISSION_REQUEST);
  });
}

describe('approval bridge fails closed when enabled (#1251)', () => {
  let server;
  let base;
  // Per-test behaviour of the fake server.
  let gate;
  let poll;

  before(async () => {
    server = http.createServer((req, res) => {
      const handler = req.url.startsWith('/api/approval-poll') ? poll : gate;
      res.setHeader('Content-Type', 'application/json');
      res.end(JSON.stringify(handler));
    });
    await new Promise((r) => server.listen(0, '127.0.0.1', r));
    base = `http://127.0.0.1:${server.address().port}`;
  });

  after(() => new Promise((r) => server.close(r)));

  it('server unreachable: prints nothing, exit 0', async () => {
    const r = await runHook('http://127.0.0.1:9');
    assert.equal(r.status, 0, r.stderr);
    assert.equal(r.stdout.trim(), '');
  });

  it('gate response without requestId: prints nothing, exit 0', async () => {
    gate = {};
    const r = await runHook(base);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(r.stdout.trim(), '');
  });

  it('poll stays pending until timeout: prints nothing, exit 0', async () => {
    gate = { requestId: 'r1' };
    poll = { status: 'pending' };
    // Test-only shrink of the 115s poll window.
    const r = await runHook(base, { MOBISSH_BRIDGE_POLL_SECS: '3' });
    assert.equal(r.status, 0, r.stderr);
    assert.equal(r.stdout.trim(), '');
  });

  it('poll resolves without a decision: prints nothing, exit 0', async () => {
    gate = { requestId: 'r2' };
    poll = { status: 'resolved' };
    const r = await runHook(base);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(r.stdout.trim(), '');
  });

  it('poll resolves with an unknown decision: prints nothing, exit 0', async () => {
    gate = { requestId: 'r3' };
    poll = { status: 'resolved', decision: 'maybe' };
    const r = await runHook(base);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(r.stdout.trim(), '');
  });

  it('server auto-decision with an unknown value: prints nothing', async () => {
    gate = { decision: 'maybe' };
    const r = await runHook(base);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(r.stdout.trim(), '');
  });

  for (const decision of ['allow', 'deny']) {
    it(`explicit poll decision ${decision}: emitted exactly`, async () => {
      gate = { requestId: 'r4' };
      poll = { status: 'resolved', decision };
      const r = await runHook(base);
      assert.equal(r.status, 0, r.stderr);
      assert.deepEqual(JSON.parse(r.stdout), {
        hookSpecificOutput: {
          hookEventName: 'PermissionRequest',
          decision: { behavior: decision },
        },
      });
    });

    it(`explicit gate decision ${decision}: emitted exactly`, async () => {
      gate = { decision };
      const r = await runHook(base);
      assert.equal(r.status, 0, r.stderr);
      assert.equal(JSON.parse(r.stdout).hookSpecificOutput.decision.behavior, decision);
    });
  }
});
