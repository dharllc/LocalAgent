'use strict';

const { Menu } = require('electron');
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const { at, one, has, click, openMenu } = require('./page.cjs');

async function until(read, description, timeout = 12000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const value = await read();
    if (value) return value;
    await delay(35);
  }
  throw new Error('Timed out waiting for ' + description);
}

function menuItem(label, items = Menu.getApplicationMenu().items) {
  for (const item of items) {
    if (item.label === label) return item;
    const found = item.submenu && menuItem(label, item.submenu.items);
    if (found) return found;
  }
}

// Two saved chats, made up for this test. The one whose trace is taken has a file, a
// picture, the model's thinking, a tool call and its result, and an answer with something
// that looks like a key in it, which the trace keeps as it is. The other is what the window
// shows meanwhile: nothing of it may reach the trace.
function seedChats(dataDir, folder) {
  const ids = Object.fromEntries(
    ['traced', 'question', 'calls', 'result', 'answer', 'notes', 'picture', 'other', 'otherQuestion'].map((name) => [
      name,
      randomUUID().toUpperCase(),
    ])
  );
  const blob = (uuid) => "X'" + uuid.replaceAll('-', '') + "'";
  const text = (value) => "CAST(X'" + Buffer.from(value).toString('hex') + "' AS TEXT)";
  // Made of parts, so that no whole key is written in this file.
  const key = ['sk', 'synthetic', 'A1b2C3d4E5f6G7h8I9j0'].join('-');
  const otherMarker = 'synthetic-other-chat-' + randomUUID();
  const thinking = 'Synthetic thinking that the trace keeps';
  const calls = JSON.stringify([{ arguments: { path: { string: 'notes.txt' } }, id: 'call-1', name: 'read_file' }]);
  const result = JSON.stringify({
    call_id: 'call-1',
    content: 'Synthetic notes',
    duration_ms: 12,
    is_error: false,
    tool_name: 'read_file',
    was_denied: false,
  });
  const message = (id, chat, seq, role, content, { thinking: thought = '', toolCalls, toolResult } = {}) =>
    '(' +
    [
      blob(id),
      blob(chat),
      seq,
      "'" + role + "'",
      text(content),
      text(thought),
      "'complete'",
      1797000000 + seq,
      toolCalls ? text(toolCalls) : 'NULL',
      toolResult ? text(toolResult) : 'NULL',
    ].join(',') +
    ')';
  const chat = (id, title, type) =>
    '(' + [blob(id), text(title), 1797000000, 1797000100, "'" + type + "'", "''", "'{}'", text(folder)].join(',') + ')';
  const sql = [
    'BEGIN IMMEDIATE;',
    'INSERT INTO chats(id,title,created_at,updated_at,session_type,system_prompt,settings_json,working_dir) VALUES',
    chat(ids.traced, 'Synthetic trace fixture', 'agent') + ',',
    chat(ids.other, 'Synthetic other chat', 'chat') + ';',
    'INSERT INTO messages(id,chat_id,seq,role,content,thinking,status,created_at,tool_calls_json,tool_result_json) VALUES',
    [
      message(ids.question, ids.traced, 0, 'user', 'Synthetic question: what do the notes say?'),
      message(ids.calls, ids.traced, 1, 'assistant', '', { thinking, toolCalls: calls }),
      message(ids.result, ids.traced, 2, 'tool', 'Synthetic notes', { toolResult: result }),
      message(ids.answer, ids.traced, 3, 'assistant', 'They say hello. The key in them is ' + key + '.'),
      message(ids.otherQuestion, ids.other, 0, 'user', otherMarker),
    ].join(',\n') + ';',
    'INSERT INTO message_attachments(id,message_id,seq,kind,file_name,text,data,media_type,byte_count) VALUES',
    '(' + [blob(ids.notes), blob(ids.question), 0, "'text'", "'notes.txt'", "'Synthetic notes'", 'NULL', 'NULL', 15].join(',') + '),',
    '(' +
      [blob(ids.picture), blob(ids.question), 1, "'image'", "'diagram.png'", "''", "X'89504E47'", "'image/png'", 4].join(',') +
      ');',
    'COMMIT;',
  ].join('\n');
  execFileSync('/usr/bin/sqlite3', ['-bail', '-cmd', '.timeout 5000', path.join(dataDir, 'localagent.sqlite')], {
    input: sql,
  });
  return { ids, key, otherMarker, thinking };
}

/**
 * Copy Trace in the packaged app (docs/spec/trace-export.md): the item in a row's menus and
 * in the Chat menu, which copies at once with no question; the trace it copies, raw and
 * whole; and the line that says how it went. The trace is of the chat a row names,
 * whichever chat the window shows. An anonymous window has none. Runs with the real native
 * bridge, over two made-up chats in a disposable data directory. The app copies to a
 * pasteboard of the test's own (`start({ pasteboard })`): nothing is put on the Mac's
 * clipboard, and the Mac's clipboard is never read.
 */
async function verifyTraceExport({ rpc: request, createWindow, root, dataDir, pasteboard }) {
  assert.equal(path.dirname(dataDir), root);
  assert.ok(pasteboard?.startsWith('com.dharllc.LocalAgent.tests.'), 'a pasteboard of the test’s own');
  const folder = fs.mkdtempSync(path.join(root, 'trace-folder-'));
  const { ids, key, otherMarker, thinking } = seedChats(dataDir, folder);
  const helper = require('./surface-helper.node');
  const copied = () => helper.pasteboardText(pasteboard);
  helper.clearPasteboard(pasteboard);

  // The menu bar's own item, of the focused window's chat. There is no Export Trace….
  assert.ok(menuItem('Copy Trace (Unredacted)'), 'Chat > Copy Trace');
  assert.equal(menuItem('Export Trace…'), undefined);

  const win = await createWindow({});
  const rpc = (name, args = {}) => request(name, args, win);
  const dom = (code) => win.webContents.executeJavaScript(code);
  const snapshot = () => rpc('snapshot');
  const line = (prefix, description) =>
    until(async () => {
      const text = await dom(one(at('banner-trace')) + '?.textContent');
      return text?.startsWith(prefix) && text;
    }, description);
  await until(() => dom(has(at('sidebar-search'))), 'a new chat window');
  await rpc('search', { text: 'Synthetic' });
  await until(
    async () => (await snapshot()).groups.flatMap((group) => group.chats).filter((chat) => [ids.traced, ids.other].includes(chat.id)).length === 2,
    'both made-up chats in the sidebar'
  );
  // The window shows the other chat throughout.
  await rpc('selectChat', { id: ids.other });
  await until(async () => (await snapshot()).chatID === ids.other, 'the other chat in the window');
  assert.deepEqual((await snapshot()).trace, { busy: false });
  assert.equal(copied(), null);

  // A row's More menu copies the chat that row names, at once: there is no question.
  const row = at('chat-row', '[data-id="' + ids.traced + '"] ');
  await dom(openMenu(row + at('chat-row-menu')));
  await until(() => dom(has(at('chat-trace-copy'))), 'the row’s menu');
  assert.deepEqual(
    await dom(`[...document.querySelectorAll('[role="menuitem"]')].map((node) => node.textContent)`),
    ['Copy Trace (Unredacted)', 'Delete Chat…']
  );
  await dom(click(at('chat-trace-copy')));
  const said = await line('Copied', 'the line that says the trace was copied');
  assert.ok(said.startsWith('Copied the trace of “Synthetic trace fixture”: 4 messages, '), said);
  assert.equal(await dom(has('[role="dialog"], [role="alertdialog"]')), false, 'no question');

  // The trace on the pasteboard: raw and whole, of the chat named, not of the chat the
  // window shows.
  const written = copied();
  assert.ok(written, 'the trace is on the pasteboard');
  for (const text of [otherMarker, 'Synthetic other chat'])
    assert.ok(!written.includes(text), 'nothing of the other chat');
  assert.ok(written.includes(key), 'the key is as it was saved');
  assert.ok(!written.includes('REDACTED'), 'nothing is masked');
  const lines = written.split('\n');
  assert.equal(lines.pop(), '', 'each line ends with a newline');
  const [header, ...rest] = lines.map((text) => JSON.parse(text));
  const end = rest.pop();
  assert.equal(header.type, 'header');
  assert.equal(header.format, 'localagent-trace');
  assert.equal(header.version, 2);
  assert.equal(header.chat.title, 'Synthetic trace fixture');
  assert.equal(header.chat.sessionType, 'agent');
  assert.equal(header.chat.workingFolder, folder, 'the folder as it was saved');
  assert.deepEqual(header.counts, {
    messages: 4, user: 1, assistant: 2, tool: 1, system: 0, toolCalls: 1, toolErrors: 0, attachments: 2,
  });
  assert.deepEqual(header.omitted, { media: { items: 1, bytes: 4 } });
  assert.equal(header.redactions, undefined);
  assert.deepEqual(end, { type: 'end', messages: 4 });
  assert.deepEqual(
    rest.map((message) => [message.type, message.ref, message.role]),
    [
      ['message', 'm1', 'user'],
      ['message', 'm2', 'assistant'],
      ['message', 'm3', 'tool'],
      ['message', 'm4', 'assistant'],
    ]
  );
  const [question, calls, result, answer] = rest;
  assert.deepEqual(question.attachments, [
    { ref: 'm1.a1', kind: 'text', name: 'notes.txt', bytes: 15, text: 'Synthetic notes' },
    { ref: 'm1.a2', kind: 'image', name: 'diagram.png', bytes: 4, mediaType: 'image/png', omitted: 'binary' },
  ]);
  assert.equal(calls.thinking, thinking, 'the model’s thinking is in the trace');
  assert.deepEqual(calls.toolCalls, [{ ref: 'm2.c1', id: 'call-1', name: 'read_file', arguments: { path: 'notes.txt' } }]);
  assert.equal(calls.generation, null, 'a response without metrics says so');
  assert.equal(result.text, '');
  assert.equal(result.result.callRef, 'm2.c1');
  assert.equal(result.result.outcome, 'succeeded');
  assert.equal(result.result.durationMs, 12);
  assert.equal(result.result.text, 'Synthetic notes');
  assert.equal(answer.text, 'They say hello. The key in them is ' + key + '.');
  await dom(click(at('trace-dismiss')));
  await until(() => dom('!' + has(at('banner-trace'))), 'Dismiss to clear the line');

  // The right-click menu's Copy Trace copies at once too.
  helper.clearPasteboard(pasteboard);
  await until(() => dom(has(row)), 'the made-up chat’s row');
  await dom(
    `${one(row)}.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true, button: 2, clientX: 120, clientY: 120 }))`
  );
  await until(() => dom(has(at('chat-context-trace-copy'))), 'the row’s right-click menu');
  await dom(click(at('chat-context-trace-copy')));
  await line('Copied the trace of “Synthetic trace fixture”', 'the line after the right-click menu’s Copy Trace');
  // The same chat, the same trace, but for the moment it was made.
  const after = (text) => text.slice(text.indexOf('\n'));
  assert.equal(after(copied()), after(written), 'the same chat, the same trace');

  // Chat > Copy Trace, as the menu sends it to the focused window: the chat the window shows.
  helper.clearPasteboard(pasteboard);
  win.webContents.send('localagent:command', 'copyTrace');
  await line('Copied the trace of “Synthetic other chat”', 'the line after Chat > Copy Trace');
  const shown = copied();
  assert.ok(shown.includes(otherMarker), 'the chat the window shows');
  assert.ok(!shown.includes(key));
  await rpc('dismissTrace');

  // A chat with nothing saved has no trace: the line says so, and nothing is copied.
  helper.clearPasteboard(pasteboard);
  await rpc('newChat');
  const fresh = await until(async () => {
    const state = await snapshot();
    return state.chatID !== ids.other && state.messages.length === 0 && state;
  }, 'a new chat');
  await rpc('copyTrace', { id: fresh.chatID });
  assert.equal((await snapshot()).trace.notice?.tone, 'warning');
  await until(
    async () => (await dom(one(at('banner-trace')) + '?.dataset.tone')) === 'warning',
    'the line that says there is nothing saved'
  );
  assert.equal(copied(), null);
  const closed = once(win, 'closed');
  win.close();
  await closed;

  // An anonymous window has no trace to give: nothing in its snapshot, and the app refuses
  // to copy one from it.
  const anonymous = await createWindow({ anonymous: true });
  try {
    const secret = (name, args = {}) => request(name, args, anonymous);
    await until(() => anonymous.webContents.executeJavaScript(has(at('composer-draft'))), 'an anonymous window');
    assert.equal((await secret('snapshot')).trace, undefined);
    await secret('copyTrace', { id: ids.traced });
    assert.equal(copied(), null);
  } finally {
    const gone = once(anonymous, 'closed');
    anonymous.close();
    await gone;
    helper.releasePasteboard(pasteboard);
  }
  process.stdout.write('Copy Trace passed with a pasteboard of its own and a disposable profile.\n');
}

module.exports = { verifyTraceExport };
