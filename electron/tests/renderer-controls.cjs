'use strict';

const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const { at, one, has, setText, pressEscape, ...page } = require('./page.cjs');

async function verifyRendererControls({ win, rpc, root, dataDir }) {
  // The installed app never has a fixture or a scriptable renderer. This runs in
  // the disposable copy created by smoke.cjs. All SQL is confined to its test profile.
  const db = path.join(dataDir, 'localagent.sqlite');
  assert.ok(db.startsWith(path.resolve(root) + path.sep));
  const execute = (sql) =>
    execFileSync('/usr/bin/sqlite3', ['-bail', '-cmd', '.timeout 5000', db], { input: sql });
  const id = () => randomUUID().toUpperCase();
  const blob = (value) => "X'" + value.replaceAll('-', '') + "'";
  const quote = (value) => "'" + value.replaceAll("'", "''") + "'";
  const dom = (expression) => win.webContents.executeJavaScript(expression);
  const click = (selector) => dom(page.click(selector));
  const input = (selector, text) => dom(setText(selector, text));
  const text = (selector) => one(selector) + '?.textContent';
  function present(expression, explanation) {
    return dom(`new Promise(resolve => {
      const deadline = performance.now() + 10000;
      const check = () => {
        if (Boolean(${expression})) return resolve(true);
        if (performance.now() > deadline) return resolve(false);
        requestAnimationFrame(check);
      };
      check();
    })`).then((found) => assert.ok(found, explanation));
  }

  const table = id(),
    html = id();
  const htmlSource =
    '<body style="margin:0"><section style="height:73px"><h3 style="margin:0">Offline preview</h3></section></body>';
  const headers = ['Sample', 'Reading'],
    readings = [
      ['A', 18],
      ['B', 21],
      ['C', 24],
    ];
  const answer = [
    '## Comparing the measurements',
    'The three readings average **21**. Each successive reading increases by three.',
    [
      '| ' + headers.join(' | ') + ' |',
      '| :--- | ---: |',
      ...readings.map((row) => '| ' + row.join(' | ') + ' |'),
    ].join('\n'),
    'In Swift, keep the samples as numbers and divide their sum by the sample count.',
    [
      '```swift',
      'let readings = [18.0, 21.0, 24.0]',
      'let mean = readings.reduce(0, +) / Double(readings.count)',
      '```',
    ].join('\n'),
  ].join('\n\n');
  function fixture(chatID, title, question, response, date) {
    const inserts = [
      `INSERT INTO chats(id,title,created_at,updated_at,session_type,system_prompt,settings_json)
       VALUES(${blob(chatID)},${quote(title)},${date},${date},'chat','','{}');`,
    ];
    for (const [index, [role, text]] of [
      ['user', question],
      ['assistant', response],
    ].entries()) {
      inserts.push(`INSERT INTO messages(id,chat_id,seq,role,content,thinking,status,created_at)
        VALUES(${blob(id())},${blob(chatID)},${index},${quote(role)},${quote(text)},'','complete',${date});`);
    }
    return inserts.join('\n');
  }
  const now = (Date.now() - Date.UTC(2001, 0, 1)) / 1000; // Swift Date reference epoch.
  execute(
    'BEGIN IMMEDIATE;\n' +
      fixture(
        table,
        'Comparing measurements',
        'Compare the readings 18, 21, and 24. Show me how to average them in Swift.',
        answer,
        now
      ) +
      '\n' +
      fixture(
        html,
        'Local HTML preview',
        'Show a small HTML example.',
        '```html\n' + htmlSource + '\n```',
        now - 3600
      ) +
      '\nCOMMIT;'
  );
  async function openChat(title) {
    await input(at('sidebar-search'), title);
    await present(
      `${text(at('chat-row-title'))} === ${JSON.stringify(title)}`,
      'Search finds the saved conversation'
    );
    await click(at('chat-row-open'));
    await present(
      `${text(at('chat-row', '[aria-current=true] ') + at('chat-row-title'))} === ${JSON.stringify(title)}`,
      'Clicking the sidebar selects the conversation'
    );
    await input(at('sidebar-search'), '');
  }
  try {
    await openChat('Local HTML preview');
    await present(
      one(at('page-slot')) + '?.clientHeight === 73',
      'The native preview height reaches the DOM'
    );
    // The page itself is the app's isolated view: nothing of it is in this document.
    assert.equal(await dom(text(at('page-slot'))), '');
    assert.equal(await dom('document.querySelectorAll("iframe, webview, object, embed").length'), 0);
    await click(at('html-mode-text'));
    await present(
      `${text(at('html-text', ' h3'))} === 'Offline preview'`,
      'Text shows the shared HTML reader result'
    );
    await click(at('html-mode-code'));
    await present(
      `${text(at('code-source'))} === ${JSON.stringify(htmlSource)}`,
      'Code shows the exact source'
    );
    await click(at('html-mode-page'));
    await present(
      one(at('page-slot')) + '?.clientHeight === 73',
      'Page remains interactive after changing modes'
    );

    await openChat('Comparing measurements');
    await present(
      `${text(at('message-markdown', ' h2'))} === 'Comparing the measurements' && ${has(at('message-markdown', ' [data-syntax="keyword"]'))} && document.querySelectorAll(${JSON.stringify(at('message-markdown', ' tbody tr'))}).length === 3`,
      'Tables, headings and highlighted Swift code render through the shared parser'
    );

    win.webContents.send('localagent:command', 'chooseModel');
    await present(
      "document.activeElement?.placeholder === 'Search models'",
      'Choose Model focuses the picker search field'
    );
    assert.equal(await dom('document.activeElement.dataset.testid'), 'model-search');
    await input(at('model-search'), 'unmatched model fixture');
    await present(
      text(at('model-list')) + ".includes('No matching models')",
      'The model list follows keyboard input'
    );
    await input(at('model-search'), '');
    if (await dom(has(at('model-item', ':enabled')))) {
      // Select the first available local model. Selection is separate from loading or generation.
      await dom(
        one(at('model-search')) + ".dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true}))"
      );
    } else {
      await dom(pressEscape);
    }
    await present('!' + has(at('model-picker')), 'Keyboard selection or dismissal closes the picker');
    await present(
      "document.activeElement?.dataset.testid === 'composer-draft'",
      'Closing the picker returns the keyboard to the message field'
    );

    const draft = 'Follow-up\nwith two lines';
    await input(at('composer-draft'), draft);
    await click(at('sidebar-version'));
    await present(has(at('changelog-text', ' h2')), 'The changelog uses the shared Markdown parser');
    await dom(pressEscape);
    await present(
      `!${has(at('changelog'))} && !${one(at('workspace'))}.hidden && ${one(at('composer-draft'))}.value === ${JSON.stringify(draft)}`,
      'Escape returns to the live chat with its draft'
    );
    assert.equal((await rpc('snapshot', {}, win)).draft, draft);
    await input(at('composer-draft'), '');
    await present(one(at('composer-draft')) + ".value === ''", 'Clearing the draft reaches the composer');
    // Chromium creates the File from a real file on disk via its test driver.
    // Deliver the resulting DataTransfer to the same drop handler as Finder. A
    // plain synthetic File has no OS path and would give a misleading result.
    const droppedPath = path.join(root, 'dropped-attachment.txt');
    fs.writeFileSync(droppedPath, 'A file dropped from Finder.');
    const debug = win.webContents.debugger;
    debug.attach('1.3');
    try {
      await dom(
        `{ const chooser = document.createElement('input'); chooser.type = 'file'; chooser.id = 'test-drop-input'; chooser.hidden = true; document.body.append(chooser); }`
      );
      const document = await debug.sendCommand('DOM.getDocument');
      const { nodeId } = await debug.sendCommand('DOM.querySelector', {
        nodeId: document.root.nodeId,
        selector: '#test-drop-input',
      });
      await debug.sendCommand('DOM.setFileInputFiles', { nodeId, files: [droppedPath] });
      await dom(`{
        const input = document.getElementById('test-drop-input');
        const transfer = new DataTransfer();
        transfer.items.add(input.files[0]);
        ${one(at('conversation'))}.dispatchEvent(new DragEvent('drop',{dataTransfer:transfer,bubbles:true,cancelable:true}));
        input.remove();
      }`);
    } finally {
      debug.detach();
    }
    const tray = at('composer-chips') + ' ';
    await present(
      text(tray + at('attachment-chip')) + ".includes('dropped-attachment.txt')",
      'Finder-style drop attaches the captured file'
    );
    fs.unlinkSync(droppedPath);
    await click(tray + at('attachment-open'));
    await present(
      text(at('preview-text')) + " === 'A file dropped from Finder.'",
      'A dropped file opens from its captured bytes'
    );
    await dom(pressEscape);
    await present('!' + has(at('attachment-preview')), 'Escape closes the preview');
    await click(tray + at('attachment-remove'));
    await present('!' + has(tray + at('attachment-chip')), 'Remove File clears the tray');
    win.webContents.send('localagent:command', 'toggleSidebar');
    await present(one(at('sidebar')) + '.hidden', 'View menu hides sidebar');
    await click(at('sidebar-version'));
    await present(has(at('changelog')), 'The changelog is open for a menu search');
    win.webContents.send('localagent:command', 'searchChats');
    await present(
      `!${has(at('changelog'))} && !${one(at('sidebar'))}.hidden && document.activeElement.dataset.testid === 'sidebar-search'`,
      'Search Chats restores the sidebar'
    );

    if (process.env.LOCALAGENT_ELECTRON_SCREENSHOT) {
      await dom(one(at('composer-draft')) + '.focus(); ' + one(at('transcript')) + '.scrollTop = 0');
      await dom('new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))');
      const image = await win.webContents.capturePage();
      fs.writeFileSync(process.env.LOCALAGENT_ELECTRON_SCREENSHOT, image.toPNG());
    }
  } finally {
    await rpc('newChat', {}, win);
    await rpc('search', { text: 'Comparing measurements' }, win);
    execute(`PRAGMA foreign_keys=ON; DELETE FROM chats WHERE id IN (${blob(html)},${blob(table)});`);
    await rpc('search', { text: '' }, win);
  }
}

module.exports = { verifyRendererControls };
