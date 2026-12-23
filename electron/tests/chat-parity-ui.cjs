'use strict';

// What the chat window itself draws (first written for parity with the former SwiftUI
// edition), checked in the packaged app's real window by its stable test ids: skills, the inspector, this chat's
// generation settings, a generated image and a generated video. tests/parity.cjs checks
// the same things through the bridge alone; this file checks that the window shows and
// works them.
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs');
const path = require('node:path');
const zlib = require('node:zlib');
const { at, one, has, click, openMenu, setText, pressEscape } = require('./page.cjs');
const { seedVideoChat, kite, kiteBytes } = require('./parity.cjs');

const skillName = 'window-check';
const skillPurpose = 'Checks that the chat window lists a skill written into the folder.';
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

// A picture of a size worth drawing, standing in for one the image tool made: a PNG of
// plain colour bands, written here so that no file has to be shipped with the tests.
function png(width, height) {
  const table = Array.from({ length: 256 }, (_, index) => {
    let value = index;
    for (let bit = 0; bit < 8; bit++) value = value & 1 ? 0xedb88320 ^ (value >>> 1) : value >>> 1;
    return value >>> 0;
  });
  const chunk = (type, data) => {
    const body = Buffer.concat([Buffer.from(type, 'ascii'), data]);
    let crc = 0xffffffff;
    for (const byte of body) crc = table[(crc ^ byte) & 0xff] ^ (crc >>> 8);
    const frame = Buffer.alloc(8 + body.length);
    frame.writeUInt32BE(data.length, 0);
    body.copy(frame, 4);
    frame.writeUInt32BE((crc ^ 0xffffffff) >>> 0, 4 + body.length);
    return frame;
  };
  const stride = width * 3 + 1;
  const raw = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++)
    for (let x = 0; x < width; x++) raw.set(y < height / 2 ? [58, 110, 210] : [226, 196, 140], y * stride + 1 + x * 3);
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0);
  header.writeUInt32BE(height, 4);
  header.set([8, 2, 0, 0, 0], 8);
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', header),
    chunk('IDAT', zlib.deflateSync(raw)),
    chunk('IEND', Buffer.alloc(0)),
  ]);
}

const picture = { width: 256, height: 128 };

// A saved agent chat whose one turn made an image, as the tool loop stores it: the call
// with the assistant's message, its result in a tool message, the picture as that
// message's attachment.
function seedImageChat(dataDir, folder, bytes) {
  const ids = Object.fromEntries(
    ['chat', 'user', 'calls', 'result', 'answer', 'picture'].map((name) => [name, randomUUID().toUpperCase()])
  );
  const blob = (uuid) => "X'" + uuid.replaceAll('-', '') + "'";
  const text = (value) => "CAST(X'" + Buffer.from(value).toString('hex') + "' AS TEXT)";
  const calls = JSON.stringify([
    { arguments: { prompt: { string: 'Two bands of colour' } }, id: 'call-1', name: 'generate_image' },
  ]);
  const result = JSON.stringify({
    call_id: 'call-1',
    content: 'One image was made.',
    duration_ms: 1500,
    is_error: false,
    tool_name: 'generate_image',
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
    'VALUES(' +
      [blob(ids.chat), "'Window image fixture'", 1, 2, "'agent'", "''", "'{}'", text(folder)].join(',') +
      ');',
    'INSERT INTO messages(id,chat_id,seq,role,content,thinking,status,created_at,tool_calls_json,tool_result_json) VALUES',
    [
      message(ids.user, 0, 'user', 'Draw two bands'),
      message(ids.calls, 1, 'assistant', '', calls),
      message(ids.result, 2, 'tool', '', undefined, result),
      message(ids.answer, 3, 'assistant', 'Here they are.'),
    ].join(',\n') + ';',
    'INSERT INTO message_attachments(id,message_id,seq,kind,file_name,text,data,media_type,byte_count)',
    'VALUES(' +
      [
        blob(ids.picture),
        blob(ids.result),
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
  execFileSync('/usr/bin/sqlite3', ['-bail', '-cmd', '.timeout 5000', path.join(dataDir, 'localagent.sqlite')], {
    input: sql,
  });
  return ids;
}

/**
 * A generated video in its tool row: a box of its size, then the video, played from an
 * object URL the page made of the bytes the app sent it, and from nothing else. Nothing is
 * asked of the session and nothing is refused by the policy on its way.
 */
async function verifyVideoRow({ dom, rpc, state, shown, text, dataDir, work, blockedRequests, violations }) {
  const blockedBefore = blockedRequests();
  const violationsBefore = violations();
  const bytes = kiteBytes();
  const ids = seedVideoChat(dataDir, work, bytes, 'Window video fixture');
  await rpc('selectChat', { id: ids.chat });
  const saved = await state('the saved video chat', (snapshot) => snapshot.chatID === ids.chat && snapshot.messages.length > 0);
  const made = saved.messages.flatMap((message) => message.calls).find((item) => item.kind === 'generate_video');
  assert.equal(made.videos[0].id, ids.video);
  const row = at('tool-call', '[data-kind="generate_video"]');
  const box = at('tool-video', `[data-id="${ids.video}"]`);
  const player = box + ' ' + at('tool-video-player');
  await shown(has(player), 'the video in its tool row');
  assert.equal(await dom(one(row) + '.dataset.state'), 'succeeded');
  const source = await dom(one(player) + '.getAttribute("src")');
  assert.match(source, /^blob:localagent:\/\/app\/[0-9a-f-]{36}$/, 'the video plays from an object URL of the page’s own');
  await shown(one(player) + '.readyState >= 1', 'the video to be read');
  assert.equal(await dom(one(player) + '.error'), null);
  assert.deepEqual(
    await dom(`[${one(player)}.videoWidth, ${one(player)}.videoHeight]`),
    [kite.width, kite.height]
  );
  assert.ok(Math.abs((await dom(one(player) + '.duration')) - kite.seconds) < 0.05);
  // It waits for the user: it is not playing, and does not start by itself.
  assert.equal(await dom(one(player) + '.paused'), true);
  assert.equal(await dom(one(player) + '.autoplay'), false);
  assert.equal(await dom(one(player) + '.controls'), true);
  // Half its pixel size on a Retina screen.
  assert.equal(await dom(`Math.round(${one(box)}.getBoundingClientRect().width)`), kite.width / 2);
  assert.equal(await dom(`Math.round(${one(box)}.getBoundingClientRect().height)`), kite.height / 2);
  // No video in the page has any other source, and nothing was asked of the session.
  assert.equal(
    await dom(`[...document.querySelectorAll('video')].filter((video) => !/^blob:localagent:\\/\\/app\\//.test(video.src)).length`),
    0
  );
  assert.equal(blockedRequests(), blockedBefore, 'playing the video asked the session for something');
  assert.equal(violations(), violationsBefore, 'playing the video broke the content security policy');
  // Played, the video is in memory and in the chat's own database, and in no other file:
  // the page's session keeps no cache, and pages no Blob to disk. An anonymous chat's video
  // is in no file at all.
  const slice = bytes.subarray(bytes.length >> 1, (bytes.length >> 1) + 48);
  const copies = fs
    .readdirSync(dataDir, { recursive: true, withFileTypes: true })
    .filter((file) => file.isFile() && !file.name.startsWith('localagent.sqlite'))
    .map((file) => path.join(file.parentPath, file.name))
    .filter((file) => fs.readFileSync(file).includes(slice));
  assert.deepEqual(copies, [], 'the video was written to a file');

  // The menu on it saves it or hides it. Neither is chosen here: the save panel is the user's.
  await dom(`${one(box)}.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true, button: 2, clientX: 300, clientY: 300 }))`);
  await shown(has(at('tool-video-menu')), 'the menu on the video');
  assert.equal(await dom(text(at('tool-video-save'))), 'Save Video…');
  assert.equal(await dom(text(at('tool-video-visibility'))), 'Hide Video');
  assert.equal(await dom(`document.querySelectorAll(${JSON.stringify(at('tool-video-menu') + ' [role="menuitem"]')}).length`), 2);
  await dom(pressEscape);
  await shown('!' + has(at('tool-video-menu')), 'Escape to close the video’s menu');

  // The eye on the row's header hides it: a gray box of the same size, and no video at all.
  // Shown again, it plays from the same object URL: its bytes were not asked for again.
  const eye = row + ' ' + at('tool-call-visibility');
  assert.equal(await dom(one(eye) + '.getAttribute("aria-label")'), 'Hide Video');
  await dom(click(eye));
  const hidden = at('tool-video-hidden', `[data-id="${ids.video}"]`);
  await shown(has(hidden), 'a gray box in place of the hidden video');
  assert.equal(await dom(text(hidden)), 'Video hidden');
  assert.equal(await dom(`Math.round(${one(hidden)}.getBoundingClientRect().width)`), kite.width / 2);
  assert.equal(await dom(`Math.round(${one(hidden)}.getBoundingClientRect().height)`), kite.height / 2);
  assert.equal(await dom(one(row) + '.querySelectorAll("video").length'), 0);
  assert.equal(await dom(one(eye) + '.getAttribute("aria-label")'), 'Show Video');
  await dom(click(eye));
  await shown(has(player), 'the video shown again');
  assert.equal(await dom(one(player) + '.getAttribute("src")'), source);
  assert.equal(await dom(one(eye) + '.getAttribute("aria-label")'), 'Hide Video');

  // Another chat: the object URL is let go. A player given it now finds nothing to play.
  await rpc('newChat');
  await state('a new chat', (snapshot) => snapshot.loaded && snapshot.chatID !== ids.chat);
  await shown('!' + has(box), 'the video to leave the window');
  const revoked = await dom(`new Promise((resolve) => {
    const probe = document.createElement('video');
    probe.addEventListener('error', () => resolve(probe.error ? probe.error.code : -1));
    probe.addEventListener('loadedmetadata', () => resolve('played'));
    setTimeout(() => resolve('nothing'), 5000);
    probe.src = ${JSON.stringify(source)};
  })`);
  assert.equal(typeof revoked, 'number', 'the object URL of a video the window let go: ' + revoked);
  assert.equal(blockedRequests(), blockedBefore, 'the revoked object URL was asked of the session');
  assert.equal(violations(), violationsBefore, 'the video broke the content security policy');
}

/** Runs in the packaged test app's first launch, in a window of its own. */
async function verifyChatParityUI({ rpc: request, createWindow, root, dataDir, blockedRequests, violations }) {
  const window = await createWindow({});
  const dom = (code) => window.webContents.executeJavaScript(code);
  const rpc = (command, args = {}) => request(command, args, window);
  const state = (description, accept) =>
    until(async () => {
      const snapshot = await rpc('snapshot');
      return accept(snapshot) && snapshot;
    }, description);
  const shown = (expression, description) => until(() => dom('Boolean(' + expression + ')'), description);
  const text = (selector) => one(selector) + '?.textContent';
  const refused = (command, args = {}) =>
    dom(`window.localAgent.request(${JSON.stringify(command)}, ${JSON.stringify(args)}).then(() => false, () => true)`);
  const skillFolder = path.join(dataDir, 'skills', skillName);
  const work = fs.mkdtempSync(path.join(root, 'window-work-'));
  try {
    await shown(has(at('composer-draft')), 'the chat window');
    await state('the chat', (snapshot) => snapshot.loaded);

    // An agent chat in a folder, and a skill written into the skills folder as a person
    // or a coding agent would add one.
    await rpc('sessionType', { type: 'agent' });
    await rpc('setWorkingFolder', { path: work });
    fs.mkdirSync(skillFolder, { recursive: true });
    fs.writeFileSync(
      path.join(skillFolder, 'SKILL.md'),
      ['---', 'name: ' + skillName, 'description: ' + skillPurpose, '---', '', '# Window check', ''].join('\n')
    );
    const offered = await state('the skill written into the folder', (snapshot) =>
      snapshot.skills?.rows.some((row) => row.name === skillName)
    );
    const chatID = offered.chatID;

    // The composer's Tools menu lists them, and leads to Settings.
    await shown(has(at('tools-trigger')), 'the tools menu');
    await dom(openMenu(at('tools-trigger')));
    const option = at('tools-menu') + ' ' + at('skill-option', `[data-id="${skillName}"]`);
    await shown(has(option), 'the skill in the tools menu');
    const row = await dom(text(option));
    assert.ok(row.includes(skillName) && row.includes(skillPurpose), 'the menu row names the skill and what it is for');
    assert.equal(await dom(one(option) + '.dataset.used'), 'false');
    assert.equal(await dom(text(at('tools-menu') + ' ' + at('skills-settings'))), 'Skills…');
    await dom(pressEscape);
    await shown('!' + has(at('tools-menu')), 'Escape to close the tools menu');

    // Where the agent works and whether it asks first are beside it.
    assert.equal(await dom(text(at('session-folder-name'))), path.basename(work));
    assert.equal(await dom(text(at('permission-trigger'))), 'Ask First');

    // What a chat window may ask for: its own panels, and never a folder for the tools.
    assert.equal(await refused('skillSettings', { name: skillName, expectedChatID: chatID }), false);
    for (const command of ['setWorkingFolder', 'offeredTools', 'aux.inspector', 'aux.chatSettings'])
      assert.equal(await refused(command, { path: '/tmp', expectedChatID: chatID }), true, command);

    // The inspector is the window's own pane: the files this chat changed. While there are
    // none it has no button, and View > Show or Hide Inspector (Option-Command-I), which
    // reaches the window as a command, opens it all the same.
    assert.equal(await dom(one(at('inspector')) + '.hidden'), true);
    assert.equal(await dom(has(at('inspector-button'))), false, 'no file has changed');
    window.webContents.send('localagent:command', 'toggleInspector');
    await state('the menu command to show the inspector', (snapshot) => snapshot.inspectorOpen);
    await shown(`!${one(at('inspector'))}.hidden && ${has(at('inspector-files'))}`, 'the inspector in the window');
    assert.equal(await dom(text(at('inspector-files-empty'))), offered.inspector.changedEmpty);
    // Its contents are text in this document, not a native view laid over an empty box.
    assert.ok((await dom(one(at('inspector')) + '.getBoundingClientRect().width')) >= 200);
    assert.ok((await dom(one(at('inspector')) + '.innerText.length')) > 40);
    window.webContents.send('localagent:command', 'toggleInspector');
    await state('the menu command to hide the inspector', (snapshot) => !snapshot.inspectorOpen);
    await shown(one(at('inspector')) + '.hidden', 'the inspector to be hidden');
    window.webContents.send('localagent:command', 'toggleInspector');
    await state('the menu command to show the inspector again', (snapshot) => snapshot.inspectorOpen);
    // An open pane has its button, whatever is in it.
    await shown(has(at('inspector-button')), 'the inspector’s button');
    assert.equal(await dom(one(at('inspector-button')) + '.getAttribute("aria-pressed")'), 'true');

    // No native overlay remains: the app no longer has the requests that placed one, and
    // a rectangle offered for an inspector is ignored.
    await assert.rejects(rpc('aux.inspector'));
    await assert.rejects(rpc('aux.chatSettings', { x: 50, y: 30, width: 30, height: 25 }));
    assert.deepEqual(await rpc('aux.pages', { pages: [], inspector: { x: 0, y: 0, width: 260, height: 400 } }), {
      heights: {},
      failed: [],
    });
    await dom(click(at('inspector-button')));
    await state('the toolbar button to hide the inspector', (snapshot) => !snapshot.inspectorOpen);
    await shown('!' + has(at('inspector-button')), 'the button to go with the pane');

    // This chat's generation settings open from the toolbar, in the window.
    const setting = (snapshot, id) => snapshot.chatSettings?.settings.find((item) => item.id === id);
    const control = (id, part) => at('chat-setting', `[data-id="${id}"] `) + at(part);
    assert.equal((await rpc('snapshot')).chatSettingsOpen, false);
    await dom(click(at('generation-button')));
    await state('the settings panel to open', (snapshot) => snapshot.chatSettingsOpen);
    await shown(has(at('chat-settings') + ' ' + at('chat-setting')), 'the settings panel in the window');
    assert.equal(await dom(`document.querySelectorAll(${JSON.stringify(at('chat-setting'))}).length`), 6);
    // A number that is not set is an empty field, which says what that means.
    assert.equal(await dom(one(control('seed', 'setting-field')) + '.value'), '');
    assert.equal(await dom(one(control('seed', 'setting-field')) + '.placeholder'), 'Random');

    // A number field, a slider and the prompt each reach the app.
    await dom(setText(control('seed', 'setting-field'), '18446744073709551615'));
    await state('a seed wider than a number', (snapshot) => setting(snapshot, 'seed')?.value === '18446744073709551615');
    const thumb = one(at('chat-setting', '[data-id="temperature"] [role="slider"]'));
    const before = (await state('the temperature', (snapshot) => setting(snapshot, 'temperature'))).chatSettings;
    const start = before.settings.find((item) => item.id === 'temperature').value;
    await dom(`{ const thumb = ${thumb}; thumb.focus();
      thumb.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowRight', bubbles: true })); }`);
    const moved = await state('a temperature of this chat’s own', (snapshot) => setting(snapshot, 'temperature')?.overridden);
    assert.equal(setting(moved, 'temperature').value, Math.round((start + 0.01) * 100) / 100);
    assert.equal(setting(moved, 'temperature').sourceLabel, 'This chat');
    await shown(
      `${text(control('temperature', 'setting-source'))} === 'This chat' && ${text(control('temperature', 'setting-value'))} === ${JSON.stringify(setting(moved, 'temperature').valueLabel)}`,
      'the panel to show what the app now holds'
    );
    await dom(setText(at('system-prompt-text'), 'Answer in one line.'));
    const prompted = await state(
      'a system prompt of this chat’s own',
      (snapshot) => snapshot.chatSettings?.systemPrompt.text === 'Answer in one line.'
    );
    assert.equal(prompted.hasChatSettings, true);
    await shown(`${text(at('system-prompt-status'))} === ${JSON.stringify(prompted.chatSettings.systemPrompt.status)}`, 'the prompt’s status');
    assert.equal(await dom(one(at('generation-button')) + '.dataset.overridden'), 'true');

    // Reset All, then Escape: everything inherits again and the panel is closed.
    // A real click moves the keyboard to the button first: the prompt field is then no
    // longer the user's, and shows what the app holds.
    await dom(one(at('chat-settings-reset-all')) + '.focus()');
    await dom(click(at('chat-settings-reset-all')));
    await state('every setting inherited again', (snapshot) => !snapshot.hasChatSettings && snapshot.chatSettingsOpen);
    await shown(`${one(at('system-prompt-text'))}.value === ''`, 'the prompt field to be empty again');
    // Focusing the button showed its tooltip, and the click closed it. A closing tooltip
    // stays until it has faded, and until then it takes Escape for itself: wait, as a
    // person would, before pressing it.
    await shown('!' + has('[role="tooltip"]'), 'the button’s tooltip to fade');
    await dom(pressEscape);
    const closed = await state('Escape to close the settings panel', (snapshot) => !snapshot.chatSettingsOpen);
    assert.equal(closed.chatSettings, undefined);
    await shown('!' + has(at('chat-settings')), 'the settings panel to leave the window');
    assert.equal(await dom(one(at('generation-button')) + '.dataset.overridden'), undefined);

    // A generated image in its tool row: the small picture at once, then the picture itself.
    const bytes = png(picture.width, picture.height);
    const ids = seedImageChat(dataDir, work, bytes);
    await rpc('selectChat', { id: ids.chat });
    const saved = await state('the saved image chat', (snapshot) => snapshot.chatID === ids.chat && snapshot.messages.length > 0);
    const made = saved.messages.flatMap((message) => message.calls).find((item) => item.kind === 'generate_image');
    assert.equal(made.images[0].id, ids.picture);
    const image = at('tool-image', `[data-id="${ids.picture}"]`);
    await shown(has(image + ' img'), 'the picture in its tool row');
    assert.equal(await dom(one(at('tool-call', '[data-kind="generate_image"]')) + '.dataset.state'), 'succeeded');
    await shown(one(image) + '.dataset.full === "true"', 'the picture itself to replace its stand-in');
    const full = 'data:image/png;base64,' + bytes.toString('base64');
    assert.equal(await dom(one(image + ' img') + '.getAttribute("src")'), full);
    // Half its pixel size on a Retina screen.
    assert.equal(await dom(`Math.round(${one(image)}.getBoundingClientRect().width)`), picture.width / 2);
    assert.equal(await dom(`Math.round(${one(image)}.getBoundingClientRect().height)`), picture.height / 2);
    assert.equal(await dom(`document.querySelectorAll('img[src^="http"], img[src^="file"]').length`), 0);

    // It opens larger, and its menu offers to copy or save it.
    await dom(click(image));
    await shown(has(at('image-viewer-image')), 'the image to open');
    assert.equal(await dom(one(at('image-viewer-image')) + '.getAttribute("src")'), full);
    await shown(one(at('image-viewer-image')) + '.naturalWidth === ' + picture.width, 'the opened image to be decoded');
    assert.ok((await dom(text(at('image-viewer')))).includes(picture.width + ' × ' + picture.height));
    assert.ok(await dom(has(at('image-viewer-copy')) + ' && ' + has(at('image-viewer-save'))));
    await dom(click(at('image-viewer-close')));
    await shown('!' + has(at('image-viewer')), 'the opened image to close');
    await dom(`${one(image)}.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true, button: 2, clientX: 300, clientY: 300 }))`);
    await shown(has(at('tool-image-menu')), 'the menu on the picture');
    assert.equal(await dom(text(at('tool-image-copy'))), 'Copy Image');
    assert.equal(await dom(text(at('tool-image-save'))), 'Save Image…');
    assert.equal(await dom(text(at('tool-image-visibility'))), 'Hide Image');
    // Neither is chosen here: the pasteboard and the save panel are the user's.
    await dom(pressEscape);
    await shown('!' + has(at('tool-image-menu')), 'Escape to close the picture’s menu');

    // The eye on the row's header hides the picture: a gray box of the same size takes its
    // place, and nothing of the picture is drawn. Clicked again, it shows it.
    const eye = at('tool-call-visibility');
    assert.equal(await dom(one(eye) + '.getAttribute("aria-label")'), 'Hide Image');
    await dom(click(eye));
    const box = at('tool-image-hidden', `[data-id="${ids.picture}"]`);
    await shown(has(box), 'a gray box in place of the hidden picture');
    assert.equal(await dom(text(box)), 'Image hidden');
    assert.equal(await dom(`Math.round(${one(box)}.getBoundingClientRect().width)`), picture.width / 2);
    assert.equal(await dom(`Math.round(${one(box)}.getBoundingClientRect().height)`), picture.height / 2);
    const imageRow = one(at('tool-call', '[data-kind="generate_image"]'));
    assert.equal(await dom(imageRow + '.querySelectorAll("img").length'), 0);
    assert.equal(await dom(one(eye) + '.getAttribute("aria-label")'), 'Show Image');
    await dom(click(eye));
    await shown(has(image + ' img'), 'the picture shown again');
    assert.equal(await dom(one(eye) + '.getAttribute("aria-label")'), 'Hide Image');
    await rpc('newChat');
    await state('a new chat', (snapshot) => snapshot.loaded && snapshot.chatID !== ids.chat);

    await verifyVideoRow({ dom, rpc, state, shown, text, dataDir, work, blockedRequests, violations });
  } finally {
    fs.rmSync(skillFolder, { recursive: true, force: true });
    if (!window.isDestroyed()) {
      const closed = once(window, 'closed');
      window.close();
      await closed;
    }
  }
  process.stdout.write(
    'Skills, the inspector, the chat’s settings, a generated image and a generated video passed in the chat window.\n'
  );
}

module.exports = { verifyChatParityUI };
