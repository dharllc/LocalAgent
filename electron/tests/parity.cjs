'use strict';

// What the chat window can do (first written for parity with the former SwiftUI edition),
// checked through the bridge of the packaged app: the commands a renderer sends and the
// snapshot it draws from. Nothing here looks at the
// renderer's own document. No model's weights are needed: a model is listed, and can be
// selected, from a handful of small files.
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs');
const path = require('node:path');
const { systemPreferences } = require('electron');

const root = process.env.LOCALAGENT_SMOKE_ROOT;
// A run that loads real weights finds its models in the user's own folders.
const realModels =
  process.env.LOCALAGENT_MODEL_TESTS === '1' || Boolean(process.env.LOCALAGENT_ELECTRON_AGENT_MODEL);
const hub = root ? path.join(root, 'parity-models') : undefined;
const notesFile = root ? path.join(root, 'parity.json') : undefined;
const canaryKey = 'LocalAgentParityCanary';
const folderNotice = 'Choose a working folder before sending.';
const imageModelReason = "An image model. The agent's generate_image tool uses it.";
const skillName = 'parity-check';
const skillPurpose = 'Checks that a skill written into the folder is listed. Use it in tests.';

function writeFiles(directory, files) {
  for (const [name, contents] of Object.entries(files)) {
    const file = path.join(directory, name);
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, contents);
  }
}

// What the catalog lists as a model that can be chosen: a configuration that names an
// architecture the engine has, a tokenizer, a chat template that takes tools, and a
// weights file. Choosing it loads nothing.
function chatModel(name) {
  writeFiles(path.join(hub, name), {
    'config.json': JSON.stringify({ model_type: 'llama', quantization: { bits: 4, group_size: 64 } }),
    'tokenizer.json': '{}',
    'tokenizer_config.json': JSON.stringify({
      chat_template: '{% if tools %}{{ tools }}{% endif %}{{ messages }}',
    }),
    'model.safetensors': Buffer.alloc(16),
  });
}

// What the catalog recognises as the image model, whole: the pipeline's index and one
// file for each of its parts (docs/spec/image-generation.md, "The image models").
function writeImageModel(folder) {
  writeFiles(folder, {
    'model_index.json': JSON.stringify({ _class_name: 'Flux2KleinPipeline' }),
    'scheduler/scheduler_config.json': '{}',
    'text_encoder/config.json': '{}',
    'text_encoder/model.safetensors': Buffer.alloc(16),
    'tokenizer/tokenizer.json': '{}',
    'transformer/config.json': '{}',
    'transformer/diffusion_pytorch_model.safetensors': Buffer.alloc(16),
    'vae/config.json': '{}',
    'vae/diffusion_pytorch_model.safetensors': Buffer.alloc(16),
  });
}

// The model folders are read when the bridge starts, which is after this file is loaded
// and before any window opens. So the packaged tests see these models and no others.
if (hub && !realModels) {
  if (!fs.existsSync(hub)) {
    chatModel('Parity-Alpha-4bit');
    chatModel('Parity-Beta-4bit');
  }
  process.env.HF_HUB_CACHE = hub;
}

const delay = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

async function until(read, description, timeout = 12000) {
  const deadline = Date.now() + timeout;
  for (;;) {
    const value = await read();
    if (value) return value;
    if (Date.now() > deadline) throw new Error('Timed out waiting for ' + description);
    await delay(35);
  }
}

async function close(window) {
  if (!window || window.isDestroyed()) return;
  const closed = once(window, 'closed');
  window.close();
  await closed;
}

function checks(request) {
  const rpc = (command, args, window) => request(command, args ?? {}, window);
  const state = (window, description, accept = (snapshot) => snapshot.loaded) =>
    until(async () => {
      const snapshot = await rpc('snapshot', {}, window);
      return accept(snapshot) && snapshot;
    }, description);
  return { rpc, state };
}

// A one-pixel PNG, standing in for a picture the image tool made.
const picture =
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==';

// A saved agent chat whose one turn made an image and read a skill, as the tool loop
// stores them: the calls with the assistant's message, each result in a tool message, and
// the picture as that message's attachment.
function seedToolChat(dataDir, folder) {
  const ids = {
    chat: randomUUID().toUpperCase(),
    user: randomUUID().toUpperCase(),
    calls: randomUUID().toUpperCase(),
    image: randomUUID().toUpperCase(),
    skill: randomUUID().toUpperCase(),
    answer: randomUUID().toUpperCase(),
    picture: randomUUID().toUpperCase(),
  };
  const blob = (uuid) => "X'" + uuid.replaceAll('-', '') + "'";
  const text = (value) => "CAST(X'" + Buffer.from(value).toString('hex') + "' AS TEXT)";
  const calls = JSON.stringify([
    { arguments: { prompt: { string: 'A red kite over a beach' } }, id: 'call-1', name: 'generate_image' },
    { arguments: { name: { string: skillName } }, id: 'call-2', name: 'use_skill' },
  ]);
  const result = (callID, toolName, content) =>
    JSON.stringify({
      call_id: callID,
      content,
      duration_ms: 1500,
      is_error: false,
      tool_name: toolName,
      was_denied: false,
    });
  const message = (id, seq, role, content, toolCalls, toolResult) =>
    '(' +
    [
      blob(id),
      blob(ids.chat),
      seq,
      "'" + role + "'",
      text(content),
      "''",
      "'complete'",
      seq + 1,
      toolCalls ? text(toolCalls) : 'NULL',
      toolResult ? text(toolResult) : 'NULL',
    ].join(',') +
    ')';
  const bytes = Buffer.from(picture, 'base64');
  const sql = [
    'BEGIN IMMEDIATE;',
    'INSERT INTO chats(id,title,created_at,updated_at,session_type,system_prompt,settings_json,working_dir)',
    'VALUES(' +
      [blob(ids.chat), "'Parity tool fixture'", 1, 2, "'agent'", "''", "'{}'", text(folder)].join(',') +
      ');',
    'INSERT INTO messages(id,chat_id,seq,role,content,thinking,status,created_at,tool_calls_json,tool_result_json) VALUES',
    [
      message(ids.user, 0, 'user', 'Draw a kite'),
      message(ids.calls, 1, 'assistant', '', calls),
      message(ids.image, 2, 'tool', '', undefined, result('call-1', 'generate_image', 'One image was made.')),
      message(ids.skill, 3, 'tool', '', undefined, result('call-2', 'use_skill', 'The instructions.')),
      message(ids.answer, 4, 'assistant', 'Here is the kite.'),
    ].join(',\n') + ';',
    'INSERT INTO message_attachments(id,message_id,seq,kind,file_name,text,data,media_type,byte_count)',
    'VALUES(' +
      [
        blob(ids.picture),
        blob(ids.image),
        0,
        "'image'",
        "'image.png'",
        "''",
        "X'" + bytes.toString('hex') + "'",
        "'image/png'",
        bytes.length,
      ].join(',') +
      ');',
    'COMMIT;',
  ].join('\n');
  execFileSync(
    '/usr/bin/sqlite3',
    ['-bail', '-cmd', '.timeout 5000', path.join(dataDir, 'localagent.sqlite')],
    { input: sql }
  );
  return ids;
}

// The video the packaged tests play: tests/fixtures/kite.mp4, copied beside them by
// scripts/smoke.cjs. Two seconds of a kite, 832 by 480, H.264 in a fragmented MP4, as the
// app's MP4 writer makes one (scripts/gallery/video.cjs says how it was made).
const kite = { width: 832, height: 480, seconds: 49 / 24 };
const kiteBytes = () => fs.readFileSync(path.join(root, 'kite.mp4'));

// A saved agent chat whose one turn made a video, as the tool loop stores it: the call with
// the assistant's message, its result in a tool message, and the video as that message's
// attachment, an MP4.
function seedVideoChat(dataDir, folder, bytes, title = 'Parity video fixture') {
  const ids = Object.fromEntries(
    ['chat', 'user', 'calls', 'result', 'answer', 'video'].map((name) => [name, randomUUID().toUpperCase()])
  );
  const blob = (uuid) => "X'" + uuid.replaceAll('-', '') + "'";
  const text = (value) => "CAST(X'" + Buffer.from(value).toString('hex') + "' AS TEXT)";
  const calls = JSON.stringify([
    {
      arguments: { prompt: { string: 'A red kite over a beach' }, shape: { string: 'landscape' } },
      id: 'call-1',
      name: 'generate_video',
    },
  ]);
  const result = JSON.stringify({
    call_id: 'call-1',
    content: 'One video was made.',
    duration_ms: 41000,
    is_error: false,
    tool_name: 'generate_video',
    was_denied: false,
  });
  const message = (id, seq, role, content, toolCalls, toolResult) =>
    '(' +
    [
      blob(id),
      blob(ids.chat),
      seq,
      "'" + role + "'",
      text(content),
      "''",
      "'complete'",
      seq + 1,
      toolCalls ? text(toolCalls) : 'NULL',
      toolResult ? text(toolResult) : 'NULL',
    ].join(',') +
    ')';
  const sql = [
    'BEGIN IMMEDIATE;',
    'INSERT INTO chats(id,title,created_at,updated_at,session_type,system_prompt,settings_json,working_dir)',
    'VALUES(' + [blob(ids.chat), text(title), 1, 2, "'agent'", "''", "'{}'", text(folder)].join(',') + ');',
    'INSERT INTO messages(id,chat_id,seq,role,content,thinking,status,created_at,tool_calls_json,tool_result_json) VALUES',
    [
      message(ids.user, 0, 'user', 'Make a clip of a kite'),
      message(ids.calls, 1, 'assistant', '', calls),
      message(ids.result, 2, 'tool', '', undefined, result),
      message(ids.answer, 3, 'assistant', 'Here is the kite.'),
    ].join(',\n') + ';',
    'INSERT INTO message_attachments(id,message_id,seq,kind,file_name,text,data,media_type,byte_count)',
    'VALUES(' +
      [
        blob(ids.video),
        blob(ids.result),
        0,
        "'video'",
        "'video.mp4'",
        "''",
        "X'" + bytes.toString('hex') + "'",
        "'video/mp4'",
        bytes.length,
      ].join(',') +
      ');',
    'COMMIT;',
  ].join('\n');
  execFileSync('/usr/bin/sqlite3', ['-bail', '-cmd', '.timeout 5000', path.join(dataDir, 'localagent.sqlite')], {
    input: sql,
  });
  return ids;
}

/** Whether a generated video is hidden, as its own row of the database says. */
function videoHidden(dataDir, id) {
  return execFileSync(
    '/usr/bin/sqlite3',
    [
      '-bail',
      '-cmd',
      '.timeout 5000',
      path.join(dataDir, 'localagent.sqlite'),
      "SELECT hidden FROM message_attachments WHERE id = X'" + id.replaceAll('-', '') + "'",
    ],
    { encoding: 'utf8' }
  ).trim();
}

/** The last model selected is the model of every later chat (docs/spec/models.md). */
async function verifyLastModel({ rpc, state, win, createWindow }) {
  const ready = (window, description) =>
    state(window, description, (snapshot) => snapshot.loaded && snapshot.models.some((model) => model.available));
  const first = await ready(win, 'the models to be listed');
  const available = first.models.filter((model) => model.available);
  if (!realModels) {
    assert.deepEqual(
      available.map((model) => model.name),
      ['Parity-Alpha-4bit', 'Parity-Beta-4bit']
    );
  }
  // Not the first in the list, so that being listed first is not what selects it.
  const chosen = available.at(-1);
  const window = await createWindow({});
  const selects = (snapshot) => snapshot.loaded && snapshot.selectedModel === chosen.id;
  await ready(window, 'a second window');
  await rpc('selectModel', { id: chosen.id }, window);
  const selected = await state(window, 'the selected model', selects);
  assert.equal(selected.modelTitle, chosen.name.split('/').at(-1));

  await rpc('newChat', {}, window);
  await state(
    window,
    'a new chat in the same window to start on the last model',
    (snapshot) => selects(snapshot) && snapshot.chatID !== selected.chatID
  );
  const other = await createWindow({});
  await state(other, 'a new window to start on the last model', selects);
  const tab = await createWindow({ tabOf: other });
  await state(tab, 'a new tab to start on the last model', selects);
  const anonymous = await createWindow({ anonymous: true });
  await state(anonymous, 'an anonymous window to start on the last model', selects);
  await Promise.all([close(tab), close(other), close(anonymous)]);
  return { window, chosen };
}

/** `generate_image` by install state, and the agent chat that needs no folder for it. */
async function verifyImageTool({ rpc, state, win, window }) {
  await rpc('sessionType', { type: 'agent' }, window);
  let agent = await state(window, 'an agent chat', (snapshot) => snapshot.sessionType === 'agent');
  assert.equal(agent.imageTool.supported, true, 'the app is given an image engine');
  assert.equal(agent.imageTool.enabled, true, 'the image tool is on until it is turned off');
  if (realModels) return;

  assert.equal(agent.hasWorkingFolder, false);
  assert.equal(agent.imageTool.installed, false);
  assert.equal(agent.imageTool.offered, false);
  assert.equal(agent.notice, folderNotice, 'with no image model an agent chat needs a folder');
  assert.equal(agent.offersFolderChoice, true);
  assert.deepEqual(await rpc('offeredTools', {}, window), []);

  writeImageModel(path.join(hub, 'FLUX.2-klein-4B'));
  await rpc('refreshModels', {}, window);
  agent = await state(window, 'the image model to be found', (snapshot) => snapshot.imageTool.installed);
  const listed = agent.models.find((model) => model.imageModel);
  assert.equal(listed.name, 'FLUX.2-klein-4B');
  assert.equal(listed.available, false, 'the image model is never selectable');
  assert.equal(listed.unavailableReason, imageModelReason);
  assert.equal(agent.imageTool.model, 'FLUX.2-klein-4B');
  assert.equal(agent.imageTool.offered, true);
  assert.notEqual(agent.notice, folderNotice, 'the image tool is enough for an agent chat');
  assert.equal(agent.offersFolderChoice, false);
  assert.deepEqual(await rpc('offeredTools', {}, window), ['generate_image']);

  const plain = await state(win, 'the first window', (snapshot) => snapshot.imageTool.installed);
  if (plain.sessionType === 'chat') assert.equal(plain.imageTool.offered, false, 'a plain chat has no tools');
}

/** The skills folder, the chat's skills, and which chat may save one. */
async function verifySkills({ rpc, state, window, createWindow, root, dataDir }) {
  const folder = path.join(dataDir, 'skills');
  assert.ok(fs.statSync(folder).isDirectory(), 'the skills folder is made beside the database');
  const work = fs.mkdtempSync(path.join(root, 'parity-work-'));

  let agent = await state(window, 'the skills item', (snapshot) => Boolean(snapshot.skills));
  assert.equal(agent.skills.label, 'No Skills');
  assert.deepEqual(agent.skills.rows, []);
  assert.equal(agent.skills.notice, 'Skills are offered in a chat that has a working folder.');

  await rpc('setWorkingFolder', { path: work }, window);
  agent = await state(window, 'the working folder', (snapshot) => snapshot.hasWorkingFolder);
  assert.equal(agent.skills.notice, undefined);
  assert.equal(agent.folderName, path.basename(work));
  assert.equal(agent.sessionType, 'agent');
  assert.equal(agent.permissionLabel, 'Ask First');
  assert.deepEqual(agent.inspector.changedFiles, []);
  let offered = await rpc('offeredTools', {}, window);
  assert.ok(offered.includes('write_file'));
  assert.ok(offered.includes('save_skill'), 'a saved chat may save a skill');
  assert.ok(!offered.includes('use_skill'), 'with no skill there is nothing to use');
  assert.ok(!offered.includes('remove_skill'), 'with no skill there is nothing to remove');

  // Written the way a person or a coding agent would add one: a folder, outside the app.
  writeFiles(path.join(folder, skillName), {
    'SKILL.md': ['---', 'name: ' + skillName, 'description: ' + skillPurpose, '---', '', '# Parity', ''].join('\n'),
  });
  agent = await state(window, 'the skill written into the folder', (snapshot) => snapshot.skills?.rows.length === 1);
  assert.equal(agent.skills.label, '1 Skill');
  assert.deepEqual(agent.skills.rows, [{ name: skillName, used: false, detail: skillPurpose }]);
  offered = await rpc('offeredTools', {}, window);
  for (const tool of ['use_skill', 'save_skill', 'remove_skill']) assert.ok(offered.includes(tool), tool);

  // A chat's "Skills…" is answered by Settings when it next opens: on its Skills tab,
  // whatever tab was asked for, with that skill's file showing.
  await rpc('skillSettings', { name: skillName }, window);
  assert.equal(await rpc('settings.open', { tab: 'general' }), 'skills', 'Settings has its Skills tab');
  await until(
    async () => (await rpc('settings.snapshot')).skills.selected?.name === skillName,
    'Settings to show the skill the chat asked for'
  );
  assert.equal(await rpc('settings.open', { tab: 'agent' }), 'agent');
  await rpc('settings.close');

  assert.equal(agent.inspectorOpen, false);
  await rpc('setInspector', { open: true }, window);
  await state(window, 'the inspector', (snapshot) => snapshot.inspectorOpen);
  await rpc('setInspector', { open: false }, window);
  await state(window, 'the inspector to close', (snapshot) => !snapshot.inspectorOpen);

  // An anonymous chat reads skills and is never offered a way to write one.
  const anonymous = await createWindow({ anonymous: true });
  try {
    await state(anonymous, 'an anonymous window');
    await rpc('sessionType', { type: 'agent' }, anonymous);
    await state(anonymous, 'an anonymous agent chat', (snapshot) => snapshot.sessionType === 'agent');
    await rpc('setWorkingFolder', { path: work }, anonymous);
    const hidden = await state(anonymous, 'its skills', (snapshot) => snapshot.skills?.rows.length === 1);
    assert.equal(hidden.anonymous, true);
    assert.equal(hidden.skills.rows[0].name, skillName);
    offered = await rpc('offeredTools', {}, anonymous);
    assert.ok(offered.includes('use_skill'), 'an anonymous chat uses skills');
    assert.ok(!offered.includes('save_skill'), 'an anonymous chat is never offered save_skill');
    assert.ok(!offered.includes('remove_skill'), 'an anonymous chat is never offered remove_skill');
    if (!realModels) assert.ok(offered.includes('generate_image'), 'the image tool asks nothing and writes nothing');
  } finally {
    await close(anonymous);
  }
  return work;
}

/** A generated image in its tool row, and the skill a saved chat says it used. */
async function verifyToolRows({ rpc, state, window, dataDir, work }) {
  const ids = seedToolChat(dataDir, work);
  await rpc('selectChat', { id: ids.chat }, window);
  const saved = await state(
    window,
    'the saved tool chat',
    (snapshot) => snapshot.chatID === ids.chat && snapshot.messages.length === 3
  );
  const [image, skill] = saved.messages[1].calls;
  assert.equal(image.name, 'generate_image');
  assert.equal(image.kind, 'generate_image');
  assert.equal(image.target, 'A red kite over a beach');
  assert.equal(image.state, 'succeeded');
  assert.equal(image.status, 'Done');
  assert.equal(image.images.length, 1);
  const shown = image.images[0];
  assert.equal(shown.id, ids.picture);
  assert.equal(shown.label, 'Generated image');
  assert.deepEqual([shown.width, shown.height], [1, 1]);
  assert.ok(shown.thumbnail.startsWith('data:image/jpeg;base64,'));
  // The picture's own bytes are not in the snapshot. They are asked for, once, by id.
  assert.ok(!JSON.stringify(saved).includes(picture));
  const full = await rpc('toolImage', { id: ids.picture }, window);
  assert.equal(full.image, 'data:image/png;base64,' + picture);
  assert.deepEqual([full.width, full.height], [1, 1]);
  await assert.rejects(rpc('toolImage', { id: randomUUID() }, window));
  // Copying and saving need an image of this chat: any other identifier does nothing.
  await rpc('copyImage', { id: randomUUID() }, window);
  await rpc('saveImage', { id: randomUUID() }, window);
  assert.equal(shown.hidden, false);

  // Hiding the picture: its row says so and carries no small picture of it, and the
  // choice is saved with the image, in its own row of the database. Shown again, the
  // small picture is back.
  const hiddenFlag = () =>
    execFileSync(
      '/usr/bin/sqlite3',
      [
        '-bail',
        '-cmd',
        '.timeout 5000',
        path.join(dataDir, 'localagent.sqlite'),
        "SELECT hidden FROM message_attachments WHERE id = X'" + ids.picture.replaceAll('-', '') + "'",
      ],
      { encoding: 'utf8' }
    ).trim();
  const pictureOf = (snapshot) => snapshot.messages[1]?.calls[0]?.images?.[0];
  assert.equal(hiddenFlag(), '0');
  await rpc('setImageHidden', { id: ids.picture, hidden: true }, window);
  const hidden = pictureOf(await state(window, 'the picture hidden', (snapshot) => pictureOf(snapshot)?.hidden === true));
  assert.equal(hidden.thumbnail, undefined);
  assert.deepEqual([hidden.width, hidden.height], [1, 1]);
  await until(() => hiddenFlag() === '1', 'the hidden picture to be saved');
  // Its bytes are still the chat's, for Show, Copy Image and Save Image….
  assert.equal((await rpc('toolImage', { id: ids.picture }, window)).image, 'data:image/png;base64,' + picture);
  await rpc('setImageHidden', { id: ids.picture, hidden: false }, window);
  const again = pictureOf(await state(window, 'the picture shown again', (snapshot) => pictureOf(snapshot)?.hidden === false));
  assert.ok(again.thumbnail.startsWith('data:image/jpeg;base64,'));
  await until(() => hiddenFlag() === '0', 'the picture to be saved as shown');
  // It needs an image of this chat and a choice: anything else does nothing, or is refused.
  await rpc('setImageHidden', { id: randomUUID(), hidden: true }, window);
  await assert.rejects(rpc('setImageHidden', { id: ids.picture }, window));
  await assert.rejects(rpc('setImageHidden', { id: ids.picture, hidden: 'yes' }, window));
  assert.equal(hiddenFlag(), '0');

  assert.equal(skill.kind, 'use_skill');
  assert.equal(skill.target, skillName);
  assert.equal(skill.images, undefined);
  assert.equal(saved.skills.rows[0].used, true, 'a saved chat says which skills it used');
  assert.equal(saved.skills.rows[0].detail, 'Used in this chat · ' + skillPurpose);
  await rpc('newChat', {}, window);
  await state(window, 'a new chat', (snapshot) => snapshot.loaded && snapshot.chatID !== ids.chat);
}

/**
 * A generated video in its tool row: its size and length in the snapshot and none of its
 * bytes, the bytes by id for this window's chat only, and hiding it.
 */
async function verifyVideoRows({ rpc, state, window, dataDir, work }) {
  const bytes = kiteBytes();
  const base64 = bytes.toString('base64');
  const ids = seedVideoChat(dataDir, work, bytes);
  const other = seedVideoChat(dataDir, work, bytes, 'Another video fixture');
  await rpc('selectChat', { id: ids.chat }, window);
  const saved = await state(
    window,
    'the saved video chat',
    (snapshot) => snapshot.chatID === ids.chat && snapshot.messages.length === 3
  );
  const [made] = saved.messages[1].calls;
  assert.equal(made.name, 'generate_video');
  assert.equal(made.kind, 'generate_video');
  assert.equal(made.target, 'A red kite over a beach');
  assert.equal(made.state, 'succeeded');
  assert.equal(made.status, 'Done');
  assert.equal(made.images, undefined);
  assert.equal(made.videoProgress, undefined, 'a finished call has no progress');
  assert.equal(made.videos.length, 1);
  const shown = made.videos[0];
  assert.equal(shown.id, ids.video);
  assert.equal(shown.label, 'Generated video');
  // Its size and length are read from the MP4 itself.
  assert.deepEqual([shown.width, shown.height], [kite.width, kite.height]);
  assert.ok(Math.abs(shown.seconds - kite.seconds) < 0.01, 'the video is ' + shown.seconds + ' s long');
  assert.notEqual(shown.hidden, true);
  // None of the video is in the snapshot, not even a frame of it: it is asked for, once, by id.
  for (const key of Object.keys(shown))
    assert.ok(['id', 'label', 'width', 'height', 'seconds', 'hidden'].includes(key), 'a video’s row carries ' + key);
  const whole = JSON.stringify(saved);
  assert.ok(!whole.includes(base64.slice(0, 96)), 'the snapshot carries the video’s bytes');
  assert.ok(!/data:video|data:image\/(png|jpeg)/.test(JSON.stringify(made)), 'the row carries a picture or a video');
  const full = await rpc('toolVideo', { id: ids.video }, window);
  assert.equal(full.id, ids.video);
  assert.equal(full.label, shown.label);
  assert.equal(full.video, 'data:video/mp4;base64,' + base64, 'the MP4 as it was kept, whole');
  assert.deepEqual([full.width, full.height], [kite.width, kite.height]);
  assert.ok(Math.abs(full.seconds - kite.seconds) < 0.01);
  // Only a video of this window's chat: another chat's, any other identifier, or none is refused.
  await assert.rejects(rpc('toolVideo', { id: other.video }, window), 'another chat’s video');
  await assert.rejects(rpc('toolVideo', { id: randomUUID() }, window));
  await assert.rejects(rpc('toolVideo', {}, window));
  await assert.rejects(rpc('toolVideo', { id: 'not-an-id' }, window));
  // A video is not an image: the picture's commands find nothing.
  await assert.rejects(rpc('toolImage', { id: ids.video }, window));
  // Saving needs a video of this chat: any other identifier does nothing. (The real one
  // would open the save panel, which is the user's.)
  await rpc('saveVideo', { id: randomUUID() }, window);
  await rpc('saveVideo', { id: other.video }, window);

  // Hiding the video: its row says so, and the choice is saved with the video, in its own
  // row of the database. Its bytes are still the chat's, for Show and Save Video….
  const videoOf = (snapshot) => snapshot.messages[1]?.calls[0]?.videos?.[0];
  assert.equal(videoHidden(dataDir, ids.video), '0');
  await rpc('setImageHidden', { id: ids.video, hidden: true }, window);
  const hidden = videoOf(await state(window, 'the video hidden', (snapshot) => videoOf(snapshot)?.hidden === true));
  assert.deepEqual([hidden.width, hidden.height], [kite.width, kite.height]);
  await until(() => videoHidden(dataDir, ids.video) === '1', 'the hidden video to be saved');
  assert.equal((await rpc('toolVideo', { id: ids.video }, window)).video, 'data:video/mp4;base64,' + base64);
  await rpc('setImageHidden', { id: ids.video, hidden: false }, window);
  await state(window, 'the video shown again', (snapshot) => videoOf(snapshot) && !videoOf(snapshot).hidden);
  await until(() => videoHidden(dataDir, ids.video) === '0', 'the video to be saved as shown');
  // It needs a video of this chat and a choice: anything else does nothing, or is refused.
  await rpc('setImageHidden', { id: other.video, hidden: true }, window);
  await rpc('setImageHidden', { id: randomUUID(), hidden: true }, window);
  await assert.rejects(rpc('setImageHidden', { id: ids.video }, window));
  await assert.rejects(rpc('setImageHidden', { id: ids.video, hidden: 'yes' }, window));
  assert.equal(videoHidden(dataDir, ids.video), '0');
  assert.equal(videoHidden(dataDir, other.video), '0', 'another chat’s video is not this window’s to hide');

  // The other chat answers for its own video once it is the window's.
  await rpc('selectChat', { id: other.chat }, window);
  await state(window, 'the other video chat', (snapshot) => snapshot.chatID === other.chat && snapshot.messages.length === 3);
  assert.equal((await rpc('toolVideo', { id: other.video }, window)).video, 'data:video/mp4;base64,' + base64);
  await assert.rejects(rpc('toolVideo', { id: ids.video }, window), 'the first chat’s video, from the other chat');
  await rpc('newChat', {}, window);
  await state(window, 'a new chat', (snapshot) => snapshot.loaded && ![ids.chat, other.chat].includes(snapshot.chatID));
}

/** The chat's generation settings, as the popover shows and changes them. */
async function verifyChatSettings({ rpc, state, window }) {
  let closed = await state(window, 'a chat with no settings of its own', (snapshot) => !snapshot.hasChatSettings);
  assert.equal(closed.chatSettingsOpen, false);
  assert.equal(closed.chatSettings, undefined, 'the panel is not in the snapshot while it is closed');
  const opened = await rpc('chatSettings', { open: true }, window);
  assert.deepEqual(
    opened.settings.map((row) => row.id),
    ['maxTokens', 'temperature', 'topP', 'repetitionPenalty', 'contextWindow', 'seed']
  );
  assert.equal(opened.canResetAll, false);
  assert.equal(opened.systemPrompt.text, '');
  assert.equal(opened.systemPrompt.placeholder, 'No system prompt');
  const setting = (snapshot, id) => snapshot.chatSettings?.settings.find((row) => row.id === id);
  let panel = await state(window, 'the settings panel', (snapshot) => snapshot.chatSettingsOpen);
  assert.equal(setting(panel, 'temperature').overridden, false);
  assert.equal(setting(panel, 'seed').on, false);
  assert.equal(setting(panel, 'seed').valueLabel, 'Random');

  await rpc('setChatSetting', { setting: 'temperature', value: 0.3 }, window);
  panel = await state(window, 'a temperature of its own', (snapshot) => setting(snapshot, 'temperature')?.overridden);
  assert.equal(setting(panel, 'temperature').value, 0.3);
  assert.equal(setting(panel, 'temperature').sourceLabel, 'This chat');
  assert.equal(panel.hasChatSettings, true);
  assert.equal(panel.chatSettings.canResetAll, true);
  // A whole number is a number too, and stays in range.
  await rpc('setChatSetting', { setting: 'temperature', value: 9 }, window);
  await state(window, 'a temperature kept in range', (snapshot) => setting(snapshot, 'temperature')?.value === 2);
  await rpc('setChatSetting', { setting: 'seed', on: true }, window);
  panel = await state(window, 'a fixed seed', (snapshot) => setting(snapshot, 'seed')?.on);
  assert.equal(setting(panel, 'seed').value, '42');
  await rpc('setChatSetting', { setting: 'seed', value: '18446744073709551615' }, window);
  await state(
    window,
    'a seed too large for a JavaScript number',
    (snapshot) => setting(snapshot, 'seed')?.value === '18446744073709551615'
  );
  await rpc('setChatSetting', { setting: 'maxTokens', on: true }, window);
  await rpc('setChatSetting', { setting: 'maxTokens', value: 512 }, window);
  await state(window, 'a response limit', (snapshot) => setting(snapshot, 'maxTokens')?.valueLabel === '512');
  await rpc('setChatSetting', { setting: 'maxTokens', reset: true }, window);
  await state(window, 'the inherited response limit', (snapshot) => setting(snapshot, 'maxTokens')?.overridden === false);
  await assert.rejects(rpc('setChatSetting', { setting: 'topK', value: 4 }, window));
  await assert.rejects(rpc('setChatSetting', { setting: 'temperature', value: true }, window));

  await rpc('setSystemPrompt', { text: 'Answer in one line.' }, window);
  panel = await state(window, 'a system prompt of its own', (snapshot) => snapshot.chatSettings?.systemPrompt.overridden);
  assert.equal(panel.chatSettings.systemPrompt.status, 'Used in this chat only.');
  await rpc('setSystemPrompt', { off: true }, window);
  await state(window, 'no system prompt in this chat', (snapshot) => snapshot.chatSettings?.systemPrompt.off);
  await rpc('resetChatSettings', {}, window);
  panel = await state(window, 'every setting inherited again', (snapshot) => !snapshot.hasChatSettings);
  assert.equal(panel.chatSettings.canResetAll, false);
  assert.equal(panel.chatSettings.systemPrompt.text, '');
  await rpc('chatSettings', { open: false }, window);
  closed = await state(window, 'the closed panel', (snapshot) => !snapshot.chatSettingsOpen);
  assert.equal(closed.chatSettings, undefined);
}

/** Runs in the packaged test app's first launch, after the other checks. */
async function verifyParity({ rpc: request, win, createWindow, root, dataDir }) {
  const { rpc, state } = checks(request);
  const { window, chosen } = await verifyLastModel({ rpc, state, win, createWindow });
  try {
    await verifyChatSettings({ rpc, state, window });
    await verifyImageTool({ rpc, state, win, window });
    const work = await verifySkills({ rpc, state, window, createWindow, root, dataDir });
    await verifyToolRows({ rpc, state, window, dataDir, work });
    await verifyVideoRows({ rpc, state, window, dataDir, work });
  } finally {
    await close(window);
  }
  // For the relaunch: the model that was selected, a value of the test's own that shows
  // whether this Mac kept any preference at all, and the image tool turned off, as
  // Settings > Agent saves it.
  const canary = randomUUID();
  systemPreferences.setUserDefault(canaryKey, 'string', canary);
  const turnsImageToolOff = !process.env.LOCALAGENT_ELECTRON_AGENT_MODEL;
  if (turnsImageToolOff) systemPreferences.setUserDefault('disabledTools', 'array', ['generate_image']);
  fs.writeFileSync(notesFile, JSON.stringify({ model: chosen.id, canary, turnsImageToolOff }));
  process.stdout.write(
    'Skills, the image tool, tool rows with a picture and a video, chat settings and the last model passed through the bridge.\n'
  );
}

/** Runs in the packaged test app's second launch, before anything else is opened. */
async function verifyParityRelaunch({ rpc: request, createWindow, dataDir }) {
  const { rpc, state } = checks(request);
  const notes = JSON.parse(fs.readFileSync(notesFile, 'utf8'));
  assert.ok(fs.statSync(path.join(dataDir, 'skills', skillName)).isDirectory(), 'a skill outlives a relaunch');
  if (systemPreferences.getUserDefault(canaryKey, 'string') !== notes.canary) {
    // Nothing of the app's is at fault when the test's own value is gone too: the Mac's
    // preferences service (cfprefsd) did not keep it. That happens in a shell that may
    // not write to the user's Library, and when the service itself is refusing writes
    // from every app. `defaults write com.example.probe key value` shows which: it
    // prints "Could not write domain" when nothing can be saved.
    process.stdout.write(
      'SKIPPED: the default mode, last model and image tool setting after a relaunch. This Mac kept no ' +
        'preference of the test app, not even the test’s own value, so preferences are not being ' +
        'saved here at all. See the comment in electron/tests/parity.cjs.\n'
    );
    return;
  }
  const window = await createWindow({});
  try {
    const restored = await state(
      window,
      'the models after a relaunch',
      (snapshot) => snapshot.loaded && snapshot.models.some((model) => model.available)
    );
    if (!realModels) assert.equal(restored.selectedModel, notes.model, 'a new chat starts on the last model');
    else assert.ok(restored.selectedModel, 'a new chat starts on the last model');
    assert.equal(restored.sessionType, 'agent', 'a new chat starts in the mode chosen before relaunch');
    if (notes.turnsImageToolOff && !realModels) {
      assert.equal(restored.imageTool.installed, true);
      assert.equal(restored.imageTool.enabled, false, 'the image tool stays off');
      assert.equal(restored.imageTool.offered, false);
      assert.ok(!(await rpc('offeredTools', {}, window)).includes('generate_image'));
    }
  } finally {
    await close(window);
  }
  process.stdout.write('The default mode, last model and image tool setting passed after a relaunch.\n');
}

module.exports = { verifyParity, verifyParityRelaunch, writeImageModel, seedVideoChat, kite, kiteBytes };
