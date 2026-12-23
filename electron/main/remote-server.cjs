'use strict';

// Runs only in a utility process. No access to the desktop IPC channel or database.
// A request can name an exact bundled phone asset or post one bounded JSON object.
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const { randomBytes } = require('node:crypto');
const { noncePlaceholder } = require('./policy.cjs');

function phoneAssets(root) {
  const assets = new Map();
  for (const name of fs.readdirSync(path.join(root, 'assets'))) {
    if (!/^[\w.-]+\.(css|js)$/.test(name)) continue;
    assets.set('/assets/' + name, {
      type: name.endsWith('.js') ? 'application/javascript' : 'text/css',
      body: fs.readFileSync(path.join(root, 'assets', name)),
    });
  }
  assets.set('/', { type: 'text/html', body: fs.readFileSync(path.join(root, 'index.html'), 'utf8') });
  assets.set('/icon.png', { type: 'image/png', body: fs.readFileSync(path.join(root, 'icon.png')) });
  assets.set('/manifest.webmanifest', {
    type: 'application/manifest+json',
    body: JSON.stringify({
      name: 'LocalAgent',
      short_name: 'LocalAgent',
      start_url: '/',
      display: 'standalone',
      icons: [{ src: '/icon.png', sizes: '512x512', type: 'image/png' }],
    }),
  });
  return assets;
}

function phoneServer({ host, login }, assets, forward) {
  const server = http.createServer({ requestTimeout: 15000, headersTimeout: 10000 }, async (req, res) => {
    const nonce = randomBytes(18).toString('base64');
    res.setHeader('Cache-Control', 'no-store');
    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('Referrer-Policy', 'no-referrer');
    res.setHeader('Cross-Origin-Resource-Policy', 'same-origin');
    res.setHeader(
      'Content-Security-Policy',
      [
        "default-src 'none'",
        "script-src 'self'",
        "style-src 'self' 'nonce-" + nonce + "'",
        "connect-src 'self'",
        "manifest-src 'self'",
        "img-src 'self'",
        "frame-ancestors 'none'",
        "base-uri 'none'",
        "form-action 'none'",
      ].join('; ')
    );
    const fail = (status) => res.writeHead(status).end();
    const headers = req.headers;
    if (
      !login ||
      headers.host !== host ||
      headers['x-forwarded-proto'] !== 'https' ||
      headers['tailscale-user-login'] !== login
    )
      return fail(403);
    try {
      if (req.method === 'GET') {
        const asset = assets.get(req.url);
        if (!asset) return fail(404);
        res.setHeader('Content-Type', asset.type);
        return res.end(req.url === '/' ? asset.body.replaceAll(noncePlaceholder, nonce) : asset.body);
      }
      if (req.method !== 'POST' || req.url !== '/api') return fail(404);
      if (headers.origin !== 'https://' + host || headers['content-type'] !== 'application/json') return fail(403);
      const chunks = [];
      let length = 0;
      for await (const chunk of req) {
        length += chunk.length;
        if (length > 128 * 1024) return fail(413);
        chunks.push(chunk);
      }
      const args = JSON.parse(Buffer.concat(chunks).toString('utf8'));
      if (!args || typeof args !== 'object' || Array.isArray(args)) return fail(400);
      const { status, value } = await forward(args, headers.authorization);
      res.setHeader('Content-Type', 'application/json');
      res.writeHead(status).end(JSON.stringify(value));
    } catch {
      if (!res.headersSent) fail(400);
    }
  });
  server.maxConnections = 16;
  server.on('clientError', (_error, socket) => socket.destroy());
  return server;
}

if (process.parentPort) {
  const port = process.parentPort;
  const pending = new Map();
  let sequence = 0;
  function forward(args, authorization) {
    if (pending.size >= 4) return { status: 429 };
    const id = ++sequence;
    return new Promise((resolve) => {
      pending.set(id, resolve);
      port.postMessage({ id, args, authorization });
    });
  }
  port.on('message', ({ data }) => {
    if (data.start) {
      const assets = phoneAssets(path.join(__dirname, '..', 'phone'));
      const server = phoneServer(data.start, assets, forward);
      server.listen(0, '127.0.0.1', () => port.postMessage({ port: server.address().port }));
      return;
    }
    pending.get(data.id)?.(data);
    pending.delete(data.id);
  });
}

module.exports = { phoneServer, phoneAssets };
