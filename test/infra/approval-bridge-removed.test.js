/**
 * test/infra/approval-bridge-removed.test.js
 *
 * #1307: the Claude Code approval bridge was removed from server/index.js.
 * Every former route must fall through to the static handler (404) and
 * /events must not open an SSE stream.
 */
'use strict';

const { describe, it, before, after } = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const path = require('node:path');

const REPO_ROOT = path.resolve(__dirname, '..', '..');

let front;
let port;

before(async () => {
  front = require(path.join(REPO_ROOT, 'server/index.js')).server;
  await new Promise((resolve) => front.listen(0, '127.0.0.1', resolve));
  port = front.address().port;
});

after(() => {
  try { front.close(); } catch { /* ignore */ }
});

function request(method, url, body) {
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, method, path: url, headers: { 'Content-Type': 'application/json' } }, (res) => {
      let out = '';
      res.on('data', (c) => { out += c; });
      res.on('end', () => resolve({ status: res.statusCode, type: res.headers['content-type'] || '', body: out }));
    });
    req.setTimeout(3000, () => req.destroy(new Error('timeout')));
    req.on('error', reject);
    req.end(body);
  });
}

describe('approval bridge routes are gone (#1307)', () => {
  const routes = [
    ['POST', '/api/approval-gate'],
    ['POST', '/api/approval-gate?hookVersion=2'],
    ['GET', '/api/approval-poll?id=1'],
    ['GET', '/api/approval-mode'],
    ['POST', '/api/approval-mode'],
    ['POST', '/api/approval-respond'],
    ['POST', '/api/approval'],
    ['POST', '/api/hook'],
  ];
  for (const [method, url] of routes) {
    it(`${method} ${url} returns 404`, async () => {
      const r = await request(method, url, method === 'POST' ? '{"mode":"allow"}' : undefined);
      assert.equal(r.status, 404);
      assert.ok(!r.body.includes('requestId'));
      assert.ok(!r.body.includes('decision'));
    });
  }

  it('GET /events does not open an SSE stream', async () => {
    const r = await request('GET', '/events');
    assert.equal(r.status, 404);
    assert.ok(!r.type.includes('text/event-stream'));
  });
});
