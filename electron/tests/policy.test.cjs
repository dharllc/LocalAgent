'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { randomUUID } = require('node:crypto');
const {
  contentSecurityPolicy,
  entryURL,
  noncePlaceholder,
  origin,
  rendererAssets,
  rendererCommands,
  serve,
  surfaceAllows,
  surfaces,
} = require('../main/policy.cjs');
const { SavedWindows, placeFrame } = require('../main/restoration.cjs');

test('only persistent window IDs survive a relaunch', (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'localagent-windows-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const saved = new SavedWindows(root);
  const chatID = randomUUID();
  saved.write([{ anonymous: true, chatID: randomUUID() }]);
  assert.deepEqual(fs.readdirSync(root), []);
  saved.write([
    { anonymous: false, chatID, title: 'private title' },
    { anonymous: true, chatID: randomUUID() },
  ]);
  assert.equal(fs.readFileSync(path.join(root, 'windows.json'), 'utf8'), JSON.stringify([chatID]));
  assert.deepEqual(new SavedWindows(root).read(), [{ ids: [chatID] }]);
  fs.writeFileSync(path.join(root, 'windows.json'), '{');
  assert.deepEqual(new SavedWindows(root).read(), []);
  saved.write([]);
  assert.deepEqual(fs.readdirSync(root), []);
});

test('tab membership survives a relaunch with anonymous and closing tabs omitted', (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'localagent-tabs-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const saved = new SavedWindows(root);
  const first = randomUUID(),
    second = randomUUID(),
    single = randomUUID();
  saved.write([
    { chatID: first, tabGroup: 1 },
    { chatID: randomUUID(), anonymous: true, tabGroup: 1 },
    { chatID: second, tabGroup: 1 },
    { chatID: randomUUID(), closing: true },
    { chatID: single },
  ]);
  assert.deepEqual(saved.read(), [{ ids: [first, second] }, { ids: [single] }]);
});

test('a window reopens where it was and as large, with its tabs', (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'localagent-frames-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const saved = new SavedWindows(root);
  const first = randomUUID(),
    second = randomUUID(),
    single = randomUUID();
  const frame = { x: 80, y: 60, width: 900, height: 640 };
  saved.write([
    { chatID: first, tabGroup: 1, frame },
    { chatID: second, tabGroup: 1, frame: { x: 0, y: 0, width: 10, height: 10 } },
    { chatID: single, frame: { x: 1, y: 2, width: 0, height: 5 } },
    { chatID: randomUUID(), anonymous: true, frame },
  ]);
  // Only the frame and the chats are written: nothing a window shows.
  assert.equal(
    fs.readFileSync(path.join(root, 'windows.json'), 'utf8'),
    JSON.stringify([{ chats: [first, second], frame }, single])
  );
  assert.deepEqual(new SavedWindows(root).read(), [{ ids: [first, second], frame }, { ids: [single] }]);

  // A file saved before frames were kept still reads, and a bad frame is left out.
  fs.writeFileSync(
    path.join(root, 'windows.json'),
    JSON.stringify([first, [second], { chats: single, frame: { x: 'a', y: 0, width: 5, height: 5 } }])
  );
  assert.deepEqual(new SavedWindows(root).read(), [{ ids: [first] }, { ids: [second] }, { ids: [single] }]);
});

test('a saved frame goes back where it was only while it can be seen', () => {
  const displays = [
    { x: 0, y: 0, width: 1512, height: 944 },
    { x: 1512, y: -200, width: 2560, height: 1415 },
  ];
  const frame = { x: 1700, y: 100, width: 1000, height: 700 };
  assert.deepEqual(placeFrame(frame, displays), frame);
  // Mostly off the edge, with 120 points still showing: left where it was.
  assert.deepEqual(placeFrame({ x: -880, y: 40, width: 1000, height: 700 }, displays), {
    x: -880,
    y: 40,
    width: 1000,
    height: 700,
  });
  // On a display that is gone: the same size, placed by the system.
  assert.deepEqual(placeFrame({ x: 5000, y: 100, width: 1000, height: 700 }, displays), {
    width: 1000,
    height: 700,
  });
  assert.equal(placeFrame(undefined, displays), undefined);
  assert.equal(placeFrame({ x: 0, y: 0, width: -1, height: 5 }, displays), undefined);
});

test('a renderer cannot administer the app or send native pointers or filesystem paths', () => {
  for (const name of ['boot', 'quit', 'open', 'close', 'windowGroups', 'attachPaths'])
    assert.equal(rendererCommands.has(name), false);
  for (const name of ['send', 'stop', 'snapshot', 'chooseAttachments', 'answerPermission'])
    assert.ok(rendererCommands.has(name));
});

// Every command a chat window sends. Written out here, apart from the list in
// main/policy.cjs, so that a command added to one is weighed in the other.
const chatControls = `
  snapshot markdown draft send stop selectModel pickerOpen pickerClose refreshModels
  search selectChat newChat deleteChat sessionType chooseFolder revealFolder setServer resetServerGrants
  serverSettings permissionMode answerPermission confirmAlways cancelAlways confirmMemory cancelMemory
  confirmRerun cancelRerun cancelReading regenerate retry continueTurn copy thinking beginEdit editDraft commitEdit
  cancelEdit chooseAttachments pasteFiles removeAttachment dismissAttachment attachmentPreview
  removeQueued moveQueued resumeQueue dismissStorage
  skillSettings setInspector revealChangedFile chatSettings setChatSetting setSystemPrompt resetChatSettings
  toolImage copyImage saveImage setImageHidden toolVideo saveVideo
  copyTrace dismissTrace
  aux.settings aux.analytics aux.tasks aux.pages openLink copyText changelog
`
  .trim()
  .split(/\s+/);

test('a chat window sends its own controls and nothing else', () => {
  assert.equal(chatControls.length, 68);
  assert.deepEqual([...rendererCommands].sort(), [...chatControls].sort());
  assert.equal(surfaces.get('chat').commands, rendererCommands);
  for (const name of chatControls) assert.ok(surfaceAllows('chat', name), name);
});

test('a chat window draws its own panels, and can never name a working folder', () => {
  // What the renderer draws from the snapshot: skills, the inspector, the chat's
  // generation settings and generated images and videos.
  for (const name of [
    'skillSettings',
    'setInspector',
    'revealChangedFile',
    'chatSettings',
    'setChatSetting',
    'setSystemPrompt',
    'resetChatSettings',
    'toolImage',
    'copyImage',
    'saveImage',
    'setImageHidden',
    'toolVideo',
    'saveVideo',
  ]) {
    assert.ok(rendererCommands.has(name), name);
    assert.ok(surfaceAllows('chat', name), name);
  }
  // The bridge has these for the main process and the packaged tests only.
  for (const name of ['setWorkingFolder', 'offeredTools']) {
    assert.equal(rendererCommands.has(name), false, name);
    assert.equal(surfaceAllows('chat', name), false, name);
  }
  // The native inspector overlay and settings popover are gone, and so are their requests.
  for (const name of ['aux.inspector', 'aux.chatSettings']) assert.equal(surfaceAllows('chat', name), false, name);
  // A video is hidden as a picture is, with its id; it is never copied, and no other
  // window may ask for one.
  for (const name of ['copyVideo', 'setVideoHidden']) assert.equal(surfaceAllows('chat', name), false, name);
  for (const kind of ['settings', 'analytics', 'tasks'])
    for (const name of ['toolVideo', 'saveVideo', 'toolImage']) assert.equal(surfaceAllows(kind, name), false, kind + ' ' + name);
});

test('each kind of window may send only its own commands', (t) => {
  assert.deepEqual([...surfaces.keys()], ['chat', 'settings', 'analytics', 'tasks'], 'the windows the app has');
  assert.equal(surfaces.get('chat').entry, entryURL);
  assert.equal(entryURL, 'localagent://app/index.html');
  assert.ok(surfaceAllows('chat', 'send'));
  assert.ok(surfaceAllows('chat', 'aux.pages'));
  for (const name of ['boot', 'attachPaths', 'settings.snapshot', '', undefined, 'constructor', 'toString'])
    assert.equal(surfaceAllows('chat', name), false);
  assert.equal(surfaceAllows('probe', 'probe.load'), false, 'an unregistered kind may send nothing');
  assert.equal(surfaceAllows(undefined, 'send'), false);

  // How a kind is added. Its commands carry its name, so a slip in one list
  // can never let it send a chat's commands or another kind's.
  surfaces.set('probe', {
    entry: origin + '/probe.html',
    commands: new Set(['probe.load', 'probe.save', 'send', 'settings.snapshot']),
  });
  t.after(() => surfaces.delete('probe'));
  assert.ok(surfaceAllows('probe', 'probe.load'));
  assert.ok(surfaceAllows('probe', 'probe.save'));
  for (const name of ['send', 'snapshot', 'settings.snapshot', 'probe.erase', 'probe'])
    assert.equal(surfaceAllows('probe', name), false);
  assert.equal(surfaceAllows('chat', 'probe.load'), false);
});

// Every control of the Settings window, by the command it sends. Written out here, apart
// from the list in main/policy.cjs, so that a command added to one is weighed in the other.
const settingsControls = `
  snapshot selectTab copyText
  general.setAppearance general.setDefaultSessionType general.setShowMenuBarIcon general.setShowStatsLine general.setDisplayThinking general.setRenderHTML
  models.addFolder models.removeFolder models.resetFolders models.setIdleUnload models.setResponsesAtOnce models.setEnabled models.setAlias models.setImageModel models.setVideoModel
  generation.setScope generation.setValue generation.setEnabled generation.reset generation.resetAll
  generation.setSystemPrompt generation.setSystemPromptOff generation.resetSystemPrompt
  agent.setTool agent.setImageTool agent.setVideoTool agent.resetTools agent.revoke
  agent.setStepLimit agent.resetStepLimit
  servers.select servers.setEnabled servers.tryAgain servers.copyDetails servers.paste
  servers.copyAgentPrompt servers.add servers.revealFile servers.copyPath servers.test servers.edit
  servers.remove servers.confirmRemoval servers.cancelRemoval servers.setToolOffered
  servers.setToolPermission
  servers.editor.setName servers.editor.setCommand servers.editor.addArgument
  servers.editor.setArgument servers.editor.removeArgument servers.editor.addVariable
  servers.editor.setVariable servers.editor.removeVariable servers.editor.save servers.editor.cancel
  servers.import.setText servers.import.add servers.import.done
  skills.select skills.setOn skills.setAgentSaves skills.new skills.paste skills.addFolder skills.edit
  skills.reveal skills.copyFolderPath skills.remove skills.confirmRemoval skills.cancelRemoval
  skills.confirmReplacement skills.cancelReplacement
  skills.editor.setText skills.editor.save skills.editor.cancel
  privacy.request privacy.confirm privacy.cancel
`
  .trim()
  .split(/\s+/)
  .map((name) => 'settings.' + name);

test('the Settings window sends its own controls and nothing else', () => {
  const settings = surfaces.get('settings');
  assert.equal(settings.entry, 'localagent://app/settings.html');
  assert.equal(settings.window.title, 'Settings');
  assert.equal(settingsControls.length, 82);
  assert.deepEqual([...settings.commands].sort(), [...settingsControls].sort());
  for (const name of settingsControls) assert.ok(surfaceAllows('settings', name), name);
  // The main process opens and closes the surface with its window. A filesystem path, or
  // text the window did not type, never comes from a renderer.
  for (const name of [
    'settings.open',
    'settings.close',
    'settings.models.addFolderPath',
    'settings.skills.addFolderPath',
    'settings.servers.import.begin',
  ]) {
    assert.equal(surfaceAllows('settings', name), false, name);
    assert.equal(surfaceAllows('chat', name), false, name);
  }
  // Nor a chat's commands, another window's, or the app's own.
  for (const name of [
    ...rendererCommands,
    'analytics.snapshot',
    'analytics.exportTo',
    'boot',
    'quit',
    'open',
    'close',
    'attachPaths',
    'settings',
    'settings.',
  ])
    assert.equal(surfaceAllows('settings', name), false, name);
  for (const name of settingsControls) assert.equal(surfaceAllows('chat', name), false, name);
  // A code block of a skill is copied by the main process, as a chat's is: the Settings
  // window names it as its own, and no other window can send it.
  assert.ok(surfaceAllows('settings', 'settings.copyText'));
  assert.equal(surfaceAllows('settings', 'copyText'), false);
  assert.equal(surfaceAllows('chat', 'settings.copyText'), false);
  assert.equal(surfaceAllows('analytics', 'settings.copyText'), false);
});

test('the Analytics window may send the dashboard’s commands and nothing else', () => {
  const analytics = surfaces.get('analytics');
  assert.equal(analytics.entry, 'localagent://app/analytics.html');
  assert.deepEqual(analytics.window, { title: 'Analytics', width: 940, height: 780, minWidth: 800, minHeight: 460 });
  // Exactly the renderer's commands of the bridge contract.
  assert.deepEqual([...analytics.commands].sort(), [
    'analytics.export',
    'analytics.resetFilters',
    'analytics.selectModel',
    'analytics.setCustomRange',
    'analytics.setModel',
    'analytics.setOrigin',
    'analytics.snapshot',
    'analytics.sort',
    'analytics.setRange',
  ].sort());
  for (const name of analytics.commands) assert.ok(surfaceAllows('analytics', name), name);
  // The window's lifecycle is the main process's (by convention `analytics.open` and
  // `analytics.close`, as for every kind but chat), and so is an export to a path. The
  // dashboard follows the tables by itself: reading them again (`analytics.refresh`) is
  // for rows a test wrote from another process.
  assert.notEqual(analytics.bridged, false);
  for (const name of ['analytics.open', 'analytics.close', 'analytics.exportTo', 'analytics.refresh', 'analytics'])
    assert.equal(surfaceAllows('analytics', name), false, name);
  // Nothing of a chat's, of Settings', or of the app's own.
  for (const name of [
    ...rendererCommands,
    'settings.snapshot',
    'settings.privacy.confirm',
    'settings.open',
    'boot',
    'quit',
    'open',
    'close',
    'attachPaths',
  ])
    assert.equal(surfaceAllows('analytics', name), false, name);
  // And no other window may send the dashboard's.
  for (const name of [...analytics.commands, 'analytics.open', 'analytics.close', 'analytics.exportTo']) {
    assert.equal(surfaceAllows('chat', name), false, name);
    assert.equal(rendererCommands.has(name), false, name);
  }
  // A chat still asks for the window by the name it always used; the main process answers it.
  assert.ok(surfaceAllows('chat', 'aux.analytics'));
  // The sidebar's Scheduled row asks for the Tasks window the same way, and no other window may.
  assert.ok(surfaceAllows('chat', 'aux.tasks'));
  for (const kind of ['settings', 'analytics', 'tasks']) assert.equal(surfaceAllows(kind, 'aux.tasks'), false, kind);
});

test('the Tasks window may send the task’s commands and nothing else', () => {
  const tasks = surfaces.get('tasks');
  assert.equal(tasks.entry, 'localagent://app/tasks.html');
  assert.deepEqual(tasks.window, { title: 'Tasks', width: 960, height: 720, minWidth: 760, minHeight: 480 });
  // One command for each control the window draws, and the read.
  assert.deepEqual([...tasks.commands].sort(), [
    'tasks.addOrganizer',
    'tasks.cancelEdit',
    'tasks.chooseDestinationFolder',
    'tasks.chooseDraftFolder',
    'tasks.chooseWatchedFolder',
    'tasks.clearDraftFolder',
    'tasks.clearRuns',
    'tasks.delete',
    'tasks.dismissProblem',
    'tasks.edit',
    'tasks.new',
    'tasks.openRun',
    'tasks.organizeExisting',
    'tasks.revealDestination',
    'tasks.revealItem',
    'tasks.runNow',
    'tasks.select',
    'tasks.setAcceptsAnyImageName',
    'tasks.setActive',
    'tasks.setDraftCadence',
    'tasks.setDraftCron',
    'tasks.setDraftDay',
    'tasks.setDraftInstructions',
    'tasks.setDraftInterval',
    'tasks.setDraftMinute',
    'tasks.setDraftMode',
    'tasks.setDraftModel',
    'tasks.setDraftName',
    'tasks.setDraftTime',
    'tasks.setInstructions',
    'tasks.setMinimumConfidence',
    'tasks.setModel',
    'tasks.setTrigger',
    'tasks.setUncertain',
    'tasks.snapshot',
    'tasks.submit',
    'tasks.toggleRun',
  ]);
  for (const name of tasks.commands) assert.ok(surfaceAllows('tasks', name), name);
  assert.notEqual(tasks.bridged, false);
  // The window's lifecycle is the main process's, and so is a folder named by its path:
  // the window asks for the app's own chooser and is never given, or gives, a path.
  const paths = ['tasks.setWatchedFolderPath', 'tasks.setDestinationFolderPath', 'tasks.setDraftFolderPath'];
  const mainOnly = ['tasks.open', 'tasks.close', ...paths];
  for (const name of [...mainOnly, 'tasks', 'tasks.setWatchedFolder', 'tasks.setDestinationFolder', 'tasks.setEnabled'])
    assert.equal(surfaceAllows('tasks', name), false, name);
  // Nothing of a chat's, of another window's, or of the app's own.
  for (const name of [
    ...rendererCommands,
    'settings.snapshot',
    'analytics.snapshot',
    'analytics.export',
    'boot',
    'quit',
    'open',
    'close',
    'attachPaths',
  ])
    assert.equal(surfaceAllows('tasks', name), false, name);
  // And no other window may send the task's.
  for (const name of [...tasks.commands, ...mainOnly]) {
    assert.equal(rendererCommands.has(name), false, name);
    for (const kind of ['chat', 'settings', 'analytics']) assert.equal(surfaceAllows(kind, name), false, kind + ' ' + name);
  }
});

test('the content security policy admits bundled code and styles and nothing written into the page', () => {
  // The whole policy, word for word: loosening any part of it shows here.
  assert.equal(
    contentSecurityPolicy(),
    [
      "default-src 'none'",
      "script-src 'self'",
      "style-src 'self'",
      "img-src 'self' data:",
      'media-src blob:',
      "font-src 'none'",
      "connect-src 'none'",
      "frame-src 'none'",
      "object-src 'none'",
      "form-action 'none'",
      "base-uri 'none'",
      "frame-ancestors 'none'",
    ].join('; ')
  );
  const directives = (policy) => Object.fromEntries(policy.split('; ').map((part) => part.split(/ (.*)/s)));
  const plain = directives(contentSecurityPolicy());
  assert.equal(plain['default-src'], "'none'");
  assert.equal(plain['script-src'], "'self'");
  assert.equal(plain['style-src'], "'self'");
  assert.equal(plain['img-src'], "'self' data:");
  // A generated video plays from an object URL the page made of the app's bytes, and from
  // nothing else: not a file, not an address, not a data URL written into the page.
  assert.equal(plain['media-src'], 'blob:');
  for (const name of ['connect-src', 'font-src', 'frame-src', 'object-src', 'form-action', 'base-uri', 'frame-ancestors'])
    assert.equal(plain[name], "'none'");
  const page = contentSecurityPolicy('bm9uY2U=');
  assert.equal(directives(page)['style-src'], "'self' 'nonce-bm9uY2U='");
  assert.equal(directives(page)['script-src'], "'self'", 'the nonce is for styles only');
  assert.equal(page, contentSecurityPolicy().replace("style-src 'self'", "style-src 'self' 'nonce-bm9uY2U='"));
  for (const policy of [contentSecurityPolicy(), page]) {
    assert.doesNotMatch(policy, /unsafe-inline|unsafe-eval|unsafe-hashes|\*|https?:|wasm/);
    // `blob:` is for media, and only for media.
    assert.equal(policy.split('; ').filter((part) => part.includes('blob:')).join(), 'media-src blob:');
  }
});

test('only the built files are served, by exact address, each page with a nonce of its own', async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'localagent-renderer-'));
  const outside = fs.mkdtempSync(path.join(os.tmpdir(), 'localagent-outside-'));
  t.after(() => {
    fs.rmSync(root, { recursive: true, force: true });
    fs.rmSync(outside, { recursive: true, force: true });
  });
  const page = '<meta property="csp-nonce" nonce="' + noncePlaceholder + '"><link nonce="' + noncePlaceholder + '">';
  fs.mkdirSync(path.join(root, 'assets/deep'), { recursive: true });
  fs.writeFileSync(path.join(root, 'index.html'), page);
  fs.writeFileSync(path.join(root, 'settings.html'), page);
  fs.writeFileSync(path.join(root, 'assets/chat-B1_a-9.js'), 'export {}');
  fs.writeFileSync(path.join(root, 'assets/chat-B1_a-9.css'), 'body{}');
  fs.writeFileSync(path.join(root, 'assets/deep/chunk.js'), 'export {}');
  // None of these is part of the renderer's namespace.
  fs.writeFileSync(path.join(root, 'assets/chat-B1_a-9.js.map'), '{}');
  fs.writeFileSync(path.join(root, 'assets/font.woff2'), '');
  fs.writeFileSync(path.join(root, 'assets/picture.svg'), '<svg/>');
  fs.writeFileSync(path.join(root, '.hidden.js'), '');
  fs.writeFileSync(path.join(root, 'assets/space name.js'), '');
  fs.writeFileSync(path.join(outside, 'secret.js'), 'secret');
  fs.symlinkSync(path.join(outside, 'secret.js'), path.join(root, 'assets/linked.js'));
  fs.symlinkSync(outside, path.join(root, 'linked'));

  const assets = await rendererAssets(root);
  assert.deepEqual([...assets.keys()].sort(), [
    origin + '/assets/chat-B1_a-9.css',
    origin + '/assets/chat-B1_a-9.js',
    origin + '/assets/deep/chunk.js',
    origin + '/index.html',
    origin + '/settings.html',
  ]);
  // The handler looks an address up; it never builds a path from one.
  for (const address of [
    origin + '/assets/../index.html',
    origin + '/index.html?x',
    origin + '/index.html#x',
    origin + '/INDEX.html',
    origin + '//index.html',
    origin + '/linked/secret.js',
    origin + '/assets/linked.js',
    'localagent://other/index.html',
    'file://' + path.join(outside, 'secret.js'),
  ])
    assert.equal(assets.has(address), false, address);

  const first = serve(assets.get(origin + '/index.html'));
  const second = serve(assets.get(origin + '/index.html'));
  const nonce = /nonce="([A-Za-z0-9+/=]{24})"/.exec(await first.clone().text())[1];
  const html = await first.text();
  assert.equal(html.includes(noncePlaceholder), false);
  assert.equal(html.split(nonce).length - 1, 2, 'every placeholder becomes the nonce');
  assert.equal(first.headers.get('Content-Security-Policy'), contentSecurityPolicy(nonce));
  assert.equal(first.headers.get('Content-Type'), 'text/html; charset=utf-8');
  assert.equal(first.headers.get('Cache-Control'), 'no-store');
  assert.equal(first.headers.get('X-Content-Type-Options'), 'nosniff');
  assert.equal((await second.text()).includes(nonce), false, 'a nonce is used once');

  const script = serve(assets.get(origin + '/assets/chat-B1_a-9.js'));
  assert.equal(script.headers.get('Content-Type'), 'application/javascript; charset=utf-8');
  assert.equal(script.headers.get('Content-Security-Policy'), contentSecurityPolicy());
  assert.equal(await script.text(), 'export {}');
});

test('the built renderer is static files with nothing inline and nothing remote', async (t) => {
  const built = path.join(__dirname, '../build/renderer');
  if (!fs.existsSync(path.join(built, 'index.html'))) {
    t.skip('npm run build:renderer first');
    return;
  }
  const files = fs
    .readdirSync(built, { recursive: true, withFileTypes: true })
    .filter((file) => file.isFile())
    .map((file) => path.relative(built, path.join(file.parentPath, file.name)));
  const served = new Set([...(await rendererAssets(built)).keys()].map((address) => address.slice(origin.length + 1)));
  assert.deepEqual(files.filter((file) => !served.has(file)), [], 'everything packaged is reachable, and is a page, a script or a style sheet');
  assert.ok(served.has('index.html'));
  for (const file of files) {
    const text = fs.readFileSync(path.join(built, file), 'utf8');
    assert.doesNotMatch(text, /sourceMappingURL/, file + ' points at a source map');
    if (file.endsWith('.css')) assert.doesNotMatch(text, /@import|@font-face|url\(\s*["']?(?:https?:)?\/\//, file);
    if (!file.endsWith('.html')) continue;
    assert.doesNotMatch(text, /<style|\sstyle=|\son[a-z]+=|<iframe|<object|<embed|<base/i, file + ' has something inline');
    assert.doesNotMatch(text, /(?:src|href)="(?:[a-z]+:)?\/\//i, file + ' names an absolute address');
    for (const [tag] of text.matchAll(/<script\b[^>]*>[^<]*/g))
      assert.match(tag, /^<script type="module" crossorigin src="\.\/assets\/[\w.-]+\.js" nonce="[^"]+">$/, file);
    const policy = /<meta http-equiv="Content-Security-Policy" content="([^"]+)">/
      .exec(text)?.[1]
      .replaceAll('&#39;', "'");
    assert.equal(policy, contentSecurityPolicy(noncePlaceholder).replace("; frame-ancestors 'none'", ''), file);
    assert.match(text, new RegExp('<meta property="csp-nonce" nonce="' + noncePlaceholder + '"'), file);
  }
});
