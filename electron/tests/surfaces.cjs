'use strict';

const { BrowserWindow, systemPreferences } = require('electron');
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const openPanelKind = require('./open-panel.node');
const { headful } = require('./desktop.cjs');
const { writeImageModel } = require('./parity.cjs');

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

// The Settings and Analytics windows as a renderer would drive them: every step is a
// bridge command, and every expectation is read from the next snapshot.
function surface(rpc, onEvent, name) {
  const snapshot = () => rpc(name + '.snapshot');
  // The bridge says once that a snapshot is out of date, after one was read.
  async function changes(action, description) {
    await snapshot();
    let seen = false;
    const off = onEvent((event, payload) => {
      if (event === 'surfaceChanged' && payload.surface === name) seen = true;
    });
    try {
      await action();
      await until(() => seen, 'surfaceChanged for ' + description);
    } finally {
      off();
    }
    return snapshot();
  }
  const when = (test, description, timeout) =>
    until(
      async () => {
        const state = await snapshot();
        return test(state) && state;
      },
      description,
      timeout
    );
  return { snapshot, changes, when };
}

async function verifySettings({ rpc, chat, onEvent, root, dataDir }) {
  const { snapshot, changes, when } = surface(rpc, onEvent, 'settings');
  const preference = (key, type) => systemPreferences.getUserDefault(key, type);
  const modelRun = process.env.LOCALAGENT_MODEL_TESTS === '1' || process.env.LOCALAGENT_ELECTRON_AGENT_MODEL;

  assert.ok(await rejects(snapshot()), 'a closed surface has no snapshot');
  assert.ok(await rejects(rpc('settings.open', { tab: 'nowhere' })));
  assert.equal(await rpc('settings.open', { tab: 'models' }), 'models');
  let state = await snapshot();
  assert.equal(state.surface, 'settings');
  assert.equal(state.selectedTab, 'models');
  const tabs = state.tabs.map((tab) => tab.id);
  assert.deepEqual(
    tabs.filter((id) => id !== 'skills'),
    ['general', 'models', 'agent', 'servers', 'privacy']
  );
  assert.equal(tabs.includes('skills'), Boolean(state.skills));
  assert.equal(state.tabs[0].title, 'General');
  assert.ok(await rejects(rpc('settings.nothing')));
  assert.ok(await rejects(rpc('settings.selectTab', { tab: 'quickAsk' })));
  assert.ok(await rejects(rpc('settings.hotKey.record')));

  // General
  state = await changes(() => rpc('settings.selectTab', { tab: 'general' }), 'a tab');
  assert.equal(state.selectedTab, 'general');
  assert.deepEqual(
    state.general.appearanceOptions.map((option) => option.label),
    ['System', 'Light', 'Dark']
  );
  state = await changes(() => rpc('settings.general.setAppearance', { value: 'dark' }), 'appearance');
  assert.equal(state.appearance, 'dark');
  assert.equal(state.general.appearance, 'dark');
  assert.equal(preference('appearance', 'string'), 'dark');
  await rpc('settings.general.setAppearance', { value: 'system' });
  assert.ok(await rejects(rpc('settings.general.setAppearance', { value: 'sepia' })));
  for (const [command, key] of [
    ['settings.general.setShowMenuBarIcon', 'showMenuBarIcon'],
    ['settings.general.setShowStatsLine', 'showStatsLine'],
    ['settings.general.setDisplayThinking', 'displayThinking'],
    ['settings.general.setRenderHTML', 'renderHTML'],
  ]) {
    assert.equal(state.general[key], true);
    state = await changes(() => rpc(command, { on: false }), key);
    assert.equal(state.general[key], false);
    assert.equal(preference(key, 'boolean'), false);
    await rpc(command, { on: true });
  }

  // Models
  await rpc('settings.selectTab', { tab: 'models' });
  state = await when((s) => s.models.loaded, 'the model folders');
  assert.equal(state.models.usesDefaultFolders, true);
  assert.ok(state.models.folders.length >= 1);
  assert.deepEqual(
    state.models.idleUnloadOptions.map((option) => option.label),
    ['5 minutes', '15 minutes', '30 minutes', '1 hour', 'Never']
  );
  state = await when((s) => s.models.catalogLoaded, 'the installed models');
  for (const [command, args] of [
    ['settings.models.setImageModel', { key: 'missing' }],
    ['settings.models.setEnabled', { key: 'missing', on: false }],
    ['settings.models.setAlias', { key: 'missing', text: 'Alias' }],
  ]) assert.ok(await rejects(rpc(command, args)));
  const idle = state.models.idleUnload;
  state = await changes(() => rpc('settings.models.setIdleUnload', { minutes: 0 }), 'idle unload');
  assert.equal(state.models.idleUnload, 0);
  assert.equal(preference('idleUnloadMinutes', 'integer'), 0);
  await rpc('settings.models.setIdleUnload', { minutes: idle });
  assert.ok(await rejects(rpc('settings.models.setIdleUnload', { minutes: 7 })));
  // How many chats answer at once: saved, and only one of the choices.
  assert.deepEqual(state.models.responsesAtOnceOptions.map((option) => option.label), ['1', '2', '3', '4']);
  const atOnce = state.models.responsesAtOnce;
  state = await changes(() => rpc('settings.models.setResponsesAtOnce', { count: 1 }), 'responses at once');
  assert.equal(state.models.responsesAtOnce, 1);
  assert.equal(preference('responsesAtOnce', 'integer'), 1);
  await rpc('settings.models.setResponsesAtOnce', { count: atOnce });
  assert.ok(await rejects(rpc('settings.models.setResponsesAtOnce', { count: 9 })));
  const folder = fs.mkdtempSync(path.join(root, 'model-folder-'));
  if (!modelRun) {
    writeImageModel(path.join(folder, 'Studio-A'));
    writeImageModel(path.join(folder, 'Studio-B'));
  }
  state = await changes(() => rpc('settings.models.addFolderPath', { path: folder }), 'a model folder');
  assert.equal(state.models.usesDefaultFolders, false);
  const added = state.models.folders.at(-1);
  assert.equal(fs.realpathSync(added.path), fs.realpathSync(folder));
  assert.ok(preference('modelFolders', 'array').includes(added.path));
  if (!modelRun) {
    state = await when((s) => s.models.imageModels?.length === 2, 'both image models in the added folder');
    const [first, second] = state.models.imageModels;
    assert.equal(state.models.defaultImageKey, first.key);
    await rpc('settings.models.setAlias', { key: second.key, text: 'Studio' });
    await rpc('settings.models.setImageModel', { key: second.key });
    state = await snapshot();
    assert.equal(state.models.defaultImageKey, second.key);
    assert.equal(state.models.imageOptions[1].label, 'Studio');
    await rpc('settings.models.setEnabled', { key: second.key, on: false });
    assert.equal((await snapshot()).models.defaultImageKey, first.key);
    assert.ok(await rejects(rpc('settings.models.setImageModel', { key: second.key })));
    await rpc('settings.models.setEnabled', { key: second.key, on: true });
    assert.equal((await snapshot()).models.defaultImageKey, second.key);
  }
  await rpc('settings.models.removeFolder', { path: added.path });
  state = await snapshot();
  assert.equal(state.models.usesDefaultFolders, true);
  assert.deepEqual(preference('modelFolders', 'array'), []);
  await rpc('settings.models.addFolderPath', { path: folder });
  assert.equal((await snapshot()).models.usesDefaultFolders, false);
  await rpc('settings.models.resetFolders');
  assert.equal((await snapshot()).models.usesDefaultFolders, true);
  // The system's folder chooser, shown from Swift. Closing Settings takes it down.
  if (headful) {
    state = await changes(() => rpc('settings.models.addFolder'), 'the folder chooser');
    assert.equal(state.choosing, 'modelFolder');
    await until(() => openPanelKind() === 'folder', 'the native model-folder chooser');
  }
  await rpc('settings.close');
  await until(() => openPanelKind() === null, 'the chooser to close with Settings');
  assert.ok(await rejects(rpc('settings.selectTab', { tab: 'general' })));

  // Generation settings: the defaults, and each model's own, on the Models tab.
  assert.ok(await rejects(rpc('settings.open', { tab: 'generation' })), 'it has no tab of its own');
  assert.equal(await rpc('settings.open', { tab: 'models' }), 'models');
  state = await snapshot();
  assert.equal(state.choosing, undefined);
  assert.equal(state.generation.model, undefined);
  assert.deepEqual(
    state.generation.settings.map((row) => row.id),
    ['maxTokens', 'temperature', 'topP', 'repetitionPenalty', 'contextWindow', 'seed']
  );
  const setting = (s, id) => s.generation.settings.find((row) => row.id === id);
  assert.equal(setting(state, 'topP').control, 'slider');
  assert.equal(setting(state, 'topP').title, 'Top-p');
  if (!modelRun) {
    // A model run pins its own defaults, which this must leave alone.
    assert.equal(setting(state, 'topP').overridden, false);
    assert.equal(setting(state, 'topP').sourceLabel, 'App default');
  }
  state = await changes(
    () => rpc('settings.generation.setValue', { setting: 'topP', value: 0.9 }),
    'a generation setting'
  );
  assert.equal(setting(state, 'topP').value, 0.9);
  assert.equal(setting(state, 'topP').overridden, true);
  assert.equal(setting(state, 'topP').sourceLabel, 'Your default');
  assert.equal(state.generation.canReset, true);
  assert.equal(JSON.parse(preference('defaultGenerationSettings', 'string')).topP, 0.9);
  await rpc('settings.generation.reset', { setting: 'topP' });
  assert.equal(setting(await snapshot(), 'topP').overridden, false);
  await rpc('settings.generation.setEnabled', { setting: 'seed', on: true });
  await rpc('settings.generation.setValue', { setting: 'seed', value: '18446744073709551615' });
  state = await snapshot();
  assert.equal(setting(state, 'seed').on, true);
  assert.equal(setting(state, 'seed').value, '18446744073709551615');
  assert.equal(setting(state, 'seed').valueLabel, '18446744073709551615');
  await rpc('settings.generation.reset', { setting: 'seed' });
  assert.equal(setting(await snapshot(), 'seed').valueLabel, 'Random');
  assert.ok(await rejects(rpc('settings.generation.setValue', { setting: 'topK', value: 4 })));
  const prompt = 'Answer in one sentence.';
  state = await changes(() => rpc('settings.generation.setSystemPrompt', { text: prompt }), 'the prompt');
  assert.equal(state.generation.systemPrompt.text, prompt);
  assert.equal(state.generation.systemPrompt.canTurnOff, false);
  assert.equal(
    state.generation.systemPrompt.status,
    'Used in every chat, unless the model or the chat has its own.'
  );
  assert.equal(preference('defaultSystemPrompt', 'string'), prompt);
  await rpc('settings.generation.resetSystemPrompt');
  state = await snapshot();
  assert.equal(state.generation.systemPrompt.text, '');
  assert.equal(state.generation.systemPrompt.placeholder, 'No system prompt');
  // The defaults cannot say "no system prompt": an empty default already means none.
  await rpc('settings.generation.setSystemPromptOff', { on: true });
  assert.equal((await snapshot()).generation.systemPrompt.off, false);
  assert.ok(await rejects(rpc('settings.generation.setScope', { model: 'no|such/model' })));
  // One model's own settings, when this Mac has a model. Only the catalog is read.
  const choice = state.generation.choices.find((item) => item.onDisk && !item.customized);
  if (choice && !modelRun) {
    state = await changes(() => rpc('settings.generation.setScope', { model: choice.key }), 'a model');
    assert.equal(state.generation.model, choice.key);
    assert.ok(state.generation.explanation.startsWith('Used in every chat with this model'));
    assert.ok(Array.isArray(state.generation.modelDefaults));
    // There is no default prompt, so there is none for a model to do without.
    assert.equal(state.generation.systemPrompt.canTurnOff, false);
    assert.equal(state.generation.systemPrompt.offLabel, undefined);
    await rpc('settings.generation.setScope', {});
    await rpc('settings.generation.setSystemPrompt', { text: prompt });
    await rpc('settings.generation.setScope', { model: choice.key });
    state = await snapshot();
    assert.equal(state.generation.systemPrompt.canTurnOff, true);
    assert.equal(state.generation.systemPrompt.offLabel, 'No system prompt');
    await rpc('settings.generation.setSystemPromptOff', { on: true });
    await rpc('settings.generation.setValue', { setting: 'maxTokens', value: 99 });
    state = await snapshot();
    assert.equal(state.generation.systemPrompt.off, true);
    assert.equal(setting(state, 'maxTokens').on, true);
    assert.equal(setting(state, 'maxTokens').value, 99);
    assert.equal(setting(state, 'maxTokens').sourceLabel, 'Your model setting');
    assert.equal(state.generation.choices.find((item) => item.key === choice.key).customized, true);
    assert.equal(state.generation.canReset, true);
    await rpc('settings.generation.resetAll');
    state = await snapshot();
    assert.equal(state.generation.canReset, false);
    assert.equal(state.generation.choices.find((item) => item.key === choice.key).customized, false);
  }
  await rpc('settings.generation.setScope', {});
  assert.equal((await snapshot()).generation.model, undefined);
  await rpc('settings.generation.resetSystemPrompt');

  // Agent. A switch is saved as it is made.
  await rpc('settings.selectTab', { tab: 'agent' });
  state = await when((s) => s.agent.foldersEmptyMessage || s.agent.folders.length, 'the agent tab');
  assert.deepEqual(
    state.agent.tools.map((tool) => tool.id),
    ['list_files', 'read_file', 'search', 'write_file', 'edit_file', 'run_command']
  );
  assert.deepEqual(
    state.agent.tools.filter((tool) => tool.note === 'Asks unless allowed').map((tool) => tool.id),
    ['write_file', 'edit_file', 'run_command']
  );
  const searches = state.agent.tools.find((tool) => tool.id === 'search').on;
  state = await changes(() => rpc('settings.agent.setTool', { tool: 'search', on: !searches }), 'a tool');
  assert.equal(state.agent.tools.find((tool) => tool.id === 'search').on, !searches);
  if (!modelRun) assert.deepEqual(preference('disabledTools', 'array'), ['search']);
  await rpc('settings.agent.setTool', { tool: 'search', on: searches });
  assert.ok(await rejects(rpc('settings.agent.saveTools')), 'there is nothing left to save');
  // With every tool off, the page says what that makes of an agent chat. Reset turns them on.
  assert.equal(state.agent.toolsNote, undefined);
  for (const tool of state.agent.tools) await rpc('settings.agent.setTool', { tool: tool.id, on: false });
  if (state.agent.imageTool) await rpc('settings.agent.setImageTool', { on: false });
  if (state.agent.videoTool) await rpc('settings.agent.setVideoTool', { on: false });
  state = await snapshot();
  assert.ok(state.agent.tools.every((tool) => !tool.on));
  assert.match(state.agent.toolsNote, /^With every tool off/);
  assert.equal(state.agent.canResetTools, true);
  await rpc('settings.agent.resetTools');
  state = await snapshot();
  assert.ok(state.agent.tools.every((tool) => tool.on));
  assert.equal(state.agent.toolsNote, undefined);
  assert.equal(state.agent.canResetTools, false);
  if (!modelRun) assert.deepEqual(preference('disabledTools', 'array'), []);
  if (state.agent.imageTool) {
    assert.equal(state.agent.imageTool.id, 'generate_image');
    assert.ok(state.agent.imageTool.note.length > 0);
    const { on } = state.agent.imageTool;
    await rpc('settings.agent.setImageTool', { on: !on });
    assert.equal((await snapshot()).agent.imageTool.on, !on);
    await rpc('settings.agent.setImageTool', { on });
  } else {
    assert.ok(await rejects(rpc('settings.agent.setImageTool', { on: false })));
  }
  // The video tool, as the image tool: its own switch, saved with the six tools'.
  if (state.agent.videoTool) {
    assert.equal(state.agent.videoTool.id, 'generate_video');
    assert.ok(state.agent.videoTool.summary.length > 0);
    assert.ok(state.agent.videoTool.note.length > 0);
    const { on } = state.agent.videoTool;
    await rpc('settings.agent.setVideoTool', { on: !on });
    assert.equal((await snapshot()).agent.videoTool.on, !on);
    if (!modelRun) assert.deepEqual(preference('disabledTools', 'array'), on ? ['generate_video'] : []);
    await rpc('settings.agent.setVideoTool', { on });
    assert.equal((await snapshot()).agent.videoTool.on, on);
    assert.ok(await rejects(rpc('settings.agent.setVideoTool', {})), 'a switch needs a choice');
  } else {
    assert.ok(await rejects(rpc('settings.agent.setVideoTool', { on: false })));
  }
  const steps = state.agent.stepLimit.value;
  const other = steps === state.agent.stepLimit.max ? steps - 1 : steps + 1;
  state = await changes(() => rpc('settings.agent.setStepLimit', { value: other }), 'the step limit');
  assert.equal(state.agent.stepLimit.value, other);
  assert.equal(state.agent.stepLimit.max, 10_000);
  assert.ok(state.agent.stepLimit.rangeLabel.length > 0);
  assert.equal(state.agent.stepLimit.canReset, true);
  if (!modelRun) {
    await rpc('settings.agent.resetStepLimit');
    const reset = (await snapshot()).agent.stepLimit;
    assert.equal(reset.value, 10_000);
    assert.equal(reset.canReset, false);
  }
  await rpc('settings.agent.setStepLimit', { value: steps });

  await verifyServers({ rpc, onEvent, root, dataDir });
  if (state.skills) await verifySkills({ rpc, onEvent, root, dataDir });

  // Privacy: every deletion is confirmed first.
  await rpc('settings.selectTab', { tab: 'privacy' });
  state = await snapshot();
  assert.deepEqual(
    state.privacy.actions.map((action) => action.buttonTitle),
    ['Delete All Chats…', 'Delete All Analytics…', 'Delete Everything…']
  );
  state = await changes(() => rpc('settings.privacy.request', { action: 'deleteEverything' }), 'a request');
  assert.deepEqual(state.privacy.confirmation, {
    action: 'deleteEverything',
    title: 'Delete everything?',
    message: "Removes saved chats, metrics, generation settings, system prompts, model aliases and choices, saved “always allow” folder permissions, the MCP servers with their tools' permissions, and your skills. This also deletes scheduled tasks, their runs and files in their own folders, plus screenshot organizer settings and history. External working folders, filed screenshots and phone pairings remain. This cannot be undone.",
    confirmLabel: 'Delete Everything',
  });
  await rpc('settings.privacy.cancel');
  state = await snapshot();
  assert.equal(state.privacy.confirmation, undefined);
  assert.equal(state.privacy.deleting, false);

  // A chat's "MCP Servers…" brings the open Settings window to that tab.
  await changes(() => chat('serverSettings', {}), 'a request from a chat');
  state = await when((s) => s.selectedTab === 'servers', 'the MCP Servers tab');
  await rpc('settings.close');
  assert.ok(await rejects(snapshot()));
  await rpc('settings.close');
}

// A server added by the form, as a whole command line. The shared fixture speaks MCP over
// stdio and declares two tools.
async function verifyServers({ rpc, onEvent, root, dataDir }) {
  const { snapshot, changes, when } = surface(rpc, onEvent, 'settings');
  const config = path.join(dataDir, 'mcp.json');
  const fixture = path.join(root, 'fixture-server.sh');
  const name = 'Surface test server';
  const saved = () => JSON.parse(fs.readFileSync(config, 'utf8')).mcpServers;
  assert.ok(fs.existsSync(fixture));
  await rpc('settings.selectTab', { tab: 'servers' });
  try {
    let state = await when((s) => s.servers.isEmpty, 'the empty servers list');
    assert.equal(state.servers.strings.emptyMessage, 'No servers yet.');
    assert.equal(state.servers.rows.length, 0);
    assert.ok(state.servers.filePath.endsWith('mcp.json'));

    state = await changes(() => rpc('settings.servers.add'), 'the server sheet');
    assert.equal(state.servers.editor.title, 'Add Server');
    assert.equal(state.servers.editor.isNew, true);
    await rpc('settings.servers.editor.save');
    state = await snapshot();
    assert.equal(state.servers.editor.message, 'Give the server a name.');
    await rpc('settings.servers.editor.setName', { text: name });
    await rpc('settings.servers.editor.setCommand', { text: "/bin/sh '" + fixture + "' modern" });
    await rpc('settings.servers.editor.addArgument');
    await rpc('settings.servers.editor.addArgument');
    state = await snapshot();
    assert.equal(state.servers.editor.arguments.length, 2);
    const [first, second] = state.servers.editor.arguments;
    await rpc('settings.servers.editor.setArgument', { id: first.id, text: 'one two' });
    await rpc('settings.servers.editor.removeArgument', { id: second.id });
    await rpc('settings.servers.editor.addVariable');
    await rpc('settings.servers.editor.addVariable');
    state = await snapshot();
    assert.equal(state.servers.editor.variables.length, 2);
    await rpc('settings.servers.editor.removeVariable', { id: state.servers.editor.variables[1].id });
    const variable = state.servers.editor.variables[0];
    await rpc('settings.servers.editor.setVariable', { id: variable.id, name: 'SURFACE_CHECK' });
    await rpc('settings.servers.editor.setVariable', { id: variable.id, value: 'yes' });
    state = await snapshot();
    assert.deepEqual(state.servers.editor.arguments, [{ id: first.id, text: 'one two' }]);
    assert.deepEqual(state.servers.editor.variables, [{ id: variable.id, name: 'SURFACE_CHECK', value: 'yes' }]);
    state = await changes(() => rpc('settings.servers.editor.save'), 'the saved server');
    assert.equal(state.servers.editor, undefined);
    assert.equal(state.servers.isEmpty, false);
    assert.equal(state.servers.selected.name, name);
    assert.equal(state.servers.selected.command, '/bin/sh');
    assert.deepEqual(state.servers.selected.arguments, [fixture, 'modern', 'one two']);
    assert.deepEqual(state.servers.selected.variableNames, ['SURFACE_CHECK']);
    assert.equal(state.servers.selected.splitNote, 'The command line was split into a program and 2 arguments.');
    assert.deepEqual(saved()[name], {
      command: '/bin/sh',
      args: [fixture, 'modern', 'one two'],
      env: { SURFACE_CHECK: 'yes' },
    });
    const id = state.servers.selected.id;

    // The real child process answers, and the mark and the tools follow.
    state = await when(
      (s) => s.servers.rows.find((row) => row.id === id)?.state === 'running' && s.servers.selected.tools.length,
      'the server to start and list its tools'
    );
    const row = state.servers.rows.find((item) => item.id === id);
    assert.equal(row.statusText, 'Running · 2 tools');
    assert.equal(row.selected, true);
    assert.equal(row.enabled, true);
    assert.equal(state.servers.selected.tools.length, 2);
    assert.equal(state.servers.selected.testLabel, 'Restart');
    assert.ok(state.servers.selected.contextCost.startsWith('About '));
    assert.deepEqual(
      state.servers.permissionOptions.map((option) => option.label),
      ['Ask First', 'Always Allow']
    );
    const tool = state.servers.selected.tools[0].name;
    state = await changes(
      () => rpc('settings.servers.setToolOffered', { id, tool, on: false }),
      'a tool switched off'
    );
    assert.equal(state.servers.selected.tools[0].offered, false);
    assert.deepEqual(saved()[name].disabledTools, [tool]);
    await rpc('settings.servers.setToolOffered', { id, tool, on: true });
    await rpc('settings.servers.setToolPermission', { id, tool, mode: 'alwaysAllow' });
    state = await when((s) => s.servers.selected.tools[0].permission === 'alwaysAllow', 'always allow');
    await rpc('settings.servers.setToolPermission', { id, tool, mode: 'ask' });
    state = await when((s) => s.servers.selected.tools[0].permission === 'ask', 'the permission revoked');
    await rpc('settings.servers.test', { id });
    state = await when(
      (s) => !s.servers.selected.testing && s.servers.rows[0].state === 'running' && s.servers.selected.statistics,
      'the restarted server'
    );
    assert.equal(state.servers.selected.statistics, 'No calls since the app was launched.');

    state = await changes(() => rpc('settings.servers.edit', { id }), 'the edit sheet');
    assert.equal(state.servers.editor.title, 'Edit Server');
    assert.equal(state.servers.editor.name, name);
    assert.equal(state.servers.editor.variables[0].value, 'yes');
    await rpc('settings.servers.editor.cancel');
    assert.equal((await snapshot()).servers.editor, undefined);

    // The paste sheet, opened on text the test supplies: the clipboard belongs to the
    // person at this Mac and is neither read nor written here.
    const pasted = JSON.stringify({
      mcpServers: {
        'Surface pasted server': { command: '/bin/sh', args: [fixture, 'legacy'] },
        Remote: { url: 'https://example.invalid/mcp' },
      },
    });
    state = await changes(() => rpc('settings.servers.import.begin', { text: 'npx' }), 'the paste sheet');
    assert.equal(state.servers.import.text, 'npx');
    await rpc('settings.servers.import.setText', { text: pasted });
    state = await snapshot();
    assert.equal(state.servers.import.preview.summary, '1 server understood, 1 skipped');
    assert.equal(state.servers.import.preview.understood, true);
    assert.equal(state.servers.import.canAdd, true);
    assert.deepEqual(state.servers.import.preview.servers, [
      {
        name: 'Surface pasted server',
        nameDerived: false,
        command: '/bin/sh',
        arguments: [fixture, 'legacy'],
        variableNames: [],
      },
    ]);
    assert.equal(state.servers.import.preview.skipped[0].name, 'Remote');
    state = await changes(() => rpc('settings.servers.import.add'), 'the import');
    assert.equal(state.servers.import.report.summary, 'Added 1 server: Surface pasted server.');
    assert.equal(state.servers.import.text, '');
    await rpc('settings.servers.import.done');
    state = await snapshot();
    assert.equal(state.servers.import, undefined);
    assert.equal(state.servers.rows.length, 2);
    assert.equal(state.tabs.find((tab) => tab.id === 'servers').badge, undefined);
    assert.equal(state.servers.selected.name, 'Surface pasted server');
    const pastedID = state.servers.selected.id;

    // A command line with no name, for a program that is not there: the name is made from
    // the command, the row turns red with the reason, and the tab gets its badge.
    await rpc('settings.servers.import.begin', { text: '/nonexistent/surface-missing-program --flag' });
    state = await snapshot();
    assert.equal(state.servers.import.preview.servers.length, 1);
    assert.equal(state.servers.import.preview.servers[0].nameDerived, true);
    assert.deepEqual(state.servers.import.preview.servers[0].arguments, ['--flag']);
    const broken = state.servers.import.preview.servers[0].name;
    await rpc('settings.servers.import.add');
    await rpc('settings.servers.import.done');
    const failed = (s) => s.servers.rows.find((item) => item.name === broken && item.state === 'failed');
    state = await when(failed, 'the server that cannot start to fail', 30000);
    const brokenID = failed(state).id;
    assert.equal(failed(state).statusText, 'Failed');
    assert.ok(failed(state).failureReason.startsWith('There is no program at /nonexistent/surface-missing-program.'));
    assert.equal(state.tabs.find((tab) => tab.id === 'servers').badge, 1);
    await rpc('settings.servers.tryAgain', { id: brokenID });
    await when(failed, 'the server to fail again', 30000);

    await rpc('settings.servers.select', { id });
    await rpc('settings.servers.setEnabled', { id, on: false });
    state = await when((s) => s.servers.rows.find((item) => item.id === id).state === 'off', 'switching off');
    assert.equal(state.servers.rows.find((item) => item.id === id).statusText, 'Switched off');
    assert.equal(state.servers.selected.canTest, false);
    assert.equal(saved()[name].disabled, true);

    state = await changes(() => rpc('settings.servers.remove', { id }), 'the removal question');
    assert.equal(state.servers.removal.title, 'Remove "' + name + '"?');
    assert.equal(state.servers.removal.id, id);
    await rpc('settings.servers.cancelRemoval');
    assert.equal((await snapshot()).servers.removal, undefined);
    assert.ok(saved()[name]);
    for (const server of [id, pastedID, brokenID]) {
      await rpc('settings.servers.remove', { id: server });
      await rpc('settings.servers.confirmRemoval');
    }
    state = await when((s) => s.servers.rows.length === 0, 'the servers removed');
    assert.equal(state.servers.selected, undefined);
    assert.deepEqual(saved(), {});
  } finally {
    fs.rmSync(config, { force: true });
  }
  await when((s) => s.servers.isEmpty && !s.servers.fileProblem, 'the servers file gone');
}

// Only in a copy of the bridge whose environment has a skills folder.
async function verifySkills({ rpc, onEvent, root, dataDir }) {
  const { snapshot, changes, when } = surface(rpc, onEvent, 'settings');
  const preference = (key, type) => systemPreferences.getUserDefault(key, type);
  const folder = path.join(dataDir, 'skills');
  const document = (name) =>
    ['---', 'name: ' + name, 'description: Checks the settings bridge.', '---', '', '# Steps', '', 'Do **it**.', ''].join(
      '\n'
    );
  await rpc('settings.selectTab', { tab: 'skills' });
  let state = await when((s) => s.skills.isEmpty, 'the empty skills list');
  assert.equal(state.skills.strings.emptyMessage, 'No skills yet.');
  assert.match(state.skills.folderPath, /\/skills\/?$/);

  state = await changes(() => rpc('settings.skills.new'), 'the skill sheet');
  assert.equal(state.skills.editor.title, 'New Skill');
  assert.ok(state.skills.editor.text.startsWith('---'));
  await rpc('settings.skills.editor.setText', { text: 'not a skill' });
  await rpc('settings.skills.editor.save');
  state = await snapshot();
  assert.ok(state.skills.editor.error.length > 0, 'the sheet stays open and says why');
  await rpc('settings.skills.editor.setText', { text: document('surface-skill') });
  state = await changes(() => rpc('settings.skills.editor.save'), 'the saved skill');
  assert.equal(state.skills.editor, undefined);
  assert.equal(state.skills.statusMessage, 'Added the skill "surface-skill".');
  assert.deepEqual(
    state.skills.rows.map((row) => [row.name, row.on, row.selected, row.status, row.description]),
    [['surface-skill', true, true, 'On', 'Checks the settings bridge.']]
  );
  assert.equal(fs.readFileSync(path.join(folder, 'surface-skill', 'SKILL.md'), 'utf8'), document('surface-skill'));
  // The instructions arrive as the chat's Markdown does: blocks, never markup.
  assert.equal(state.skills.selected.usable, true);
  assert.deepEqual(
    state.skills.selected.blocks.map((block) => block.kind),
    ['heading', 'paragraph']
  );
  assert.equal(state.skills.selected.blocks[0].runs[0].text, 'Steps');

  state = await changes(() => rpc('settings.skills.setOn', { name: 'surface-skill', on: false }), 'a switch');
  assert.equal(state.skills.rows[0].on, false);
  assert.equal(state.skills.rows[0].status, 'Switched off');
  assert.deepEqual(preference('disabledSkills', 'array'), ['surface-skill']);
  await rpc('settings.skills.setOn', { name: 'surface-skill', on: true });
  assert.equal(state.skills.agentSavesSkills, true);
  state = await changes(() => rpc('settings.skills.setAgentSaves', { on: false }), 'the agent switch');
  assert.equal(state.skills.agentSavesSkills, false);
  assert.equal(preference('agentSavesSkills', 'boolean'), false);
  await rpc('settings.skills.setAgentSaves', { on: true });

  state = await changes(() => rpc('settings.skills.edit', { name: 'surface-skill' }), 'the edit sheet');
  assert.equal(state.skills.editor.title, 'Edit surface-skill');
  assert.equal(state.skills.editor.editing, 'surface-skill');
  await rpc('settings.skills.editor.setText', { text: document('another-name') });
  await rpc('settings.skills.editor.save');
  state = await snapshot();
  assert.ok(state.skills.editor.error.startsWith("A skill's name is its folder's name"));
  await rpc('settings.skills.editor.cancel');

  // A folder that holds a skill, as "Add from Folder…" would hand over. Adding it again
  // asks before it takes the place of the one that is there.
  const source = path.join(fs.mkdtempSync(path.join(root, 'skill-source-')), 'folder-skill');
  fs.mkdirSync(source);
  fs.writeFileSync(path.join(source, 'SKILL.md'), document('folder-skill'));
  fs.writeFileSync(path.join(source, 'notes.txt'), 'A file beside it.\n');
  state = await changes(() => rpc('settings.skills.addFolderPath', { path: source }), 'a skill folder');
  assert.equal(state.skills.statusMessage, 'Added the skill "folder-skill", with 1 other file.');
  assert.equal(state.skills.selected.name, 'folder-skill');
  assert.equal(state.skills.selected.files, 'notes.txt');
  state = await changes(() => rpc('settings.skills.addFolderPath', { path: source }), 'the replacement question');
  assert.equal(state.skills.replacement.name, 'folder-skill');
  await rpc('settings.skills.cancelReplacement');
  await rpc('settings.skills.select', {});
  state = await snapshot();
  assert.equal(state.skills.replacement, undefined);
  assert.equal(state.skills.selected, undefined);
  fs.rmSync(path.join(source, 'notes.txt'));
  await rpc('settings.skills.addFolderPath', { path: source });
  await rpc('settings.skills.confirmReplacement');
  state = await snapshot();
  assert.equal(state.skills.statusMessage, 'Added the skill "folder-skill".');
  assert.equal(state.skills.selected.files, undefined);

  if (headful) {
    state = await changes(() => rpc('settings.skills.addFolder'), 'the folder chooser');
    assert.equal(state.choosing, 'skillFolder');
    await until(() => openPanelKind() === 'folder', 'the native skill-folder chooser');
  }
  await rpc('settings.close');
  await until(() => openPanelKind() === null, 'the chooser to close with Settings');
  await rpc('settings.open', { tab: 'skills' });

  state = await changes(() => rpc('settings.skills.remove', { name: 'folder-skill' }), 'the removal question');
  assert.deepEqual(state.skills.removal, { name: 'folder-skill' });
  await rpc('settings.skills.cancelRemoval');
  assert.equal((await snapshot()).skills.removal, undefined);
  for (const name of ['folder-skill', 'surface-skill']) {
    await rpc('settings.skills.remove', { name });
    await rpc('settings.skills.confirmRemoval');
  }
  state = await when((s) => s.skills.isEmpty, 'the skills removed');
  assert.equal(state.skills.statusMessage, 'Removed "surface-skill".');
  assert.deepEqual(
    fs.readdirSync(folder).filter((entry) => !entry.startsWith('.')),
    []
  );
}

// The dashboard reads two tables of numbers. The rows are written straight into the
// disposable database, as a model's responses and an agent's tool calls would leave them.
async function verifyAnalytics({ rpc, onEvent, root, dataDir, helper }) {
  const { snapshot, changes, when } = surface(rpc, onEvent, 'analytics');
  const database = path.join(dataDir, 'localagent.sqlite');
  const sqlite = (sql) =>
    execFileSync('/usr/bin/sqlite3', ['-bail', '-cmd', '.timeout 5000', database], {
      input: sql,
      encoding: 'utf8',
    }).trim();
  const id = () => "X'" + randomUUID().replaceAll('-', '') + "'";
  // Seconds since 2001, as the tables keep time.
  const now = Date.now() / 1000 - 978307200;
  const day = 86400;
  const alpha = 'surface-org/Alpha-4bit@aaaaaaa1111';
  const beta = 'surface-org/Beta-8bit@bbbbbbb2222';
  const generation = ({ at, model, tokens, speed, origin = 'window', offered = 0, calls = 0, rejected = 0, version = '0.0.1' }) =>
    'INSERT INTO generations(id,created_at,model_ref,engine_version,anonymous,prompt_tokens,' +
    'prompt_tokens_cached,output_tokens,ttft_ms,prompt_ms,generation_ms,prompt_tps,generation_tps,' +
    'stop_reason,app_version,tools_offered,tool_calls,tool_calls_rejected,images,origin) VALUES(' +
    [id(), at, "'" + model + "'", "'test'", 0, 50, 0, tokens, 400, 500, 2000, 100, speed, "'end'"].join(',') +
    ",'" +
    version +
    "'," +
    [offered, calls, rejected, 0, "'" + origin + "'"].join(',') +
    ');';
  const toolRun = (kind, outcome, duration) =>
    'INSERT INTO tool_runs(id,created_at,kind,duration_ms,outcome,anonymous,app_version) VALUES(' +
    [id(), now - 60, "'" + kind + "'", duration, "'" + outcome + "'", 0, "'0.0.1'"].join(',') +
    ');';

  assert.ok(await rejects(snapshot()), 'a closed surface has no snapshot');
  await rpc('analytics.open');
  await rpc('analytics.open');
  let state = await when((s) => s.state !== 'loading', 'the dashboard to load');
  assert.equal(state.surface, 'analytics');
  const recorded = Number(sqlite('SELECT (SELECT COUNT(*) FROM generations) + (SELECT COUNT(*) FROM tool_runs);'));
  if (recorded === 0) {
    assert.equal(state.state, 'empty');
    assert.equal(state.showsResponses, false);
    assert.equal(state.showsTools, false);
    assert.equal(state.tiles, undefined);
    assert.equal(state.responsesNotice, undefined);
    assert.equal(state.export.canExport, false);
    assert.deepEqual(
      state.export.choices.map((choice) => [choice.id, choice.title, choice.enabled]),
      [['responses', 'Responses…', false]]
    );
    assert.equal(state.filters.range, 'allTime');
    assert.equal(state.filters.origin, undefined);
    assert.deepEqual(
      state.filters.rangeOptions.map((option) => option.label),
      ['Last 24 Hours', 'Last 7 Days', 'Last 30 Days', 'All Time', 'Custom Range']
    );
  }

  // A model run made rows of its own first. What is asserted below is about these.
  sqlite('DELETE FROM generations; DELETE FROM tool_runs;');
  sqlite(
    [
      'BEGIN IMMEDIATE;',
      generation({ at: now - 40 * day, model: alpha, tokens: 100, speed: 10 }),
      generation({ at: now - 3600, model: alpha, tokens: 100, speed: 20, offered: 6, calls: 3, rejected: 1 }),
      generation({ at: now - 1800, model: alpha, tokens: 100, speed: 30, origin: 'quick_ask', version: '0.0.2' }),
      // Too short for a median: counted in the totals only.
      generation({ at: now - 900, model: alpha, tokens: 4, speed: 500 }),
      generation({ at: now - 600, model: beta, tokens: 16, speed: 50 }),
      toolRun('read_file', 'done', 100),
      toolRun('read_file', 'error', 300),
      toolRun('mcp', 'denied', 'NULL'),
      'COMMIT;',
    ].join('\n')
  );
  // Rows written by another process are not announced: this is what Refresh is for.
  state = await changes(() => rpc('analytics.refresh'), 'the rows');
  assert.equal(state.state, 'content');
  assert.equal(state.showsResponses, true);
  assert.equal(state.showsTools, true);
  const tile = (s, label) => s.tiles.find((item) => item.label === label)?.value;
  assert.deepEqual(
    state.tiles.map((item) => item.label),
    ['Responses', 'Tokens generated', 'Time generating', 'Models', 'Tool calls', 'Tool calls rejected']
  );
  assert.equal(tile(state, 'Responses'), '5');
  assert.equal(tile(state, 'Tokens generated'), '320');
  assert.equal(tile(state, 'Models'), '2');
  assert.equal(tile(state, 'Tool calls'), '3');
  assert.equal(tile(state, 'Tool calls rejected'), '25%');

  // The table starts with the fastest model, and its numbers are the view model's.
  assert.deepEqual(state.table.columns, [
    'name', 'generationSpeed', 'promptSpeed', 'timeToFirstToken', 'toolRejectionRate', 'responses',
    'outputTokens', 'generationTime',
  ]);
  assert.deepEqual(state.table.sort, { column: 'generationSpeed', ascending: false });
  assert.deepEqual(
    state.table.rows.map((row) => [row.modelRef, row.cells.name, row.values.generationSpeed, row.values.responses]),
    [
      [beta, 'Beta-8bit', 50, 1],
      [alpha, 'Alpha-4bit', 20, 4],
    ]
  );
  const alphaRow = state.table.rows[1];
  assert.match(alphaRow.cells.generationSpeed, /^20[.,]0 tok\/s$/);
  assert.equal(alphaRow.cells.responses, '4');
  assert.equal(alphaRow.cells.outputTokens, '304');
  assert.equal(alphaRow.cells.toolRejectionRate, '25%');
  assert.equal(alphaRow.toolCallsHelp, '1 of 4 tool calls rejected');
  assert.equal(alphaRow.values.timeToFirstToken, 400);
  assert.equal(state.table.rows[0].cells.toolRejectionRate, '—');
  // The chart shows the most-used model: one point per response long enough to count.
  assert.equal(state.table.selected, alpha);
  assert.equal(alphaRow.selected, true);
  assert.deepEqual(state.speedOverTime.model, { modelRef: alpha, name: 'Alpha-4bit' });
  assert.deepEqual(
    state.speedOverTime.points.map((point) => point.tokensPerSecond),
    [10, 20, 30]
  );
  assert.deepEqual(
    state.speedOverTime.trend.map((item) => item.tokensPerSecond),
    [20, 20, 20]
  );
  assert.deepEqual(
    state.speedOverTime.versionChanges.map((change) => change.appVersion),
    ['0.0.2']
  );
  assert.equal(state.speedOverTime.versionChanges[0].time, state.speedOverTime.points[2].time);
  const point = state.speedOverTime.points[1];
  assert.ok(Math.abs(point.time / 1000 - (now - 3600 + 978307200)) < 1);
  assert.equal(point.outputTokens, 100);
  assert.match(point.detail, /^20[.,]0 tok\/s · 100 tokens · /);
  assert.equal(state.notes.length, 2);
  assert.ok(state.notes[0].startsWith('Speeds are medians.'));
  // Tools: one row per kind, most calls first.
  assert.equal(state.tools.subtitle.startsWith('All models:'), true);
  assert.deepEqual(
    state.tools.rows.map((row) => [row.kind, row.label, row.calls, row.medianDurationMs, row.errors, row.denied]),
    [
      ['read_file', 'read_file', 2, 200, 1, 0],
      ['mcp', 'MCP server tools', 1, undefined, 0, 1],
    ]
  );
  assert.equal(state.tools.rows[0].errorsText, '50%');
  assert.equal(state.tools.rows[1].medianText, '—');
  assert.equal(state.tools.rows[1].deniedText, '100%');

  // Sorting, as a click on a header: first click, then the other way round.
  state = await changes(() => rpc('analytics.sort', { column: 'name' }), 'a sort');
  assert.deepEqual(state.table.sort, { column: 'name', ascending: true });
  assert.deepEqual(
    state.table.rows.map((row) => row.cells.name),
    ['Alpha-4bit', 'Beta-8bit']
  );
  await rpc('analytics.sort', { column: 'name' });
  state = await snapshot();
  assert.deepEqual(state.table.sort, { column: 'name', ascending: false });
  assert.equal(state.table.rows[0].cells.name, 'Beta-8bit');
  await rpc('analytics.sort', { column: 'generationSpeed' });
  state = await changes(() => rpc('analytics.selectModel', { modelRef: beta }), 'a selected row');
  assert.equal(state.speedOverTime.model.modelRef, beta);
  assert.equal(state.speedOverTime.points.length, 1);
  assert.equal(state.table.rows.find((row) => row.modelRef === beta).selected, true);

  // Filters. The Tools section follows the date range alone.
  assert.equal(state.filters.origin.allLabel, 'Windows and Quick Ask');
  assert.deepEqual(state.filters.origin.options, [
    { id: 'window', label: 'Windows' },
    { id: 'quick_ask', label: 'Quick Ask' },
  ]);
  assert.deepEqual(
    state.filters.modelOptions.map((option) => option.name),
    ['Alpha-4bit', 'Beta-8bit']
  );
  state = await changes(() => rpc('analytics.setRange', { preset: 'last30Days' }), 'a date range');
  assert.equal(state.filters.range, 'last30Days');
  assert.equal(tile(state, 'Responses'), '4');
  state = await changes(() => rpc('analytics.setOrigin', { origin: 'quick_ask' }), 'an origin');
  assert.equal(state.filters.origin.value, 'quick_ask');
  assert.equal(tile(state, 'Responses'), '1');
  state = await changes(() => rpc('analytics.setModel', { modelRef: beta }), 'a model');
  assert.equal(state.filters.model, beta);
  assert.equal(state.state, 'content');
  assert.equal(state.showsResponses, false);
  assert.equal(state.tiles, undefined);
  assert.equal(state.responsesNotice.title, 'No Matching Responses');
  assert.equal(state.responsesNotice.offersReset, true);
  assert.equal(state.tools.rows.length, 2);
  assert.ok(await rejects(rpc('analytics.setModel', { modelRef: 'surface-org/Missing' })));
  state = await changes(() => rpc('analytics.resetFilters'), 'the filters reset');
  assert.equal(state.filters.range, 'allTime');
  assert.equal(state.filters.model, undefined);
  assert.equal(state.filters.isFiltered, false);
  assert.equal(tile(state, 'Responses'), '5');
  // A custom range is whole days. One that ends a month ago shows the oldest response.
  const local = (seconds) => {
    const date = new Date((seconds + 978307200) * 1000);
    const pad = (number) => String(number).padStart(2, '0');
    return date.getFullYear() + '-' + pad(date.getMonth() + 1) + '-' + pad(date.getDate());
  };
  await rpc('analytics.setRange', { preset: 'custom' });
  await rpc('analytics.setCustomRange', { start: local(now - 45 * day), end: local(now - 35 * day) });
  state = await snapshot();
  assert.equal(state.filters.isCustomRange, true);
  assert.equal(state.filters.customStart, local(now - 45 * day));
  assert.equal(state.filters.customEnd, local(now - 35 * day));
  assert.equal(tile(state, 'Responses'), '1');
  assert.equal(state.showsTools, false);
  assert.equal(state.tools, undefined);
  assert.ok(await rejects(rpc('analytics.setCustomRange', { start: 'yesterday' })));
  await rpc('analytics.resetFilters');

  // Export: the whole table, whatever the filters show. A path is the test's stand-in for
  // the save panel's answer; the panel itself is checked after it.
  assert.deepEqual(
    state.export.choices.map((choice) => [choice.id, choice.title, choice.enabled]),
    [
      ['responses', 'Responses…', true],
      ['toolCalls', 'Tool Calls…', true],
    ]
  );
  const exported = path.join(root, 'exported-generations.csv');
  state = await changes(() => rpc('analytics.exportTo', { kind: 'responses', path: exported }), 'an export');
  assert.equal(state.export.message, 'Exported 5 responses.');
  const lines = fs.readFileSync(exported, 'utf8').split('\r\n');
  assert.ok(lines[0].startsWith('id,created_at,model_ref,'));
  assert.equal(lines.length, 7);
  assert.equal(lines.filter((line) => line.includes(alpha)).length, 4);
  if (headful) {
    await rpc('analytics.export', { kind: 'toolCalls' });
    state = await when((s) => s.export.saving, 'the export waiting for the save panel');
    await until(() => helper.savePanelVisible(), 'the native save panel');
  }
  await rpc('analytics.close');
  await until(() => !helper.savePanelVisible(), 'the save panel to close with Analytics');
  assert.ok(await rejects(snapshot()));

  // "Delete All Analytics…" in Settings empties the open dashboard.
  await rpc('analytics.open');
  await when((s) => s.state === 'content', 'the dashboard again');
  await rpc('settings.open', { tab: 'privacy' });
  await rpc('settings.privacy.request', { action: 'deleteAllAnalytics' });
  assert.equal((await rpc('settings.snapshot')).privacy.confirmation.confirmLabel, 'Delete All Analytics');
  let announced = false;
  const off = onEvent((event, payload) => {
    if (event === 'surfaceChanged' && payload.surface === 'analytics') announced = true;
  });
  try {
    await rpc('settings.privacy.confirm');
    await until(() => announced, 'surfaceChanged for the deleted analytics');
  } finally {
    off();
  }
  assert.equal((await rpc('settings.snapshot')).privacy.statusMessage, 'All analytics were deleted.');
  await rpc('settings.close');
  state = await when((s) => s.state === 'empty', 'the emptied dashboard');
  assert.equal(state.export.canExport, false);
  assert.equal(Number(sqlite('SELECT (SELECT COUNT(*) FROM generations) + (SELECT COUNT(*) FROM tool_runs);')), 0);
  await rpc('analytics.close');
}

/** Runs inside the packaged Electron test app with its real native bridge and a disposable data directory. */
async function verifySurfaces({ rpc: chat, onEvent, root, dataDir }) {
  assert.equal(path.dirname(dataDir), root);
  // Neither surface is a chat window's: the commands carry no window.
  const rpc = (name, args = {}) => chat(name, args, null);
  const helper = require('./surface-helper.node');
  await verifySettings({ rpc, chat, onEvent, root, dataDir });
  await verifyAnalytics({ rpc, onEvent, root, dataDir, helper });
  process.stdout.write('Settings and Analytics passed through the bridge.\n');
}

module.exports = { verifySurfaces };
