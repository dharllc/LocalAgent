'use strict';

const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs');
const { createServer } = require('node:http');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const { BrowserWindow } = require('electron');
const { at, one, has, click, openMenu, pressEscape } = require('./page.cjs');
const { settingsWindows } = require('./settings-window.cjs');
const { headful, focusWindow } = require('./desktop.cjs');

async function until(read, description) {
  const deadline = Date.now() + 12000;
  while (Date.now() < deadline) {
    const value = await read();
    if (value) return value;
    await delay(35);
  }
  throw new Error('Timed out waiting for ' + description);
}

// A chat asks for Settings as its buttons and menus do: through its own page. The window
// that answers is the renderer's, and there is one of it.
const askForSettings = (win, args) =>
  win.webContents.executeJavaScript('window.localAgent.request("aux.settings", ' + JSON.stringify(args) + ')');

async function settingsWindow() {
  const [settings, ...others] = await until(() => {
    const open = settingsWindows();
    return open.length && open;
  }, 'the Settings window');
  assert.deepEqual(others, [], 'there is one Settings window');
  return settings;
}

async function closeSettings() {
  for (const settings of settingsWindows()) {
    const closed = once(settings, 'closed');
    settings.close();
    await closed;
  }
}

// The app watches its mcp.json just as it does when someone edits the file in a text
// editor. The shared fixture speaks MCP over stdio and declares two tools.
async function verifyMCP({ rpc, win, root, dataDir }) {
  const dom = (expression) => win.webContents.executeJavaScript(expression);
  const config = path.join(dataDir, 'mcp.json');
  const fixture = path.join(root, 'fixture-server.sh');
  const name = 'Packaged test server';
  assert.ok(fs.existsSync(fixture));
  assert.ok(!fs.existsSync(config));
  const document = { mcpServers: { [name]: { command: '/bin/sh', args: [fixture, 'modern'] } } };
  fs.writeFileSync(config + '.new', JSON.stringify(document), { mode: 0o600 });
  fs.renameSync(config + '.new', config);
  await rpc('sessionType', { type: 'agent' });
  const getServer = async () => (await rpc('snapshot')).servers.find((server) => server.name === name);
  try {
    const server = await until(async () => {
      const entry = await getServer();
      return entry?.detail?.startsWith('2 tools, about ') && entry;
    }, 'the real child process to complete discovery and list its tools');
    assert.equal(server.available, true);
    if (!server.on) await rpc('setServer', { id: server.id, on: true });

    await until(async () => (await rpc('snapshot')).serversLabel === '1 Server', 'the chat to use the server');
    await until(() => dom(has(at('tools-trigger'))), 'the tools menu');
    await dom(openMenu(at('tools-trigger')));
    const option = one(at('tools-menu') + ' ' + at('server-option'));
    const checked = option + '?.getAttribute("aria-checked")';
    await until(() => dom(checked + ' === "true"'), 'the checked MCP server choice');
    assert.ok((await dom(option + '.textContent')).includes(name));
    await dom(option + '.click()');
    await until(async () => (await getServer())?.on === false, 'switching the MCP server off in this chat');
    await until(() => dom(checked + ' === "false"'), 'the unchecked server in the menu');
    await dom(option + '.click()');
    await until(async () => (await getServer())?.on, 'using the discovered tools again');
    await until(() => dom(checked + ' === "true"'), 'the menu to stay open and show the server on again');
    await dom(pressEscape);
    await until(() => dom('!' + has(at('tools-menu'))), 'Escape to close the tools menu');

    // The inspector is the window's own pane, drawn from the snapshot: the files this chat
    // changed, of which there are none.
    await rpc('setInspector', { open: true });
    assert.equal((await rpc('snapshot')).inspectorOpen, true);
    await until(
      () =>
        dom(
          one(at('inspector')) + '.hidden === false && ' + has(at('inspector') + ' ' + at('inspector-files-empty'))
        ),
      'the agent inspector, with no changed file'
    );
    await rpc('setInspector', { open: false });
    assert.equal((await rpc('snapshot')).inspectorOpen, false);
    await until(() => dom(one(at('inspector')) + '.hidden'), 'the inspector to be hidden again');
    // "Open in Settings…": the Settings window, on MCP Servers, with this server's line open.
    await rpc('serverSettings', { id: server.id });
    assert.equal(await askForSettings(win, { tab: 'servers', serverID: server.id }), 'servers');
    const settings = await settingsWindow();
    const selected = one(at('server-row', '[data-state="open"]') + ' ' + at('fold-name')) + '?.textContent';
    await until(
      async () => (await settings.webContents.executeJavaScript(selected)) === name,
      'the server a chat asked for to be the one Settings shows'
    );
    assert.equal(
      await settings.webContents.executeJavaScript(one(at('settings-tab', '[data-id="servers"]')) + '.dataset.state'),
      'active'
    );
    await closeSettings();
    await rpc('setServer', { id: server.id, on: false });
    fs.unlinkSync(config);
    await until(async () => !(await getServer()), 'removal of the server configuration');
  } finally {
    fs.rmSync(config, { force: true });
    await rpc('sessionType', { type: 'chat' });
  }
}

function seedHTMLChat(dataDir, markdown) {
  const chat = randomUUID().toUpperCase();
  const id = (uuid) => "X'" + uuid.replaceAll('-', '') + "'";
  const text = "CAST(X'" + Buffer.from(markdown).toString('hex') + "' AS TEXT)";
  const sql = [
    'BEGIN IMMEDIATE;',
    'INSERT INTO chats(id,title,created_at,updated_at,session_type,system_prompt,settings_json)',
    'VALUES(' + id(chat) + ",'Packaged preview fixture',1,2,'chat','','{}');",
    'INSERT INTO messages(id,chat_id,seq,role,content,thinking,status,created_at)',
    'VALUES(' + id(randomUUID()) + ',' + id(chat) + ",0,'assistant'," + text + ",'','complete',1);",
    'COMMIT;',
  ].join('\n');
  execFileSync(
    '/usr/bin/sqlite3',
    ['-bail', '-cmd', '.timeout 5000', path.join(dataDir, 'localagent.sqlite')],
    { input: sql }
  );
  return chat;
}

// Load a saved fenced block through the normal transcript. Chromium creates its slot,
// AppKit embeds the isolated WebKit view, and only the real page can report its height.
async function verifyHTML({ rpc, win, dataDir }) {
  const dom = (expression) => win.webContents.executeJavaScript(expression);
  let requests = 0;
  const server = createServer((_req, res) => {
    requests += 1;
    res.writeHead(204).end();
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  try {
    const html = [
      '<body style="margin:0"><section style="height:302px">Packaged HTML preview</section>',
      // The image request must be blocked. Its error handler changes the height.
      '<img hidden src="http://127.0.0.1:' + server.address().port + '/image"',
      " onerror=\"document.querySelector('section').style.height='517px'\"></body>",
    ].join('');
    const fence = String.fromCharCode(96).repeat(3);
    const id = seedHTMLChat(dataDir, fence + 'html\n' + html + '\n' + fence);
    await rpc('selectChat', { id });
    await until(
      () => dom('!!document.querySelector("[data-page-id]")'),
      'the HTML block in the chat renderer'
    );
    await until(
      () => dom('document.querySelector("[data-page-id]")?.style.height === "517px"'),
      'a live script in an embedded HTML preview to resize its transcript row'
    );
    assert.equal(requests, 0, 'An HTML preview reached a network listener');

    await dom(click(at('html-mode-code')));
    await until(
      () =>
        dom(
          '!document.querySelector("[data-page-id]") && ' + one(at('code-card')) + '.textContent.includes("Packaged HTML preview")'
        ),
      'switching the HTML page back to source'
    );
    await rpc('newChat');
  } finally {
    await new Promise((resolve) => server.close(resolve));
  }
}

/** Runs inside the packaged Electron test app with its real native bridge and a disposable data directory. */
async function verifyAuxiliary({ rpc, win, root, dataDir }) {
  assert.equal(path.dirname(dataDir), root);
  await assert.rejects(rpc('aux.quickAsk'));
  // A chat asks for Analytics as it always has. The main process answers with the window
  // the renderer draws, which holds the app's dashboard for as long as it is open.
  const analyticsWindow = () =>
    BrowserWindow.getAllWindows().find((window) => window.webContents.getURL() === 'localagent://app/analytics.html');
  assert.equal(analyticsWindow(), undefined);
  assert.equal(await win.webContents.executeJavaScript("window.localAgent.request('aux.analytics')"), true);
  const analytics = analyticsWindow();
  assert.equal(analytics?.isVisible(), headful, 'the Analytics window is open');
  assert.equal(analytics.getTitle(), 'Analytics');
  assert.equal((await rpc('analytics.snapshot', {}, null)).surface, 'analytics');
  assert.equal(await win.webContents.executeJavaScript("window.localAgent.request('aux.analytics')"), true);
  assert.equal(analyticsWindow(), analytics, 'asked for again, it is the same window');
  const analyticsClosed = once(analytics, 'closed');
  analytics.close();
  await analyticsClosed;
  await until(
    () => rpc('analytics.snapshot', {}, null).then(() => false, () => true),
    'the dashboard to be let go with its window'
  );
  // The app has no Settings window of its own to show any more. A chat's request opens
  // the renderer's, once, on each tab it names.
  await assert.rejects(rpc('aux.settings', { tab: 'general' }));
  for (const tab of ['general', 'models', 'agent', 'servers', 'privacy']) {
    assert.equal(await askForSettings(win, { tab }), tab);
    const settings = await settingsWindow();
    const shown =
      one(at('settings-tab', '[data-id="' + tab + '"]')) +
      '?.dataset.state === "active" && ' +
      has(at('settings-pane', '[data-id="' + tab + '"]'));
    await until(() => settings.webContents.executeJavaScript(shown), 'the Settings window on its ' + tab + ' tab');
    assert.equal(settings.getTitle(), 'Settings');
    assert.equal(settings.isVisible(), headful);
  }
  await closeSettings();
  await until(
    () =>
      rpc('settings.snapshot').then(
        () => false,
        () => true
      ),
    'Settings to close with its window'
  );
  focusWindow(win);
  // The chat's settings are a popover of the window's own now: the toolbar button opens
  // it and closes it, and the app has no native popover left to place.
  const dom = (expression) => win.webContents.executeJavaScript(expression);
  await dom(click(at('generation-button')));
  await until(async () => (await rpc('snapshot')).chatSettingsOpen, 'the chat settings to open');
  await until(() => dom(has(at('chat-settings') + ' ' + at('system-prompt-text'))), 'the settings in the window');
  await dom(click(at('generation-button')));
  await until(async () => !(await rpc('snapshot')).chatSettingsOpen, 'the chat settings to close');
  await assert.rejects(rpc('aux.chatSettings', { x: 50, y: 30, width: 30, height: 25 }));
  await assert.rejects(rpc('aux.inspector'));
  await verifyMCP({ rpc, win, root, dataDir });
  focusWindow(win);
  await verifyHTML({ rpc, win, dataDir });
}

module.exports = { verifyAuxiliary };
