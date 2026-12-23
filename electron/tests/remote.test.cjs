'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const http = require('node:http');
const net = require('node:net');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { identityFor, RemoteAccess } = require('../main/remote-access.cjs');
const { phoneServer } = require('../main/remote-server.cjs');
const { noncePlaceholder, surfaceAllows, surfaces } = require('../main/policy.cjs');

const identity = { host: 'mac.example.ts.net:9443', login: 'owner@example.net', https: true };

test('losing the app releases the foreground proxy port even without a quit handler', async (t) => {
  // Run the real watcher in a disposable parent. The proxy stands in for Serve
  // on a random loopback port and deliberately ignores graceful termination.
  const proxy = `
    const server = require('node:net').createServer();
    process.on('SIGTERM', () => {});
    server.listen(0, '127.0.0.1', () => process.stdout.write(String(server.address().port)));
    setTimeout(() => process.exit(1), 15000).unref();
  `;
  const owner = spawn(process.execPath, [
    '-e',
    `
    const { spawnWatched } = require(process.argv[1]);
    spawnWatched(process.execPath, ['-e', process.argv[2]]).stdout.pipe(process.stdout);
  `,
    require.resolve('../main/remote-serve.cjs'),
    proxy,
  ]);
  t.after(() => owner.kill());
  const options = { signal: AbortSignal.timeout(8000) };
  const [data] = await once(owner.stdout, 'data', options);
  const address = { host: '127.0.0.1', port: Number(data) };
  const connection = net.connect(address);
  t.after(() => connection.destroy());
  await once(connection, 'connect', options);
  const closed = once(connection, 'close', options);
  assert.ok(owner.kill('SIGKILL'));
  await closed;
  const next = net.createServer();
  t.after(() => next.close());
  next.listen(address);
  await once(next, 'listening', options);
});

test('only a signed-in personal Mac with HTTPS can start, and no desktop page can opt in', () => {
  const status = {
    BackendState: 'Running',
    Self: { DNSName: 'mac.example.ts.net.', UserID: 7 },
    User: { 7: { LoginName: identity.login } },
    CertDomains: ['mac.example.ts.net'],
  };
  assert.deepEqual(identityFor(status), identity);
  assert.equal(identityFor({ ...status, CertDomains: [] }).https, false);
  assert.equal(identityFor({ ...status, User: {} }), null);
  assert.equal(identityFor({ ...status, BackendState: 'Stopped' }), null);
  assert.equal(identityFor({ ...status, Self: { ...status.Self, Tags: ['test'] } }), null);
  for (const kind of surfaces.keys()) {
    for (const action of ['remote.request', 'remote.close']) assert.equal(surfaceAllows(kind, action), false);
  }
});

test('pairing expires, limits guesses, binds to one owner and browser and can be revoked', async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'remote-access-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  let access = new RemoteAccess(root);
  const pair = (code, now = 1) => access.request(identity, { action: 'pair', code }, undefined, undefined, now);
  assert.equal((await pair(undefined)).status, 403);
  assert.equal((await pair(access.issue(0), 600000)).status, 403);
  const expired = access.issue(0);
  for (let i = 0; i < 5; i++) assert.equal((await pair('wrong')).status, 403);
  assert.equal((await pair(expired)).status, 403);
  const code = access.issue(0);
  const result = await pair(code);
  assert.equal(result.status, 200);
  assert.equal((await pair(code)).status, 403);
  const token = result.value.token;
  assert.equal(fs.readFileSync(access.file, 'utf8').includes(token), false);
  access = new RemoteAccess(root);
  const calls = [];
  const rpc = async (...args) => {
    calls.push(args);
    return { groups: [] };
  };
  const auth = 'Bearer ' + token;
  const list = { action: 'list' };
  assert.equal((await access.request(identity, list, undefined, rpc)).status, 401);
  assert.equal((await access.request(identity, list, 'Bearer ' + '0'.repeat(43), rpc)).status, 401);
  assert.equal((await access.request({ ...identity, host: 'other' }, list, auth, rpc)).status, 401);
  for (const action of ['quit', 'setWorkingFolder', 'permissionMode', 'snapshot', 'remote.close', 'toString']) {
    assert.equal((await access.request(identity, { action }, auth, rpc)).status, 400);
  }
  assert.deepEqual(await access.request(identity, list, auth, rpc), { status: 200, value: { groups: [] } });
  access.forget();
  assert.equal(fs.existsSync(access.file), false);
  assert.equal((await access.request(identity, list, auth, rpc)).status, 401);
  assert.deepEqual(calls, [['remote.request', list]]);
});

test('the helper serves exact assets, accepts only private same-origin JSON and never reflects errors', async (t) => {
  const assets = new Map([['/', { type: 'text/html', body: noncePlaceholder }]]);
  let calls = 0;
  const server = phoneServer(identity, assets, async () => {
    calls++;
    throw new Error('secret');
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => server.close());
  function send(url, method = 'GET', headers = {}, body = '') {
    return new Promise((resolve, reject) => {
      const request = http.request(
        {
          host: '127.0.0.1',
          port: server.address().port,
          path: url,
          method,
          headers: {
            Host: identity.host,
            Origin: 'https://' + identity.host,
            'Tailscale-User-Login': identity.login,
            'X-Forwarded-Proto': 'https',
            'Content-Type': 'application/json',
            ...headers,
          },
        },
        (res) => {
          let content = '';
          res.on('data', (part) => {
            content += part;
          });
          res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, content }));
        }
      );
      request.on('error', reject);
      request.end(body);
    });
  }
  const index = await send('/');
  assert.equal(index.status, 200);
  assert.equal(index.headers['cache-control'], 'no-store');
  assert.match(index.headers['content-security-policy'], /frame-ancestors 'none'/);
  assert.ok(index.headers['content-security-policy'].includes('nonce-' + index.content));
  assert.notEqual(index.content, (await send('/')).content);
  for (const url of ['/../package.json', '/?code=x', '/api', '/assets/not-built.js']) {
    assert.equal((await send(url)).status, 404);
  }
  for (const header of [
    { Host: 'other' },
    { Origin: 'null' },
    { 'X-Forwarded-Proto': 'http' },
    { 'Tailscale-User-Login': 'other' },
    { 'Content-Type': 'text/plain' },
  ]) {
    assert.equal((await send('/api', 'POST', header, '{}')).status, 403);
  }
  assert.equal((await send('/api', 'POST', {}, '[]')).status, 400);
  assert.equal((await send('/api', 'POST', {}, 'x'.repeat(140000))).status, 413);
  const response = await send('/api', 'POST', {}, '{}');
  assert.equal(response.content, '');
  assert.equal(calls, 1);
});
