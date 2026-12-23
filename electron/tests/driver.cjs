'use strict';

const { app, BrowserWindow, dialog } = require('electron');
const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs');
const path = require('node:path');
const { start } = require('../production.asar/main/application.cjs');
const { surfaces, origin } = require('../production.asar/main/policy.cjs');
const { headful } = require('./desktop.cjs');
const native = require('./native-windows.node');
const { at, one, has, click, setText } = require('./page.cjs');
const { verifyRendererControls } = require('./renderer-controls.cjs');
const { verifyChats, verifyAgentModel } = require('./chats.cjs');
const { verifyAuxiliary } = require('./auxiliary.cjs');
const { verifyParity, verifyParityRelaunch } = require('./parity.cjs');
const { verifyChatParityUI } = require('./chat-parity-ui.cjs');
const { verifySurfaces: verifySurfaceBridges } = require('./surfaces.cjs');
const { verifyAnalyticsWindow } = require('./analytics-window.cjs');
const { verifyTasksWindow } = require('./tasks-window.cjs');
const { verifySettingsWindow } = require('./settings-window.cjs');
const { verifyRemote } = require('./remote.cjs');
const { verifyTraceExport } = require('./trace-export.cjs');
const { captureScreens } = require('./screenshots.cjs');
const openPanelKind = require('./open-panel.node');
const root = process.env.LOCALAGENT_SMOKE_ROOT;
const dataDir = process.env.LOCALAGENT_SMOKE_DATA;
const tasksHome = path.join(root, 'tasks-home');
const privateText = process.env.LOCALAGENT_SMOKE_MARKER;
if (!headful) {
  // Even failures should end the run in the terminal without opening a modal dialog.
  dialog.showErrorBox = () => {
    process.stderr.write('The hidden test app tried to show an error dialog.\n');
    app.exit(1);
  };
  app.on('browser-window-created', (_event, win) => {
    win.once('show', () => {
      process.stderr.write('The hidden test app showed a window.\n');
      app.exit(1);
    });
  });
}
// The app copies to a pasteboard of this run's own, never to the Mac's clipboard. It is
// given back to the system before the app quits.
const pasteboard = 'com.dharllc.LocalAgent.tests.' + randomUUID();
function finish(marker) {
  require('./surface-helper.node').releasePasteboard(pasteboard);
  if (!headful) {
    assert.equal(native.desktopUsed(), false, 'the test app became visible or took focus');
    assert.equal(app.dock.isVisible(), false, 'the test app appeared in the Dock');
  }
  fs.writeFileSync(path.join(root, marker), 'ok');
  app.quit();
}
const delay = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

async function until(read, message, timeout = 8000) {
  const deadline = Date.now() + timeout;
  do {
    const value = await read();
    if (value) return value;
    await delay(30);
  } while (Date.now() < deadline);
  throw new Error('Timed out waiting for ' + message);
}

// Chromium reports every refusal under the content security policy to the console.
// Counting them here, from the moment a renderer exists, misses none made while a page loads.
let policyViolations = 0;
app.on('web-contents-created', (_event, contents) => {
  contents.on('console-message', (event) => {
    if (/Content Security Policy/i.test(event.message)) policyViolations += 1;
  });
});

async function openAttachments(win) {
  await win.webContents.executeJavaScript(click(at('composer-attach')));
  await until(() => openPanelKind() === 'files', 'the native attachment picker to open');
}

let deliberateViolations = 0;
let deliberateInPage = 0;

// The page is held to its content security policy and to the files built into it.
// First that it loaded cleanly, then that each rule really is enforced here.
async function verifyPolicy({ win, dom, blockedRequests }) {
  assert.equal(policyViolations, 0, 'loading the chat window broke its content security policy');
  assert.equal(blockedRequests(), 0, 'loading the chat window asked for something outside its allowlist');
  await dom(`window.policyEvents = 0;
    document.addEventListener('securitypolicyviolation', () => { window.policyEvents += 1; }); undefined`);
  // The policy is in the response header and in the page, and each copy reports a
  // refusal. So a probe is counted by what it raised, not by a fixed number.
  const refused = async (description, attempt) => {
    const before = policyViolations;
    const eventsBefore = await dom('window.policyEvents');
    await dom(attempt);
    await until(() => policyViolations > before, description + ' to be refused');
    await until(async () => (await dom('window.policyEvents')) > eventsBefore, description + ' to raise an event');
    await delay(120);
    deliberateViolations = policyViolations;
    deliberateInPage = await dom('window.policyEvents');
  };
  // A style element without the document's nonce, as injected markup would be.
  await refused(
    'an inline style',
    `{ const style = document.createElement('style'); style.textContent = 'body { outline: 9px solid red }';
       document.head.append(style); window.probeStyle = getComputedStyle(document.body).outlineStyle; style.remove(); }`
  );
  assert.equal(await dom('window.probeStyle'), 'none');
  await refused('a style attribute', `{ const probe = document.createElement('div');
    probe.setAttribute('style', 'color: red'); document.body.append(probe); probe.remove(); }`);
  await refused('an inline script', `{ const script = document.createElement('script');
    script.textContent = 'window.inlineScriptRan = true'; document.head.append(script); script.remove(); }`);
  assert.equal(await dom('window.inlineScriptRan'), undefined);
  await refused('an inline event handler', `{ const probe = document.createElement('button');
    probe.setAttribute('onclick', 'window.inlineHandlerRan = true'); document.body.append(probe);
    probe.click(); probe.remove(); }`);
  assert.equal(await dom('window.inlineHandlerRan'), undefined);
  // Text is never run as code. Chromium throws at once and reports this refusal at
  // most once, some time later, so it is checked by its result and then allowed for.
  for (const attempt of ["(0, eval)('1')", "new Function('return 1')()"])
    assert.equal(
      await dom(`(() => { try { ${attempt}; return 'ran'; } catch (error) { return error.name; } })()`),
      'EvalError'
    );
  assert.equal(
    await dom(`new Promise((resolve) => { setTimeout('window.timerStringRan = true', 0);
      setTimeout(() => resolve(window.timerStringRan), 60); })`),
    undefined
  );
  await delay(300);
  deliberateViolations = policyViolations;
  deliberateInPage = await dom('window.policyEvents');
  await refused('a remote image', `{ const image = new Image(); image.src = 'https://example.invalid/pixel.png'; }`);
  await refused('a remote font', `new FontFace('probe', 'url(https://example.invalid/font.woff2)').load().catch(() => {}); undefined`);
  // A video plays from an object URL the page made of the app's bytes (media-src blob:),
  // and from nothing else: not an address, or a data URL written into the page. (A file is
  // refused before the policy is asked: a page of the app's own scheme may show none.)
  for (const [description, source] of [
    ['a remote video', 'https://example.invalid/clip.mp4'],
    ['a video written into the page', 'data:video/mp4;base64,AAAAGGZ0eXBpc281'],
  ]) {
    await refused(
      description,
      `{ const video = document.createElement('video'); video.muted = true; video.src = ${JSON.stringify(source)};
         document.body.append(video); window.probeVideo = video; }`
    );
    await dom('window.probeVideo.remove()');
  }
  // The nonce the page was served with is not readable from markup, and a made-up one is no use.
  assert.equal(await dom(`document.querySelector('meta[property="csp-nonce"]').getAttribute('nonce')`), '');
  await refused('a style with the wrong nonce', `{ const style = document.createElement('style');
    style.setAttribute('nonce', '__LOCALAGENT_CSP_NONCE__'); style.textContent = 'body { outline: 9px solid red }';
    document.head.append(style); style.remove(); }`);
  // The policy lets a page ask its own origin for a style sheet. Past the policy, only
  // the files built into the app exist: the session refuses the request itself.
  await dom(`{ const link = document.createElement('link'); link.rel = 'stylesheet';
    link.href = 'localagent://app/assets/not-built.css'; document.head.append(link); window.probeLink = link; }`);
  await until(() => blockedRequests() === 1, 'a request for a file that was not built to be refused');
  await dom('window.probeLink.remove()');
  assert.equal(win.webContents.getURL(), 'localagent://app/index.html');
}

// The mechanism windows other than a chat (Settings, Analytics) are added with. This
// registers a kind of its own for the test, with no surface of the app behind it: it
// loads the chat page, which makes it a window of another kind asking for a chat's commands.
async function verifySurfaces({ win, openSurface, emit }) {
  await assert.rejects(openSurface('chat'));
  await assert.rejects(openSurface('unregistered'));
  const probe = await openSurface('probe');
  assert.notEqual(probe.id, win.id);
  assert.equal(await openSurface('probe'), probe, 'a kind other than chat has one window');
  const page = (code) => probe.webContents.executeJavaScript(code);
  assert.equal(await page('typeof require'), 'undefined');
  for (const command of ['snapshot', 'send', 'draft', 'probe.unlisted', 'boot'])
    assert.equal(
      await page(`window.localAgent.request(${JSON.stringify(command)}).then(() => false, () => true)`),
      true,
      'a probe window must not send ' + command
    );
  assert.equal(await page('window.localAgent.attachFiles([]).then(() => false, () => true)'), true);
  await page('window.changes = 0; window.localAgent.onChange(() => { window.changes += 1; }); undefined');
  emit('surfaceChanged', { surface: 'probe' });
  await until(async () => (await page('window.changes')) === 1, 'a change to reach the window of its kind');
  emit('surfaceChanged', { surface: 'settings' });
  emit('changed', { window: String(probe.id) });
  emit('surfaceChanged', { surface: 'probe' });
  await until(async () => (await page('window.changes')) === 2, 'the second change');
  const closed = once(probe, 'closed');
  probe.close();
  await closed;
  emit('surfaceChanged', { surface: 'probe' });
  const again = await openSurface('probe');
  assert.notEqual(again, probe);
  const closedAgain = once(again, 'closed');
  again.close();
  await closedAgain;
}

async function verifyOpenPanels({ rpc, createWindow }) {
  for (const kind of ['files', 'folder']) {
    const window = await createWindow({});
    const dom = (code) => window.webContents.executeJavaScript(code);
    const snapshot = () => rpc('snapshot', {}, window);
    try {
      await until(() => dom(one(at('sidebar-version')) + '?.textContent.startsWith("v")'), 'the chat renderer');
      const chatID = await until(async () => {
        const state = await snapshot();
        return state.canAttach && state.chatID;
      }, 'the chat to load');
      if (kind === 'files') {
        await openAttachments(window);
      } else {
        await rpc('sessionType', { type: 'agent' }, window);
        // An agent chat with no folder asks for one on the composer.
        await until(() => dom(has(at('session-folder-choose'))), 'agent mode');
        assert.equal(await dom(one(at('session-folder-choose')) + '.textContent'), 'Choose Folder…');
        await dom(click(at('session-folder-choose')));
        await until(() => openPanelKind() === 'folder', 'the native working-folder picker to open');
      }

      await dom(setText(at('composer-draft'), 'Still editing'));
      await until(
        async () => (await snapshot()).draft === 'Still editing',
        'a draft edit with the ' + kind + ' picker open'
      );
      assert.equal(openPanelKind(), kind);
      await dom(click(at('sidebar-new-chat')));
      await until(async () => (await snapshot()).chatID !== chatID, 'switching chats with the picker open');
      assert.equal(openPanelKind(), kind);
    } finally {
      const closed = once(window, 'closed');
      window.close();
      await closed;
    }
    await until(() => openPanelKind() === null, 'the picker to close with its chat window');
  }
  process.stdout.write('Draft edits and chat switches passed with both native pickers open.\n');
}

async function verify() {
  surfaces.set('probe', {
    entry: origin + '/index.html',
    commands: new Set(['probe.listed', 'snapshot', 'send']),
    window: { width: 420, height: 320, title: 'Probe' },
    bridged: false,
  });
  const {
    win,
    rpc: request,
    onEvent,
    createWindow,
    openSurface,
    emit,
    blockedRequests,
  } = await start({
    dataDir,
    showWindows: headful,
    pasteboard,
    // The tasks' launch agent is written here, and never loaded (tasks-window.cjs).
    tasksHome,
  });
  const rpc = (name, args = {}, target = win) => request(name, args, target);
  const expectedFile = path.join(root, 'expected-windows.json');
  if (process.env.LOCALAGENT_SMOKE_RELAUNCH === '1') {
    await verifyParityRelaunch({ rpc, createWindow, dataDir });
    const restored = BrowserWindow.getAllWindows();
    const expectedIDs = JSON.parse(fs.readFileSync(expectedFile));
    assert.equal(restored.length, expectedIDs.length, 'only saved windows reopen');
    const states = await Promise.all(restored.map((window) => rpc('snapshot', {}, window)));
    assert.ok(states.every((state) => !state.anonymous && state.draft === ''));
    assert.deepEqual(states.map((state) => state.chatID).sort(), expectedIDs.sort());
    if (headful) {
      const groups = await request('windowGroups');
      assert.ok(groups.some((group) => group.length === 2), 'the two saved tabs reopen together');
    }
    // Where the window was and how large: a saved chat's window reopens there.
    const frame = JSON.parse(fs.readFileSync(path.join(root, 'expected-frame.json')));
    assert.ok(
      restored.every((window) => {
        const bounds = window.getBounds();
        return ['x', 'y', 'width', 'height'].every((key) => Math.abs(bounds[key] - frame[key]) <= 2);
      }),
      'the saved window reopens where it was and as large: ' +
        JSON.stringify(restored.map((window) => window.getBounds()))
    );
    finish('restored');
    return;
  }
  const dom = (code) => win.webContents.executeJavaScript(code);
  await until(
    () => dom(one(at('sidebar-version')) + '?.textContent.startsWith("v")'),
    'the production chat renderer'
  );
  await verifyPolicy({ win, dom, blockedRequests });
  assert.equal(await dom('typeof require'), 'undefined');
  assert.equal(await dom('typeof process'), 'undefined');
  assert.equal(await dom('Boolean(window.localAgent?.request)'), true);
  for (const cmd of ['open', 'close', 'boot', 'attachPaths']) {
    assert.equal(
      await dom(`window.localAgent.request(${JSON.stringify(cmd)}).then(() => false, () => true)`),
      true
    );
  }
  await dom(click(at('sidebar-version')));
  await until(
    () => dom(one(at('changelog-text')) + '?.textContent.includes("0.")'),
    'the bundled changelog'
  );
  assert.equal(await dom(one(at('workspace')) + '.hidden'), true);
  await dom(click(at('changelog-back')));
  await until(() => dom('!' + has(at('changelog')) + ' && !' + one(at('workspace')) + '.hidden'), 'returning to the chat');
  // Network requests from the trusted renderer also fail. This local listener is an
  // independent check on the browser, above and beyond asserting preferences in JS.
  const listener = require('node:net').createServer((socket) => {
    listener.seen = true;
    socket.destroy();
  });
  listener.listen(0, '127.0.0.1');
  await once(listener, 'listening');
  try {
    const url = 'http://127.0.0.1:' + listener.address().port + '/';
    const before = policyViolations;
    assert.ok(await dom(`fetch(${JSON.stringify(url)}).then(() => false, () => true)`));
    assert.equal(listener.seen, undefined);
    await until(() => policyViolations > before, 'the refused request to be reported');
    await delay(120);
    deliberateViolations = policyViolations;
    deliberateInPage = await dom('window.policyEvents');
  } finally {
    await new Promise((resolve) => listener.close(resolve));
  }

  await verifySurfaces({ win, openSurface, emit });
  if (headful) await verifyOpenPanels({ rpc, createWindow });
  if (process.env.LOCALAGENT_ELECTRON_AGENT_MODEL) {
    await verifyAgentModel({
      rpc,
      onEvent,
      createWindow,
      openAttachments: headful ? openAttachments : undefined,
      root,
      dataDir,
      model: process.env.LOCALAGENT_ELECTRON_AGENT_MODEL,
    });
  }
  await verifyChats({ rpc, win, onEvent, createWindow, root, dataDir });
  await verifyRendererControls({ rpc, win, root, dataDir });
  await verifySurfaceBridges({ rpc, onEvent, root, dataDir });
  await verifyAnalyticsWindow({ rpc, win, onEvent, openSurface, root, dataDir });
  await verifyTasksWindow({ rpc, win, onEvent, openSurface, root, dataDir, tasksHome });
  await verifySettingsWindow({ win, rpc, openSurface, emit, root, dataDir, violations: () => policyViolations });
  await verifyAuxiliary({ rpc, win, onEvent, root, dataDir });
  await verifyParity({ rpc, win, createWindow, root, dataDir });
  await verifyChatParityUI({ rpc, createWindow, root, dataDir, blockedRequests, violations: () => policyViolations });
  await verifyTraceExport({ rpc, createWindow, root, dataDir, pasteboard });
  await captureScreens({ rpc: request, createWindow, openSurface, root, dataDir });
  const anonymous = await createWindow({ anonymous: true });
  const privateDOM = (source) => anonymous.webContents.executeJavaScript(source);
  await until(
    () => privateDOM(has(at('composer-draft')) + ' && !' + has(at('sidebar')) + ' && !' + has(at('sidebar-toggle'))),
    'anonymous window'
  );
  assert.equal(await privateDOM(one(at('anonymous-badge')) + '.textContent'), 'Zero retention');
  assert.equal(await privateDOM('getComputedStyle(document.documentElement).colorScheme'), 'dark');
  await privateDOM(setText(at('composer-draft'), privateText));
  await until(async () => (await rpc('snapshot', {}, anonymous)).draft === privateText, 'an anonymous draft');

  if (process.env.LOCALAGENT_MODEL_TESTS === '1') {
    await rpc('sessionType', { type: 'chat' }, anonymous);
    const desired = process.env.LOCALAGENT_ELECTRON_MODEL;
    const model = await until(
      async () => {
        const state = await rpc('snapshot', {}, anonymous);
        return state.models.find(
          (item) => !item.unavailableReason && (!desired || item.id.includes(desired))
        );
      },
      'a locally installed compatible model',
      20000
    );
    await rpc('selectModel', { id: model.id }, anonymous);
    await until(async () => (await rpc('snapshot', {}, anonymous)).canSend, 'the selected model');
    await privateDOM(click(at('composer-send')));
    if (headful) await openAttachments(anonymous);
    // Qwen4 can display text before SampledTokenTally credits its first token.
    // Wait for live progress too so Stop exercises a response with measured output.
    await until(
      async () => {
        const state = await rpc('snapshot', {}, anonymous);
        if (state.memory) await rpc('confirmMemory', {}, anonymous);
        return state.messages.some(
          (row) => row.role === 'assistant' && row.speed && (row.text || row.thinking || row.content)
        );
      },
      'real MLX tokens and live speed in an Electron chat',
      120000
    );
    await privateDOM(click(at('composer-stop')));
    await until(async () => !(await rpc('snapshot', {}, anonymous)).busy, 'model cancellation', 45000);
    assert.equal((await rpc('snapshot', {}, anonymous)).messages.at(-1)?.status, 'cancelled');
    if (headful) assert.equal(openPanelKind(), 'files');
    const counts = require('node:child_process')
      .execFileSync('sqlite3', [
        path.join(dataDir, 'localagent.sqlite'),
        'SELECT COUNT(*) FROM generations WHERE output_tokens > 0;',
      ])
      .toString()
      .trim();
    assert.ok(Number(counts) >= 1, 'the in-process engine recorded response metrics');
    if (model.note?.includes('Images')) {
      const fixture = path.join(root, 'shapes.png');
      assert.ok(fs.existsSync(fixture), 'the isolated vision test image exists');
      await rpc('attachPaths', { paths: [fixture] }, anonymous);
      await until(
        async () => (await rpc('snapshot', {}, anonymous)).attachments.length === 1,
        'image normalization'
      );
      const prompt = 'Which shape is red in the picture? Give a brief answer.';
      await privateDOM(setText(at('composer-draft'), prompt));
      await until(async () => (await rpc('snapshot', {}, anonymous)).canSend, 'the image prompt');
      await privateDOM(click(at('composer-send')));
      await until(
        async () => {
          const state = await rpc('snapshot', {}, anonymous);
          return (
            !state.busy &&
            state.messages.some((row) => row.role === 'user' && row.text === prompt) &&
            state.messages.at(-1)?.role === 'assistant' &&
            state.messages.at(-1)?.status === 'complete'
          );
        },
        'a completed vision response',
        120000
      );
      const measured = require('node:child_process')
        .execFileSync('sqlite3', [
          path.join(dataDir, 'localagent.sqlite'),
          'SELECT COUNT(*) FROM generations WHERE images = 1 AND output_tokens > 0;',
        ])
        .toString()
        .trim();
      assert.ok(Number(measured) >= 1, 'the completed turn counted one real image');
      process.stdout.write('Real local MLX vision response and image metrics passed.\n');
    }
    process.stdout.write('Real local MLX generation, cancellation and metrics passed.\n');
  }
  await verifyRemote({ request, dataDir, anonymous, until });
  const closed = once(anonymous, 'closed');
  anonymous.close();
  await closed;
  // Both runs restore two saved chats and exclude an anonymous one. Only a
  // visible macOS window can host the native tabs and share their frame.
  let second;
  if (headful) {
    const created = once(app, 'browser-window-created');
    win.emit('new-window-for-tab');
    [, second] = await created;
    await until(async () => {
      const groups = await request('windowGroups');
      return groups.some(group => group.includes(String(win.id)) && group.includes(String(second.id)));
    }, 'the native new-tab button');
  } else {
    second = await createWindow();
  }
  await createWindow({ anonymous: true });
  const chatIDs = await Promise.all(
    [win, second].map(async (window) => (await rpc('snapshot', {}, window)).chatID)
  );
  fs.writeFileSync(expectedFile, JSON.stringify(chatIDs));
  win.setBounds({ x: 140, y: 110, width: 980, height: 660 });
  if (!headful) second.setBounds(win.getNormalBounds());
  fs.writeFileSync(path.join(root, 'expected-frame.json'), JSON.stringify(win.getNormalBounds()));
  if (headful) {
    const groups = await request('windowGroups');
    assert.ok(
      groups.some((group) => group.includes(String(win.id)) && group.includes(String(second.id))),
      'native macOS tab group'
    );
  }
  // Every window opened above, with its menus, dialogs and popovers, stayed inside the
  // policy: nothing was refused but what this test asked for on purpose.
  assert.equal(policyViolations, deliberateViolations, 'the renderer broke its content security policy');
  assert.equal(
    await dom('window.policyEvents'),
    deliberateInPage,
    'a securitypolicyviolation event was raised in the first window'
  );
  assert.equal(blockedRequests(), 1, 'the renderer asked for something outside its allowlist');
  finish('finished');
}

verify().catch((error) => {
  // Only the isolated test runner emits assertion diagnostics.
  process.stderr.write(String(error.stack) + '\n');
  app.exit(1);
});
