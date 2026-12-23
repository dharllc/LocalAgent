'use strict';

const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const openPanelKind = require('./open-panel.node');
const { at, one, has, openMenu, cutOff, pressEscape, ...page } = require('./page.cjs');

// Exercise a packaged application with its production Swift models, SQLite and actual
// BrowserWindows. Only the runner's isolated data directory may be used.
async function verifyChats({ rpc: request, win, onEvent, createWindow, root, dataDir }) {
  const rpc = (command, args = {}, target = win) => request(command, args, target);
  const database = path.join(dataDir, 'localagent.sqlite');
  assert.ok(database.startsWith(path.resolve(root) + path.sep));
  assert.ok(fs.existsSync(database));
  const query = (sql) =>
    execFileSync('/usr/bin/sqlite3', ['-bail', '-cmd', '.timeout 5000', database], {
      input: sql,
      encoding: 'utf8',
    }).trim();
  const fixture = randomUUID().toUpperCase();
  const user = randomUUID().toUpperCase();
  const reply = randomUUID().toUpperCase();
  const attachment = randomUUID().toUpperCase();
  const title = 'Restored Electron bridge fixture';
  const scratch = fs.mkdtempSync(path.join(root, 'bridge-files-'));
  const source = path.join(scratch, 'example.txt');
  const sqlID = (uuid) => "X'" + uuid.replaceAll('-', '') + "'";
  const literal = (value) => "'" + value.replaceAll("'", "''") + "'";

  const { dom, click, resize, state, visibleWhen } = chatChecks(rpc, onEvent, win);

  const initial = await state(win, 'first chat to load', (s) => s.loaded);
  assert.equal(initial.anonymous, false);
  assert.ok(initial.emptyState, 'a chat with no messages has a start page');
  const rows = await rpc('markdown', {
    text: '# Report\n\n' + '\u0060\u0060\u0060js\nconst value = 1;\n\u0060\u0060\u0060',
  });
  assert.deepEqual(
    rows.map((row) => row.kind),
    ['heading', 'code']
  );

  query(
    [
      'BEGIN IMMEDIATE;',
      'INSERT INTO chats(id,title,created_at,updated_at,session_type,system_prompt,settings_json,working_dir)',
      'VALUES(' +
        [sqlID(fixture), literal(title), 1, 2, "'agent'", "''", "'{}'", literal(scratch)].join(',') +
        ');',
      'INSERT INTO messages(id,chat_id,seq,role,content,thinking,status,created_at) VALUES',
      '(' +
        [sqlID(user), sqlID(fixture), 0, "'user'", "'Saved question'", "''", "'complete'", 1].join(',') +
        '),',
      '(' +
        [
          sqlID(reply),
          sqlID(fixture),
          1,
          "'assistant'",
          "'Saved answer'",
          "'Earlier reasoning'",
          "'complete'",
          2,
        ].join(',') +
        ');',
      'INSERT INTO message_attachments(id,message_id,seq,kind,file_name,text,byte_count)',
      'VALUES(' +
        [sqlID(attachment), sqlID(user), 0, "'text'", "'example.txt'", "'Saved file'", 10].join(',') +
        ');',
      'COMMIT;',
    ].join('\n')
  );

  let anonymous;
  let second;
  try {
    await rpc('search', { text: title });
    await state(win, 'search results', (s) =>
      s.groups.some((group) => group.chats.some((c) => c.id === fixture))
    );
    await rpc('selectChat', { id: fixture });
    let saved = await state(
      win,
      'saved agent messages',
      (s) => s.chatID === fixture && s.messages.length === 2
    );
    assert.equal(saved.sessionType, 'agent');
    assert.equal(saved.emptyState, undefined);
    assert.equal(saved.messages[0].attachments[0].id, attachment);
    assert.equal(saved.messages[0].canEdit, true);
    assert.equal(saved.messages[1].canRegenerate, true);
    assert.equal(saved.messages[1].thinking, 'Earlier reasoning');
    assert.equal((await rpc('attachmentPreview', { id: attachment })).text, 'Saved file');

    const mine = at('message', '[data-role="user"] ');
    const reply_ = at('message', '[data-role="assistant"] ');
    await visibleWhen(
      `${one(mine + at('message-text'))}?.textContent === 'Saved question' && ${one(reply_ + at('message-markdown'))}?.textContent === 'Saved answer'`,
      'The saved transcript should render in Chromium'
    );
    await click(mine + at('attachment-open'));
    await visibleWhen(
      one(at('preview-text')) + "?.textContent === 'Saved file'",
      'Open the stored file preview'
    );
    await dom(pressEscape);
    await visibleWhen('!' + has(at('attachment-preview')), 'Escape closes the file preview');
    // The chat changed no file, so its inspector is opened from the menu, and closed by its button.
    assert.equal(await dom(has(at('inspector-button'))), false);
    win.webContents.send('localagent:command', 'toggleInspector');
    await visibleWhen(
      `${one(at('inspector'))}.hidden === false && ${one(at('inspector-button'))}?.getAttribute('aria-pressed') === 'true'`,
      'Open the agent inspector'
    );
    await click(at('inspector-button'));
    await visibleWhen(one(at('inspector')) + '.hidden', 'Close the agent inspector');

    // However narrow the window is, every control on the composer's line is whole and inside it.
    const [width, height] = win.getContentSize();
    for (const narrow of [520, 600, 700, 800]) {
      await resize(narrow, height);
      assert.deepEqual(await dom(cutOff(at('composer-controls'))), [], 'At ' + narrow + ' a control is cut off');
    }
    await resize(width, height);

    await click(mine + at('message-edit'));
    saved = await state(win, 'editor with original files', (s) => s.editingID === user);
    assert.equal(saved.editDraft, 'Saved question');
    assert.equal(saved.editAttachments.length, 1);
    await rpc('removeAttachment', { id: attachment, edit: true });
    await state(win, 'removal from edit tray', (s) => s.editAttachments.length === 0);
    // Stop Reading, for either tray, is the window's to send; with nothing being read it
    // changes nothing.
    await rpc('cancelReading', { edit: true });
    await rpc('cancelReading', {});
    saved = await state(win, 'nothing left reading', (s) => !s.attachmentReading && !s.editAttachmentReading);
    assert.equal(saved.editingID, user);
    await rpc('cancelEdit');
    const base = await state(win, 'dismissed editor', (s) => !s.editingID);
    const cursor = { since: base.transcriptRevision, chatID: fixture };
    assert.deepEqual((await rpc('snapshot', cursor)).messagePatch.rows, []);
    assert.equal(await dom(one(at('message-thinking')) + '.dataset.state'), 'closed');
    await click(at('thinking-toggle'));
    await state(win, 'reasoning disclosure', (s) => s.messages[1]?.showsThinking);
    const patch = await rpc('snapshot', cursor);
    assert.equal(patch.messages, undefined);
    assert.equal(patch.messagePatch.order, undefined);
    assert.deepEqual(
      patch.messagePatch.rows.map((row) => row.id),
      [reply]
    );
    assert.equal(query('SELECT COUNT(*) FROM message_attachments WHERE id=' + sqlID(attachment)), '1');

    // Stale confirmation and stale row actions cannot turn permissions on.
    await rpc('confirmAlways', {});
    assert.equal(query('SELECT COUNT(*) FROM folder_permissions WHERE working_dir=' + literal(scratch)), '0');
    await visibleWhen(
      one(at('message-thinking')) + ".dataset.state === 'open' && " + one(at('message-thinking')) + ".textContent.includes('Earlier reasoning')",
      'The reasoning opens in the transcript'
    );
    await dom(openMenu(at('permission-trigger')));
    await visibleWhen(has(at('permission-always')), 'The folder permission menu opens');
    assert.ok((await dom(one(at('permission-always')) + '.textContent')).includes('Always Allow'));
    await click(at('permission-always'));
    await state(win, 'folder permission confirmation', (s) => Boolean(s.alwaysConfirm));
    await visibleWhen(
      one(at('confirm-dialog')) + "?.textContent.includes('Always Allow')",
      'Show the scope before granting folder permission'
    );
    assert.equal(await dom(one(at('confirm-dialog')) + '.getAttribute("role")'), 'alertdialog');
    await click(at('confirm-cancel'));
    await state(win, 'dismissed folder prompt', (s) => !s.alwaysConfirm && s.permissionMode === 'ask');
    await visibleWhen('!' + has(at('confirm-dialog')), 'The confirmation closes with the question');
    await rpc('answerPermission', { id: reply, decision: 'alwaysAllow' });
    assert.equal(query('SELECT COUNT(*) FROM folder_permissions WHERE working_dir=' + literal(scratch)), '0');

    // A second persisted window selecting a chat already on screen keeps its own chat.
    second = await createWindow({});
    const other = await state(second, 'second chat to load', (s) => s.loaded);
    await rpc('selectChat', { id: fixture }, second);
    assert.equal((await rpc('snapshot', {}, second)).chatID, other.chatID);

    // A later action from the previously visible chat cannot edit its replacement.
    await rpc('newChat');
    const fresh = await state(win, 'replacement chat', (s) => s.loaded && s.chatID !== fixture);
    await rpc('draft', { expectedChatID: fixture, text: 'Stale draft' });
    assert.equal((await rpc('snapshot')).chatID, fresh.chatID);
    assert.equal((await rpc('snapshot')).draft, '');

    // An anonymous window gets its own in-memory file snapshot, with no sidebar and
    // no ability to preview an attachment owned by a different conversation.
    anonymous = await createWindow({ anonymous: true });
    const privateChat = await state(anonymous, 'anonymous window', (s) => s.loaded && s.anonymous);
    assert.deepEqual(privateChat.groups, []);
    await assert.rejects(rpc('attachmentPreview', { id: attachment }, anonymous));
    const marker = 'Anonymous-' + randomUUID();
    fs.writeFileSync(source, marker);
    await rpc('draft', { text: marker }, anonymous);
    await rpc('attachPaths', { paths: [source] }, anonymous);
    const withFile = await state(
      anonymous,
      'anonymous file read',
      (s) => s.draft === marker && s.attachments.length === 1
    );
    fs.unlinkSync(source);
    const file = await rpc('attachmentPreview', { id: withFile.attachments[0].id }, anonymous);
    assert.equal(file.text, marker, 'Preview should use the captured file after the source has gone');
    assert.equal(file.name, 'example.txt');
    assert.equal(query('SELECT COUNT(*) FROM chats WHERE id=' + sqlID(privateChat.chatID)), '0');
    assert.equal(query('SELECT COUNT(*) FROM message_attachments WHERE text=' + literal(marker)), '0');
    anonymous.close();
    anonymous = undefined;

    await rpc('selectChat', { id: fixture });
    await state(win, 'reopened saved chat', (s) => s.messages[1]?.id === reply);
    await rpc('search', { text: title });
    await state(win, 'fixture available for deletion', (s) =>
      s.groups.some((g) => g.chats.some((c) => c.id === fixture))
    );
    await rpc('deleteChat', { id: fixture });
    await state(
      win,
      'deleted chat',
      (s) => s.loaded && s.chatID !== fixture && !s.groups.some((g) => g.chats.some((c) => c.id === fixture))
    );
    assert.equal(query('SELECT COUNT(*) FROM messages WHERE chat_id=' + sqlID(fixture)), '0');
    assert.equal(query('SELECT COUNT(*) FROM message_attachments WHERE id=' + sqlID(attachment)), '0');
    await rpc('search', { text: '' });
  } finally {
    anonymous?.close();
    second?.close();
    fs.rmSync(scratch, { recursive: true, force: true });
  }
}

function chatChecks(rpc, onEvent, win) {
  const dom = (expression) => win.webContents.executeJavaScript(expression);
  const click = (selector) => dom(page.click(selector));
  async function visibleWhen(expression, description) {
    const passed = await dom(`new Promise(resolve => {
      const test = () => Boolean(${expression});
      if (test()) { resolve(true); return; }
      const watcher = new MutationObserver(() => {
        if (test()) { watcher.disconnect(); clearTimeout(timer); resolve(true); }
      });
      const timer = setTimeout(() => { watcher.disconnect(); resolve(false); }, 10000);
      watcher.observe(document.body, { subtree: true, attributes: true, childList: true, characterData: true });
    })`);
    assert.ok(passed, description);
  }
  // Changes nothing in the document, so no mutation says when the page has its new width.
  async function resize(width, height) {
    win.setContentSize(width, height);
    const passed = await dom(`new Promise(resolve => {
      const end = Date.now() + 10000;
      const test = () => {
        if (innerWidth === ${width} || Date.now() > end) resolve(innerWidth === ${width});
        else setTimeout(test, 20);
      };
      test();
    })`);
    assert.ok(passed, 'The window is ' + width + ' wide');
  }

  // State is observed through the same invalidation the renderer uses. Subscribing before
  // the first snapshot catches a transition even if it lands while that read is in flight.
  async function state(window, description, matches, timeoutMs = 15000) {
    let dirty = true;
    let reading = false;
    let done = false;
    let finish;
    let fail;
    const result = new Promise((resolve, reject) => {
      finish = resolve;
      fail = reject;
    });
    const read = async () => {
      if (reading || done) return;
      reading = true;
      try {
        while (dirty && !done) {
          dirty = false;
          const snapshot = await rpc('snapshot', {}, window);
          if (matches(snapshot)) {
            done = true;
            finish(snapshot);
          }
        }
      } catch (error) {
        fail(error);
      } finally {
        reading = false;
      }
    };
    const off = onEvent((name, payload) => {
      if (name === 'changed' && String(window.id) === payload.window) {
        dirty = true;
        void read();
      }
    });
    const timeout = setTimeout(() => fail(new Error('Timed out waiting for ' + description)), timeoutMs);
    void read();
    try {
      return await result;
    } finally {
      done = true;
      clearTimeout(timeout);
      off();
    }
  }

  return { dom, click, resize, state, visibleWhen };
}

// Separately opt-in because the checkpoint must actually generate a valid tool call.
// The model sees only write_file, in a fresh temporary directory. Each approval is
// driven by the visible diff and scoped to the one expected file and its exact text.
async function verifyAgentModel({ rpc, onEvent, createWindow, openAttachments, root, dataDir, model }) {
  const database = path.join(dataDir, 'localagent.sqlite');
  assert.ok(database.startsWith(path.resolve(root) + path.sep));
  const query = (sql) =>
    execFileSync('/usr/bin/sqlite3', ['-bail', '-cmd', '.timeout 5000', database], {
      input: sql,
      encoding: 'utf8',
    }).trim();
  const scratch = fs.mkdtempSync(path.join(root, 'approved-write-'));
  const filename = 'hello.txt';
  const content = 'Hello from LocalAgent.';
  const instruction =
    'Create a file named hello.txt containing exactly this text: ' +
    content +
    '\nUse the write_file tool. Once the tool has reported what happened, stop.';
  const destination = path.join(scratch, filename);
  const expectedOutcomes = ['denied', 'done'];
  try {
    for (const outcome of expectedOutcomes) {
      const id = randomUUID().toUpperCase();
      const key = "X'" + id.replaceAll('-', '') + "'";
      const oldCount = Number(
        query("SELECT count(*) FROM tool_runs WHERE kind='write_file' AND outcome='" + outcome + "';")
      );
      query(
        'INSERT INTO chats(id,title,created_at,updated_at,session_type,system_prompt,settings_json,working_dir,mcp_servers_json) ' +
          'VALUES(' +
          key +
          ",'Tool permission fixture',1,1,'agent','','" +
          JSON.stringify({ temperature: 0, maxTokens: 512, seed: 1 }) +
          "','" +
          scratch.replaceAll("'", "''") +
          "','[]');"
      );
      const window = await createWindow({ chatID: id });
      const { dom, click, state, visibleWhen } = chatChecks(rpc, onEvent, window);
      try {
        const choice = (snapshot) =>
          snapshot.models.find((m) => (m.repoID || m.name) === model && !m.unavailableReason);
        const ready = await state(
          window,
          'the requested local agent model',
          (s) => s.loaded && choice(s),
          30000
        );
        assert.equal(ready.sessionType, 'agent');
        assert.equal(ready.permissionMode, 'ask');
        assert.deepEqual(
          ready.servers.filter((s) => s.on),
          []
        );
        await rpc('selectModel', { id: choice(ready).id }, window);
        await rpc('draft', { text: instruction }, window);
        await visibleWhen(
          one(at('composer-draft')) + '?.value && !' + one(at('composer-send')) + '.disabled',
          'The agent send button becomes enabled'
        );
        await click(at('composer-send'));
        let acceptedMemory = false;
        let started = false;
        let sawReading = false;
        const waiting = await state(
          window,
          'a real model permission request',
          (s) => {
            if (s.memory && !acceptedMemory) {
              acceptedMemory = true;
              void rpc('confirmMemory', {}, window);
            }
            // Until the model has something to show, the line in its place says it is reading.
            if (s.footer?.kind === 'reading' && !s.messages.some((row) => row.role === 'assistant')) {
              sawReading = true;
            }
            const permission = s.messages.flatMap((row) => row.calls).find((call) => call.permission);
            if (permission) return true;
            if (s.busy) started = true;
            if (started && !s.busy && !s.memory)
              throw new Error('The selected checkpoint finished without a permission request');
            return false;
          },
          120000
        );
        assert.ok(sawReading, 'The reading line holds the response’s place until the model has something to show');
        const call = waiting.messages.flatMap((row) => row.calls).find((c) => c.permission);
        assert.equal(call.name, 'write_file');
        assert.equal(call.permission.subject, filename);
        assert.equal(call.arguments.find((arg) => arg.name === 'content').value.trim(), content);
        assert.ok(call.permission.detail.includes('+' + content));
        assert.equal(
          fs.existsSync(destination),
          false,
          'The file must not exist while permission is pending'
        );

        const scoped = at('permission-prompt', '[data-permission="' + call.id + '"]');
        await visibleWhen(
          'document.querySelector(' +
            JSON.stringify(scoped) +
            ')?.textContent.includes(' +
            JSON.stringify(content) +
            ')',
          'The proposed diff appears in the Electron window'
        );
        // A stale reply cannot release the live request.
        await rpc('answerPermission', { id: randomUUID(), decision: 'allowOnce' }, window);
        assert.equal(fs.existsSync(destination), false);
        const button = scoped + ' ' + at(outcome === 'denied' ? 'permission-deny' : 'permission-allow-once');
        assert.equal(await dom(one(button) + '.textContent'), outcome === 'denied' ? 'Deny' : 'Allow Once');
        if (openAttachments) await openAttachments(window);
        await click(button);
        await state(
          window,
          'the model to receive the tool result',
          (s) =>
            !s.busy &&
            s.messages
              .flatMap((row) => row.calls)
              .some((row) => row.id === call.id && row.status === (outcome === 'denied' ? 'Denied' : 'Done')),
          120000
        );
        if (openAttachments) assert.equal(openPanelKind(), 'files');
        assert.equal(
          Number(
            query("SELECT count(*) FROM tool_runs WHERE kind='write_file' AND outcome='" + outcome + "';")
          ),
          oldCount + 1
        );
        if (outcome === 'denied') assert.deepEqual(fs.readdirSync(scratch), []);
        else {
          assert.deepEqual(fs.readdirSync(scratch), [filename]);
          assert.equal(fs.readFileSync(destination, 'utf8').trim(), content);
        }
      } finally {
        const { once } = require('node:events');
        const closed = once(window, 'closed');
        window.close();
        await closed;
      }
    }
    process.stdout.write(
      'Real MLX agent write, Electron permission diff, Deny, Allow Once and tool metrics passed.\n'
    );
  } finally {
    fs.rmSync(scratch, { recursive: true, force: true });
  }
}

module.exports = { verifyChats, verifyAgentModel };
