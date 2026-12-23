'use strict';

// The packaged utility process, application IPC, database and Swift bridge are real.
// Supply only the Tailscale status, foreground CLI acknowledgement and proxy headers.
// This test never joins a network, uses a real pairing, or starts a VPN.
const assert = require('node:assert/strict');
const http = require('node:http');
const { randomUUID } = require('node:crypto');
const { EventEmitter } = require('node:events');
const { PassThrough } = require('node:stream');
const { execFileSync } = require('node:child_process');
const path = require('node:path');
const { RemoteControl } = require('../production.asar/main/remote-control.cjs');

async function verifyRemote({ request, dataDir, anonymous, until }) {
  const dns = 'mac.example.ts.net';
  const login = 'owner@example.net';
  let port,
    stopped = false;
  const remote = new RemoteControl(dataDir, request, {
    status: async () => ({
      BackendState: 'Running',
      Self: { DNSName: dns + '.', UserID: 1 },
      User: { 1: { LoginName: login } },
      CertDomains: [dns],
    }),
    serve(localPort) {
      port = localPort;
      const proxy = new EventEmitter();
      proxy.stdout = new PassThrough();
      proxy.kill = () => {
        stopped = true;
      };
      proxy.stdout.end('Available within your tailnet:\nhttps://' + dns + ':9443/\n');
      return proxy;
    },
  });

  let token;
  function send(body, url = '/') {
    return new Promise((resolve, reject) => {
      const req = http.request(
        {
          host: '127.0.0.1',
          port,
          path: body ? '/api' : url,
          method: body ? 'POST' : 'GET',
          headers: {
            Host: dns + ':9443',
            Origin: 'https://' + dns + ':9443',
            'Content-Type': 'application/json',
            'Tailscale-User-Login': login,
            'X-Forwarded-Proto': 'https',
            ...(token ? { Authorization: 'Bearer ' + token } : {}),
          },
        },
        (res) => {
          let text = '';
          res.on('data', (part) => {
            text += part;
          });
          res.on('end', () => resolve({ status: res.statusCode, text }));
        }
      );
      req.on('error', reject);
      req.end(body && JSON.stringify(body));
    });
  }
  async function api(body) {
    const { status, text } = await send(body);
    assert.equal(status, 200);
    return JSON.parse(text);
  }

  try {
    remote.resume();
    assert.equal(remote.helper, undefined);
    await remote.start();
    assert.ok(remote.url, 'the packaged helper started');
    const page = await send();
    assert.equal(page.status, 200);
    const script = page.text.match(/src="\.(\/assets\/[\w.-]+\.js)"/);
    assert.ok(script);
    assert.equal((await send(null, script[1])).status, 200);
    assert.equal((await send(null, '/manifest.webmanifest')).status, 200);
    assert.equal((await send({ action: 'list' })).status, 401);
    token = (await api({ action: 'pair', code: remote.access.issue() })).token;
    const id = randomUUID().toUpperCase();
    const blob = (value) => "X'" + value.replaceAll('-', '') + "'";
    execFileSync('/usr/bin/sqlite3', ['-bail', '-cmd', '.timeout 5000', path.join(dataDir, 'localagent.sqlite')], {
      input: `INSERT INTO chats(id,title,created_at,updated_at,session_type,system_prompt,settings_json)
        VALUES(${blob(id)},'Phone test',1,2,'chat','private prompt','{}');
        INSERT INTO messages(id,chat_id,seq,role,content,thinking,status,created_at)
        VALUES(${blob(randomUUID())},${blob(id)},0,'assistant','Saved text','private reasoning','complete',2);`,
    });
    const library = await api({ action: 'list' });
    assert.ok(library.groups.some((group) => group.chats.some((chat) => chat.id === id)));
    const chat = await api({ action: 'read', id });
    assert.equal(chat.messages[0].text, 'Saved text');
    assert.ok(!JSON.stringify(chat).includes('private'));
    assert.equal((await api({ action: 'read', id, saved: chat.saved })).unchanged, true);
    const secret = await request('snapshot', {}, anonymous);
    assert.equal((await send({ action: 'read', id: secret.chatID })).status, 409);
    assert.equal((await send({ action: 'quit' })).status, 400);
    assert.equal((await send({ action: 'answer', id, row: randomUUID(), decision: 'alwaysAllow' })).status, 409);
    assert.equal((await send({ action: 'run', task: '../' })).status, 409);
    assert.ok((await api({ action: 'reply', id, after: randomUUID(), text: 'Stale' })).error);

    if (process.env.LOCALAGENT_MODEL_TESTS === '1') {
      const model =
        library.models.find((item) => item.name.includes(process.env.LOCALAGENT_ELECTRON_MODEL ?? '')) ??
        library.models[0];
      const started = await api({ action: 'new', type: 'chat', text: 'Count from 1 to 100.', model: model.id });
      assert.ok(started.id);
      const snapshot = await until(
        async () => {
          const turn = await api({ action: 'read', id: started.id });
          return turn.turn && turn.busy && turn;
        },
        'remote turn',
        20000
      );
      const update = await api({
        action: 'read',
        id: started.id,
        epoch: snapshot.epoch,
        revision: snapshot.revision,
      });
      assert.ok(update.patch);
      await api({ action: 'stop', id: started.id, turn: snapshot.turn });
      await until(async () => !(await api({ action: 'read', id: started.id })).busy, 'remote stop', 60000);

      const question = await api({ action: 'new', type: 'chat', text: 'Say hello in one word.', model: model.id });
      assert.ok(question.id);
      const result = await until(
        async () => {
          const turn = await api({ action: 'read', id: question.id });
          return !turn.busy && turn.messages.at(-1);
        },
        'completed remote MLX turn',
        120000
      );
      assert.ok(result.role === 'assistant' && result.status === 'complete' && result.text.trim().length > 0);
      process.stdout.write('Real MLX generation and cancellation from the remote interface passed.\n');
    }
    remote.access.forget();
    assert.equal((await send({ action: 'list' })).status, 401);
  } finally {
    remote.close();
  }
  assert.ok(stopped);
  process.stdout.write(
    'Packaged remote pairing, saved chats, privacy and revocation passed with simulated Serve.\n'
  );
}

module.exports = { verifyRemote };
