'use strict';

// The Settings window the renderer draws, driven as a person drives it: by the controls
// on its page, in the packaged app, against the real bridge. What a control did is read
// back from the page after the app said it changed, and checked against the app's own
// state and the files it keeps.
const { BrowserWindow, Menu } = require('electron');
const assert = require('node:assert/strict');
const { once } = require('node:events');
const fs = require('node:fs');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const { surfaces } = require('../production.asar/main/policy.cjs');
const { windowReady, focusWindow } = require('./desktop.cjs');
const { at, one, has, click, setText, pressEscape } = require('./page.cjs');

async function until(read, description, timeout = 12000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const value = await read();
    if (value) return value;
    await delay(35);
  }
  throw new Error('Timed out waiting for ' + description);
}

const rejects = (promise) =>
  promise.then(
    () => false,
    () => true
  );

// A section of the navigation is chosen on mouse-down, as a tab is.
const press = (selector) =>
  one(selector) + ".dispatchEvent(new MouseEvent('mousedown', { bubbles: true, button: 0 }))";
const key = (selector, name) =>
  one(selector) + '.dispatchEvent(new KeyboardEvent("keydown", { key: ' + JSON.stringify(name) + ', bubbles: true }))';
const text = (selector) => one(selector) + '?.textContent';
const checked = (selector) => one(selector) + '?.getAttribute("aria-checked")';
const count = (selector) => 'document.querySelectorAll(' + JSON.stringify(selector) + ').length';
const within = (...selectors) => selectors.join(' ');
const request = (command, args = {}) =>
  'window.localAgent.request(' + JSON.stringify(command) + ', ' + JSON.stringify(args) + ')';
const refused = (command, args) => request(command, args) + '.then(() => false, () => true)';
// A line of a list opens in place, at its name.
const toggle = (line) => within(line, at('fold-toggle'));
const isOpen = (line) => one(toggle(line)) + '?.getAttribute("aria-expanded") === "true"';

const settingsWindows = () =>
  BrowserWindow.getAllWindows().filter(
    (window) => !window.isDestroyed() && window.webContents.getURL() === surfaces.get('settings').entry
  );

/** One Settings window: its page, and what the tests ask of every tab. */
function page(window) {
  const dom = (code) => window.webContents.executeJavaScript(code);
  const tab = (id) => at('settings-tab', '[data-id="' + id + '"]');
  const shows = (id) =>
    until(
      () =>
        dom(
          one(tab(id)) + '?.dataset.state === "active" && ' + has(at('settings-pane', '[data-id="' + id + '"]'))
        ),
      'the ' + id + ' tab'
    );
  return {
    dom,
    shows,
    async choose(id) {
      await dom(press(tab(id)));
      await shows(id);
    },
    async ready() {
      await until(() => dom(has(at('settings'))), 'the Settings page');
      // Counted in the page as well as in the console: nothing in it may be refused.
      // So is anything the page throws: an error while drawing leaves the window empty.
      await dom(`window.policyEvents = 0; window.pageErrors = 0;
        window.addEventListener('error', () => { window.pageErrors += 1; });
        document.addEventListener('securitypolicyviolation', () => { window.policyEvents += 1; }); undefined`);
    },
    /** Opens a line of a list, when it is not open already. */
    async unfold(line) {
      await until(() => dom(has(toggle(line))), 'the line ' + line);
      if (!(await dom(isOpen(line)))) await dom(click(toggle(line)));
      await until(() => dom(isOpen(line)), 'the line to open');
    },
    /** Picks an option of a select: its button, then the option in the list it opens. */
    async pick(trigger, option) {
      await dom(click(trigger));
      await until(() => dom(has(option)), 'the options of ' + trigger);
      await dom(click(option));
    },
  };
}

async function verifySettingsWindow({ win, rpc, openSurface, emit, root, dataDir, violations }) {
  const modelRun = process.env.LOCALAGENT_MODEL_TESTS === '1' || process.env.LOCALAGENT_ELECTRON_AGENT_MODEL;
  const bridge = (name, args = {}) => rpc(name, args, null);
  const snapshot = () => bridge('settings.snapshot');
  const chat = (code) => win.webContents.executeJavaScript(code);
  const violationsBefore = violations();
  const config = path.join(dataDir, 'mcp.json');
  const fixture = path.join(root, 'fixture-server.sh');
  const serverName = 'Window test server';
  const skillName = 'window-skill';
  const skillFile = path.join(dataDir, 'skills', skillName, 'SKILL.md');
  const skillText = ['---', 'name: ' + skillName, 'description: Checks the settings window.', '---', '', '# Steps', '', 'Do **it**.', ''].join('\n');
  const prompt = 'Answer in one sentence.';

  assert.deepEqual(settingsWindows(), []);
  assert.ok(await rejects(snapshot()), 'with no window there is no Settings surface');
  assert.ok(!fs.existsSync(config));

  // Settings… in the app menu, with ⌘, as its key.
  const item = Menu.getApplicationMenu().items[0].submenu.items.find((entry) => entry.label === 'Settings…');
  assert.equal(item.accelerator, 'Command+,');
  item.click();
  let settings = await until(() => settingsWindows()[0], 'the Settings window');
  let { dom, shows, choose, ready, pick, unfold } = page(settings);
  await ready();
  await until(() => windowReady(settings), 'the Settings window to be ready');
  assert.equal(settings.getTitle(), 'Settings');
  assert.notEqual(settings.id, win.id);
  await shows('general');
  const state = await snapshot();
  const hasSkills = Boolean(state.skills);
  assert.equal(await dom(count(at('settings-tab'))), state.tabs.length);
  assert.equal(await dom(text(at('settings-version'))), 'v' + state.version);
  assert.equal(await dom('typeof require'), 'undefined');
  assert.equal(await dom('typeof process'), 'undefined');

  // A chat asks for a tab: the one window comes forward on it. So does the menu-bar
  // icon's item, which reaches the main process as an event from the app.
  assert.equal(await chat(request('aux.settings', { tab: 'agent' })), 'agent');
  await shows('agent');
  await chat(request('serverSettings'));
  assert.equal(await chat(request('aux.settings', { tab: 'servers' })), 'servers');
  await shows('servers');
  emit('openSurface', { surface: 'settings', tab: 'privacy' });
  await shows('privacy');
  assert.equal(await openSurface('settings'), settings);
  assert.equal(settingsWindows().length, 1, 'there is one Settings window');
  assert.ok(await chat(refused('aux.settings', { tab: 'nowhere' })), 'a tab that does not exist is refused');
  assert.equal(settingsWindows().length, 1);
  await shows('privacy');

  // General
  await choose('general');
  const stats = at('general-stats-line');
  assert.equal(await dom(checked(stats)), 'true');
  await dom(click(stats));
  await until(async () => (await dom(checked(stats))) === 'false', 'the switch to follow the app');
  assert.equal((await snapshot()).general.showStatsLine, false);
  // The appearance is the whole app's, and this window wears it at once.
  const appearance = (id) => within(at('general-appearance'), '[data-id="' + id + '"]');
  const dark = 'document.documentElement.classList.contains("dark")';
  const chosen = (id) => dom(one(appearance(id)) + '.dataset.state === "on"');
  await dom(click(appearance('dark')));
  await until(() => chosen('dark'), 'Dark to be the appearance');
  assert.equal(await dom(dark), true);
  await dom(click(appearance('light')));
  await until(() => chosen('light'), 'Light to be the appearance');
  assert.equal(await dom(dark), false);
  assert.equal((await snapshot()).appearance, 'light');

  const mode = (id) => within(at('general-default-mode'), '[data-id="' + id + '"]');
  await dom(click(mode('chat')));
  await until(() => dom(checked(mode('chat')) + ' === "true"'), 'Chat to be the default');
  await dom(click(mode('agent')));
  await until(() => dom(checked(mode('agent')) + ' === "true"'), 'Agent to be the default');
  assert.ok(await dom(refused('settings.general.setDefaultSessionType', { value: 'unknown' })));
  const previousChatID = (await rpc('snapshot')).chatID;
  await chat(click(at('sidebar-new-chat')));
  await until(async () => {
    const state = await rpc('snapshot');
    return state.chatID !== previousChatID && state.loaded;
  }, 'the next chat to load');
  await until(() => chat(checked(at('empty-session-agent')) + ' === "true"'), 'a new chat to start in Agent mode');
  await chat(click(at('empty-session-chat')));
  await until(() => dom(checked(mode('chat')) + ' === "true"'), 'Settings to follow the mode chosen in the chat');

  // Models
  await choose('models');
  await until(() => dom(has(at('models-folder'))), 'the model folders');
  assert.equal(await dom(has(at('models-reset-folders'))), false, 'the default folders have nothing to go back to');
  if (!modelRun) {
    await until(() => dom(has(at('models-row'))), 'a discovered chat model');
    const key = await dom(one(at('models-row')) + '.dataset.id');
    const line = at('models-row', '[data-id=' + JSON.stringify(key) + ']');
    const alias = within(line, at('models-alias'));
    const enabled = within(line, at('models-enabled'));
    assert.equal(await dom(has(alias)), false, 'a model’s alias is inside its line');
    await unfold(line);
    const row = async () => (await snapshot()).models.chatModels.find((model) => model.key === key);
    const original = await row();
    await dom(setText(alias, 'Desk model'));
    await until(async () => (await row()).alias === 'Desk model', 'the alias in Settings');
    const chatModels = async () => (await rpc('snapshot', {}, win)).models;
    await until(async () => (await chatModels()).some((model) => model.name === 'Desk model' && model.repoID === original.name),
      'the alias in the open chat');
    await dom(click(enabled));
    await until(async () => !(await row()).enabled && !(await chatModels()).some((model) => model.repoID === original.name),
      'the unchecked model to leave the picker');
    await dom(click(enabled));
    await dom(setText(alias, original.alias));
    await until(async () => (await row()).enabled && (await chatModels()).some((model) => model.name === original.name),
      'the re-enabled model with its original name');
  }
  const idleBefore = (await snapshot()).models.idleUnload;
  const idle = idleBefore === 0 ? 30 : 0;
  await pick(at('models-idle-unload'), at('models-idle-unload-option', '[data-id="' + idle + '"]'));
  const idleLabel = idle === 0 ? 'Never' : '30 minutes';
  await until(async () => (await dom(text(at('models-idle-unload')))) === idleLabel, 'the chosen idle time');
  assert.equal((await snapshot()).models.idleUnload, idle);
  const atOnceBefore = (await snapshot()).models.responsesAtOnce;
  const atOnce = atOnceBefore === 1 ? 2 : 1;
  await pick(at('models-responses-at-once'), at('models-responses-at-once-option', '[data-id="' + atOnce + '"]'));
  await until(async () => (await dom(text(at('models-responses-at-once')))) === String(atOnce), 'the chosen number');
  assert.equal((await snapshot()).models.responsesAtOnce, atOnce);

  // What every model starts from, in the line above them: a text field is sent as it is
  // typed, a number when it is committed, and a slider as it moves.
  await unfold(at('models-defaults'));
  const setting = (id) => at('generation-setting', '[data-id="' + id + '"]');
  await until(() => dom(has(setting('seed'))), 'the generation settings');
  await dom(setText(at('generation-prompt-text'), prompt));
  await until(async () => (await snapshot()).generation.systemPrompt.text === prompt, 'the prompt to reach the app');
  await until(() => dom(has(at('generation-prompt-reset'))), 'the prompt to be marked as set here');
  assert.equal(await dom(one(at('generation-prompt-text')) + '.value'), prompt);
  const limit = within(setting('maxTokens'), at('generation-number'));
  await dom(setText(limit, '99'));
  await delay(150);
  assert.notEqual(
    (await snapshot()).generation.settings.find((row) => row.id === 'maxTokens').value,
    99,
    'a number is not sent while it is being typed'
  );
  await dom(key(limit, 'Enter'));
  await until(
    async () => (await snapshot()).generation.settings.find((row) => row.id === 'maxTokens').value === 99,
    'the committed limit'
  );
  assert.equal(await dom(one(limit) + '.value'), '99');
  const topP = () => snapshot().then((s) => s.generation.settings.find((row) => row.id === 'topP'));
  const topPBefore = (await topP()).value;
  await dom(key(within(setting('topP'), '[role="slider"]'), topPBefore >= 1 ? 'ArrowLeft' : 'ArrowRight'));
  const moved = await until(async () => {
    const row = await topP();
    return row.value !== topPBefore && row;
  }, 'the slider to move the setting');
  assert.equal(moved.overridden, true);
  await until(
    async () => (await dom(text(within(setting('topP'), at('generation-value'))))) === moved.valueLabel,
    'the value beside the slider'
  );
  assert.equal(await dom(text(within(setting('topP'), at('generation-source')))), moved.sourceLabel);
  assert.equal(await dom(has(at('generation-reset-all'))), true);

  // Agent: a switch is saved as it is made.
  await choose('agent');
  const toolSwitch = (id) => within(at('agent-tool', '[data-id="' + id + '"]'), at('agent-tool-on'));
  await until(() => dom(has(toolSwitch('search'))), 'the tools');
  const searchBefore = await dom(checked(toolSwitch('search')));
  const searchAfter = searchBefore === 'true' ? 'false' : 'true';
  await dom(click(toolSwitch('search')));
  await until(async () => (await dom(checked(toolSwitch('search')))) === searchAfter, 'the switch');
  await until(
    async () => String((await snapshot()).agent.tools.find((tool) => tool.id === 'search').on) === searchAfter,
    'the switch to be saved'
  );
  // generate_video has its row right after generate_image's.
  const { videoTool, imageTool } = (await snapshot()).agent;
  const videoSwitch = within(at('agent-video-tool'), at('agent-tool-on'));
  let videoBefore;
  if (videoTool) {
    assert.equal(
      await dom(one(at('agent-video-tool')) + '.previousElementSibling?.dataset.testid'),
      imageTool ? 'agent-image-tool' : 'agent-tool'
    );
    assert.equal(
      await dom(text(at('agent-video-tool'))),
      videoTool.summary + videoTool.id + (videoTool.needsModel ? videoTool.note : '')
    );
    videoBefore = await dom(checked(videoSwitch));
    await dom(click(videoSwitch));
    await until(
      async () => (await snapshot()).agent.videoTool.on === (videoBefore !== 'true'),
      'the video tool’s switch to be saved'
    );
    await until(
      async () => (await dom(checked(videoSwitch))) === (videoBefore === 'true' ? 'false' : 'true'),
      'the video tool’s switch'
    );
  } else {
    assert.equal(await dom(has(at('agent-video-tool'))), false, 'a copy that makes no videos has no row for the tool');
  }
  const stepsBefore = (await snapshot()).agent.stepLimit;
  const stepField = at('agent-steps');
  const readSteps = () => dom(one(stepField) + '.value');
  assert.equal(await readSteps(), String(stepsBefore.value));
  // One above the highest is taken as the highest.
  await dom(setText(stepField, String(stepsBefore.max + 1)));
  await dom(key(stepField, 'Enter'));
  await until(async () => (await snapshot()).agent.stepLimit.value === stepsBefore.max, 'the highest step limit');
  await until(async () => (await readSteps()) === String(stepsBefore.max), 'the highest limit in the field');
  await dom(setText(stepField, '2500'));
  await dom(key(stepField, 'Enter'));
  await until(async () => (await snapshot()).agent.stepLimit.value === 2500, 'the typed step limit');

  // MCP Servers: one added by the form, as a whole command line. The shared fixture speaks
  // MCP over stdio and declares two tools.
  await choose('servers');
  await until(async () => (await dom(text(at('servers-setup'))))?.includes('No servers yet.'), 'the empty list');
  await dom(click(at('servers-add')));
  await until(() => dom(has(at('server-editor-name'))), 'the server form');
  await dom(click(at('server-editor-save')));
  await until(
    async () => (await dom(text(at('server-editor-message')))) === 'Give the server a name.',
    'what is wrong with an empty form'
  );
  await dom(setText(at('server-editor-name'), serverName));
  await dom(setText(at('server-editor-command'), "/bin/sh '" + fixture + "' modern"));
  await dom(click(at('server-editor-add-variable')));
  await until(() => dom(has(at('server-editor-variable-name'))), 'a variable row');
  await dom(setText(at('server-editor-variable-name'), 'WINDOW_CHECK'));
  await dom(setText(at('server-editor-variable-value'), 'yes'));
  await dom(click(at('server-editor-save')));
  await until(async () => !(await dom(has(at('server-editor')))), 'the form to close');
  const serverRow = at('server-row');
  await until(async () => (await dom(one(serverRow) + '?.dataset.status')) === 'running', 'the server to run', 30000);
  await until(
    async () => (await dom(text(within(serverRow, at('server-status'))))) === 'Running · 2 tools',
    'the running server and its tools'
  );
  assert.equal(await dom(text(within(serverRow, at('fold-name')))), serverName);
  assert.equal(await dom(isOpen(serverRow)), true, 'a server that was just added is open');
  const savedServer = () => JSON.parse(fs.readFileSync(config, 'utf8')).mcpServers[serverName];
  assert.deepEqual(savedServer(), { command: '/bin/sh', args: [fixture, 'modern'], env: { WINDOW_CHECK: 'yes' } });
  await until(async () => (await dom(count(at('server-tool')))) === 2, 'the two tools');
  assert.equal(await dom(count(at('server-argument'))), 2);
  assert.equal(await dom(text(at('server-test'))), 'Restart');
  const offered = at('server-tool-offered');
  await dom(click(offered));
  await until(async () => (await dom(checked(offered))) === 'false', 'the tool switched off');
  assert.equal(savedServer().disabledTools.length, 1);
  assert.equal(await dom(one(at('server-tool-permission')) + '.disabled'), true);

  // Skills: one written here, switched off, and seen as Markdown.
  if (hasSkills) {
    await choose('skills');
    await until(async () => (await dom(text(at('skills-setup'))))?.includes('No skills yet.'), 'the empty list');
    await dom(click(at('skills-new')));
    await until(() => dom(has(at('skill-editor-text'))), 'the skill editor');
    assert.ok((await dom(one(at('skill-editor-text')) + '.value')).startsWith('---'));
    await dom(setText(at('skill-editor-text'), 'not a skill'));
    await dom(click(at('skill-editor-save')));
    await until(() => dom(has(at('skill-editor-error'))), 'why it cannot be saved');
    await dom(setText(at('skill-editor-text'), skillText));
    await dom(click(at('skill-editor-save')));
    const skillRow = at('skill-row', '[data-id="' + skillName + '"]');
    await until(async () => !(await dom(has(at('skill-editor')))) && dom(has(skillRow)), 'the saved skill');
    assert.equal(fs.readFileSync(skillFile, 'utf8'), skillText);
    assert.equal(await dom(text(at('skills-status'))), 'Added the skill "' + skillName + '".');
    await until(async () => (await dom(text(within(at('skill-markdown'), 'h1')))) === 'Steps', 'its instructions');
    assert.equal(await dom(text(within(at('skill-markdown'), 'strong'))), 'it');
    const on = within(skillRow, at('skill-on'));
    assert.equal(await dom(checked(on)), 'true');
    await dom(click(on));
    await until(async () => (await dom(checked(on))) === 'false', 'the skill switched off');
    assert.equal((await snapshot()).skills.rows.find((row) => row.name === skillName).on, false);
  }

  await choose('general');
  const menuBar = at('general-menu-bar');
  assert.equal(await dom(checked(menuBar)), 'true');
  await dom(click(menuBar));
  await until(async () => (await dom(checked(menuBar))) === 'false', 'the menu-bar switch');

  // Privacy: every deletion is asked about first, and Escape answers Cancel.
  await choose('privacy');
  const deletion = (id) => within(at('privacy-action', '[data-id="' + id + '"]'), at('privacy-delete'));
  await dom(click(deletion('deleteEverything')));
  await until(
    async () => (await dom(text(at('privacy-confirmation'))))?.includes('Delete everything?'),
    'the question'
  );
  assert.equal(await dom(text(at('privacy-confirmation-confirm'))), 'Delete Everything');
  assert.equal((await snapshot()).privacy.confirmation.action, 'deleteEverything');
  await dom(pressEscape);
  await until(async () => (await snapshot()).privacy.confirmation === undefined, 'Escape to cancel the deletion');
  await until(async () => !(await dom(has(at('privacy-confirmation')))), 'the question to close');
  assert.ok(fs.existsSync(config), 'nothing was deleted');
  await dom(click(deletion('deleteAllAnalytics')));
  await until(() => dom(has(at('privacy-confirmation-confirm'))), 'the second question');
  assert.equal(await dom(text(at('privacy-confirmation-confirm'))), 'Delete All Analytics');
  await dom(click(at('privacy-confirmation-confirm')));
  await until(
    async () => (await dom(text(at('privacy-status')))) === 'All analytics were deleted.',
    'the analytics to be deleted'
  );
  assert.equal(await dom('window.policyEvents'), 0, 'the Settings page raised a securitypolicyviolation');
  assert.equal(await dom('window.pageErrors'), 0, 'the Settings page threw');

  // Closing the window lets the surface go; the app refuses its commands afterwards.
  let closed = once(settings, 'closed');
  settings.close();
  await closed;
  await until(() => rejects(snapshot()), 'the surface to close with its window');
  assert.deepEqual(settingsWindows(), []);

  // Opened again, by a chat, it shows what was set: nothing was only on the page.
  assert.equal(await chat(request('aux.settings', { tab: 'general' })), 'general');
  settings = await until(() => settingsWindows()[0], 'the Settings window again');
  ({ dom, shows, choose, ready, pick, unfold } = page(settings));
  await ready();
  await shows('general');
  assert.equal(await dom(checked(stats)), 'false');
  assert.equal(await dom(one(appearance('light')) + '.dataset.state'), 'on');
  assert.equal(await dom(dark), false);
  await choose('models');
  await until(async () => (await dom(text(at('models-idle-unload')))) === idleLabel, 'the idle time');
  if (!modelRun) {
    // A run with a model pins its own generation defaults and tools, which are not these.
    await unfold(at('models-defaults'));
    await until(async () => (await dom(one(at('generation-prompt-text')) + '?.value')) === prompt, 'the prompt');
    await until(async () => (await dom(one(limit) + '?.value')) === '99', 'the limit');
    assert.equal(await dom(text(within(setting('topP'), at('generation-value')))), moved.valueLabel);
    await choose('agent');
    await until(async () => (await dom(checked(toolSwitch('search')))) === searchAfter, 'the saved switch');
    assert.equal(await readSteps(), '2500');
  }
  await choose('servers');
  await until(async () => (await dom(one(serverRow) + '?.dataset.status')) === 'running', 'the server', 30000);
  await unfold(serverRow);
  await until(async () => (await dom(count(at('server-tool')))) === 2, 'its tools');
  assert.equal(await dom(checked(offered)), 'false');
  if (hasSkills) {
    await choose('skills');
    const skillRow = at('skill-row', '[data-id="' + skillName + '"]');
    await until(() => dom(has(skillRow)), 'the skill');
    assert.equal(await dom(checked(within(skillRow, at('skill-on')))), 'false');
    // Removed from its line's menu, after the question. The line itself has the button too.
    await dom(one(skillRow) + `.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true }))`);
    await until(() => dom(has(at('skill-menu-remove'))), "the skill's menu");
    await dom(click(at('skill-menu-remove')));
    await until(
      async () => (await dom(text(at('skill-removal'))))?.includes('The folder of "' + skillName + '"'),
      'the question about the skill'
    );
    await dom(click(at('skill-removal-confirm')));
    await until(async () => !(await dom(has(skillRow))), 'the skill to go');
    assert.ok(!fs.existsSync(skillFile));
    await until(async () => (await dom(text(at('skills-setup'))))?.includes('No skills yet.'), 'the empty list again');
  }
  await choose('general');
  assert.equal(await dom(checked(menuBar)), 'false');

  // The server is removed as it was added: here, after the question.
  await choose('servers');
  await until(() => dom(has(at('server-remove'))), 'the selected server');
  await dom(click(at('server-remove')));
  await until(
    async () => (await dom(text(at('server-removal'))))?.includes('Remove "' + serverName + '"?'),
    'the question about the server'
  );
  await dom(click(at('server-removal-cancel')));
  await until(async () => (await snapshot()).servers.removal === undefined, 'Cancel to keep the server');
  assert.ok(savedServer());
  await until(async () => !(await dom(has(at('server-removal')))), 'the question to close');
  await dom(click(at('server-remove')));
  await until(() => dom(has(at('server-removal-confirm'))), 'the question again');
  assert.equal(await dom(text(at('server-removal-confirm'))), 'Remove Server');
  await dom(click(at('server-removal-confirm')));
  await until(async () => !(await dom(has(serverRow))), 'the server to go');
  assert.deepEqual(JSON.parse(fs.readFileSync(config, 'utf8')).mcpServers, {});

  // A Settings window sends Settings' controls. Not a chat's commands, not the main
  // process's, and nothing that carries a path.
  for (const [command, args] of [
    ['snapshot'],
    ['send', { text: 'hello' }],
    ['draft', { text: 'hello' }],
    ['copyText', { text: 'hello' }],
    ['changelog'],
    ['aux.settings'],
    ['aux.quickAsk'],
    ['settings.open'],
    ['settings.close'],
    ['settings.models.addFolderPath', { path: root }],
    ['settings.skills.addFolderPath', { path: root }],
    ['settings.servers.import.begin', { text: 'npx' }],
    ['analytics.snapshot'],
    ['boot'],
    ['quit'],
  ])
    assert.equal(await dom(refused(command, args)), true, 'a Settings window must not send ' + command);
  assert.equal(await dom('window.localAgent.attachFiles([]).then(() => false, () => true)'), true);
  assert.equal((await dom(request('settings.snapshot'))).surface, 'settings');
  assert.equal((await snapshot()).servers.import, undefined);

  // Everything back as it was found, for the checks that follow.
  await bridge('settings.general.setShowStatsLine', { on: true });
  await bridge('settings.general.setAppearance', { value: 'system' });
  await bridge('settings.models.setIdleUnload', { minutes: idleBefore });
  await bridge('settings.models.setResponsesAtOnce', { count: atOnceBefore });
  await bridge('settings.generation.resetSystemPrompt');
  await bridge('settings.generation.resetAll');
  await bridge('settings.agent.setTool', { tool: 'search', on: searchBefore === 'true' });
  if (videoBefore !== undefined) await bridge('settings.agent.setVideoTool', { on: videoBefore === 'true' });
  await bridge('settings.agent.setStepLimit', { value: stepsBefore.value });
  if (!modelRun) await bridge('settings.agent.resetStepLimit');
  await bridge('settings.general.setShowMenuBarIcon', { on: true });
  await choose('general');
  await until(async () => (await dom(checked(stats))) === 'true', 'the window to follow the bridge');
  fs.rmSync(config, { force: true });
  await until(async () => {
    const servers = (await snapshot()).servers;
    return servers.isEmpty && !servers.fileProblem;
  }, 'the servers file gone');

  assert.equal(await dom('window.policyEvents'), 0, 'the Settings page raised a securitypolicyviolation');
  assert.equal(await dom('window.pageErrors'), 0, 'the Settings page threw');
  assert.equal(violations(), violationsBefore, 'the Settings window broke its content security policy');
  closed = once(settings, 'closed');
  settings.close();
  await closed;
  await until(() => rejects(snapshot()), 'the surface to close with its window');
  focusWindow(win);
  process.stdout.write('The Settings window passed: every tab, its sheets and questions, and its limits.\n');
}

module.exports = { verifySettingsWindow, settingsWindows };
