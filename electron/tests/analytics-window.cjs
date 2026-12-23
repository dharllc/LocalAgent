'use strict';

const { app, BrowserWindow, Menu } = require('electron');
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const { at, one, has, click, openMenu } = require('./page.cjs');
const { headful, windowReady, focusWindow } = require('./desktop.cjs');
const native = require('./native-windows.node');

const entry = 'localagent://app/analytics.html';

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

const analyticsWindows = () =>
  BrowserWindow.getAllWindows().filter((win) => !win.isDestroyed() && win.webContents.getURL() === entry);

function menuItem(label, items = Menu.getApplicationMenu().items) {
  for (const item of items) {
    if (item.label === label) return item;
    const found = item.submenu && menuItem(label, item.submenu.items);
    if (found) return found;
  }
}

// What the page shows, read from the page.
const all = (selector, read) =>
  `[...document.querySelectorAll(${JSON.stringify(selector)})].map((node) => ${read})`;
const tilesOnPage = all(at('tile'), "[node.querySelector('dt').textContent, node.querySelector('dd').textContent]");
const rowsOnPage = all(
  at('models-row'),
  "[node.dataset.id, node.dataset.state ?? '', ...[...node.querySelectorAll('td')].map((cell) => cell.textContent)]"
);
const toolsOnPage = all(at('tools-row'), "[...node.querySelectorAll('td')].map((cell) => cell.textContent)");
const option = (testid, id) => one(at(testid, '[data-id="' + id + '"]'));

/**
 * The Analytics window as someone uses it: opened from the menu and from a chat, drawn by
 * the renderer from the app's snapshot, and worked by its own controls. Runs inside the
 * packaged test app with its real native bridge and a disposable data directory.
 */
async function verifyAnalyticsWindow({ rpc: chat, win, onEvent, openSurface, root, dataDir }) {
  assert.equal(path.dirname(dataDir), root);
  const rpc = (name, args = {}) => chat(name, args, null);
  const dom = (code) => win.webContents.executeJavaScript(code);
  const savePanel = require('./surface-helper.node');
  const titled = (title) => native.visibleTitles().filter((name) => name === title).length;
  const database = path.join(dataDir, 'localagent.sqlite');
  const sqlite = (sql) =>
    execFileSync('/usr/bin/sqlite3', ['-bail', '-cmd', '.timeout 5000', database], {
      input: sql,
      encoding: 'utf8',
    }).trim();

  // Every refusal under the content security policy is reported to the console. Counted
  // from before the window exists, so one made while the page loads is not missed.
  let violations = 0;
  const watch = (_event, contents) =>
    contents.on('console-message', (event) => {
      if (/Content Security Policy/i.test(event.message)) violations += 1;
    });
  app.on('web-contents-created', watch);
  let announced = 0;
  const stopListening = onEvent((event, payload) => {
    if (event === 'surfaceChanged' && payload.surface === 'analytics') announced += 1;
  });

  try {
    // The dashboard is over whatever the suite has recorded so far: start from nothing.
    sqlite('DELETE FROM generations; DELETE FROM tool_runs;');
    assert.deepEqual(analyticsWindows(), []);
    assert.equal(titled('Analytics'), 0);
    assert.ok(await rejects(rpc('analytics.snapshot')), 'no window, so no dashboard is held');

    // Window > Analytics opens it.
    const item = menuItem('Analytics');
    assert.equal(item.accelerator, 'Command+Shift+A');
    item.click();
    const analytics = await until(() => analyticsWindows().find(windowReady), 'the Analytics window');
    const page = (code) => analytics.webContents.executeJavaScript(code);
    assert.equal(analytics.getTitle(), 'Analytics');
    assert.equal(analytics.isResizable(), true);
    assert.deepEqual(analytics.getMinimumSize(), [800, 460]);
    assert.notEqual(analytics.id, win.id);
    await page(`window.policyEvents = 0;
      document.addEventListener('securitypolicyviolation', () => { window.policyEvents += 1; }); undefined`);
    assert.equal((await rpc('analytics.snapshot')).surface, 'analytics', 'the app holds the dashboard while it is open');

    // A chat's chart button asks for it by the name it always used. It is the same one
    // window, brought forward, and the bridge's own Analytics window is not opened beside it.
    focusWindow(win);
    assert.equal(await dom("window.localAgent.request('aux.analytics')"), true);
    await dom(click(at('analytics-button')));
    item.click();
    assert.equal(await openSurface('analytics'), analytics);
    await delay(150);
    assert.deepEqual(analyticsWindows(), [analytics]);
    assert.equal(titled('Analytics'), headful ? 1 : 0, 'no extra native Analytics window');

    // Over an empty database.
    const state = one(at('analytics')) + '?.dataset.state';
    await until(async () => (await page(state)) === 'empty', 'the empty dashboard');
    assert.equal(await page(one(at('state-empty') + ' h1') + '.textContent'), 'No Responses Yet');
    assert.equal(await page(has(at('dashboard'))), false);
    assert.equal(await page(one(at('export-button')) + '.disabled'), true);
    assert.equal(await page(one(at('export-button')) + '.textContent'), 'Export All Rows (CSV)…');
    assert.equal(await page(one(at('filter-range')) + '.textContent'), 'All Time');
    assert.equal(await page(has(at('filter-origin'))), false);

    // It is a window of its own kind: nothing of a chat's, of Settings', or of the app's.
    assert.equal(await page('typeof require'), 'undefined');
    const refused = path.join(root, 'refused.csv');
    for (const command of [
      'snapshot', 'send', 'draft', 'newChat', 'aux.analytics', 'aux.settings', 'changelog', 'copyText',
      'settings.snapshot', 'settings.privacy.request', 'settings.privacy.confirm',
      'analytics.open', 'analytics.close', 'analytics.exportTo', 'boot', 'quit', 'open', 'close',
    ])
      assert.equal(
        await page(
          `window.localAgent.request(${JSON.stringify(command)}, ${JSON.stringify({ path: refused })}).then(() => false, () => true)`
        ),
        true,
        'the Analytics window must not send ' + command
      );
    assert.equal(await page('window.localAgent.attachFiles([]).then(() => false, () => true)'), true);
    assert.equal((await rpc('analytics.snapshot')).state, 'empty', 'and none of them closed or changed it');
    assert.equal(fs.existsSync(refused), false);

    // Rows as a model's responses and an agent's tool calls leave them, written by
    // another process, which the app is not told of: the test asks it to read them.
    const id = () => "X'" + randomUUID().replaceAll('-', '') + "'";
    const now = Date.now() / 1000 - 978307200; // seconds since 2001, as the tables keep time
    const day = 86400;
    const alpha = 'window-org/Alpha-4bit@aaaaaaa1111';
    const beta = 'window-org/Beta-8bit@bbbbbbb2222';
    const generation = ({ at: time, model, tokens, speed, origin = 'window', offered = 0, calls = 0, rejected = 0, version = '0.0.1' }) =>
      'INSERT INTO generations(id,created_at,model_ref,engine_version,anonymous,prompt_tokens,' +
      'prompt_tokens_cached,output_tokens,ttft_ms,prompt_ms,generation_ms,prompt_tps,generation_tps,' +
      'stop_reason,app_version,tools_offered,tool_calls,tool_calls_rejected,images,origin) VALUES(' +
      [id(), time, "'" + model + "'", "'test'", 0, 50, 0, tokens, 400, 500, 2000, 100, speed, "'end'"].join(',') +
      ",'" + version + "'," + [offered, calls, rejected, 0, "'" + origin + "'"].join(',') + ');';
    const toolRun = (kind, outcome, duration) =>
      'INSERT INTO tool_runs(id,created_at,kind,duration_ms,outcome,anonymous,app_version) VALUES(' +
      [id(), now - 60, "'" + kind + "'", duration, "'" + outcome + "'", 0, "'0.0.1'"].join(',') + ');';
    sqlite(
      [
        'BEGIN IMMEDIATE;',
        generation({ at: now - 40 * day, model: alpha, tokens: 100, speed: 10 }),
        generation({ at: now - 3600, model: alpha, tokens: 100, speed: 20, offered: 6, calls: 3, rejected: 1 }),
        generation({ at: now - 1800, model: alpha, tokens: 100, speed: 30, origin: 'quick_ask', version: '0.0.2' }),
        generation({ at: now - 900, model: alpha, tokens: 4, speed: 500 }),
        generation({ at: now - 600, model: beta, tokens: 16, speed: 50 }),
        toolRun('read_file', 'done', 100),
        toolRun('read_file', 'error', 300),
        toolRun('mcp', 'denied', 'NULL'),
        'COMMIT;',
      ].join('\n')
    );
    // The window has no Refresh button: the dashboard follows the app's own writes by
    // itself.
    assert.equal(await page(has(at('refresh-button'))), false);
    await rpc('analytics.refresh');
    await until(async () => (await page(state)) === 'content', 'the dashboard after the rows were read');

    // What is on the page is what the app's snapshot says, string for string.
    const shows = async (description) => {
      let snapshot;
      await until(async () => {
        snapshot = await rpc('analytics.snapshot');
        const expected = JSON.stringify([
          snapshot.tiles?.map((tile) => [tile.label, tile.value]) ?? [],
          snapshot.table?.rows.map((row) => [
            row.modelRef,
            row.selected ? 'selected' : '',
            ...snapshot.table.columns.map((column) => row.cells[column]),
          ]) ?? [],
          snapshot.tools?.rows.map((row) => [
            row.label, row.callsText, row.medianText, row.errorsText, row.deniedText, row.malformedText,
          ]) ?? [],
        ]);
        return JSON.stringify(await page(`[${tilesOnPage}, ${rowsOnPage}, ${toolsOnPage}]`)) === expected;
      }, description);
      return snapshot;
    };
    let snapshot = await shows('the tiles and tables to show the snapshot');
    assert.deepEqual(await page(tilesOnPage), [
      ['Responses', '5'],
      ['Tokens generated', '320'],
      ['Time generating', snapshot.tiles[2].value],
      ['Models', '2'],
      ['Tool calls', '3'],
      ['Tool calls rejected', '25%'],
    ]);
    assert.deepEqual(
      (await page(rowsOnPage)).map((row) => row.slice(0, 3)),
      [
        [beta, '', 'Beta-8bit'],
        [alpha, 'selected', 'Alpha-4bit'],
      ]
    );
    assert.deepEqual(await page(all(at('models-table') + ' th', 'node.textContent')), [
      'Model', 'Generation', 'Prompt', 'First Token', 'Rejected', 'Responses', 'Tokens', 'Time',
    ]);
    const alphaRow = snapshot.table.rows.find((row) => row.modelRef === alpha);
    assert.match(alphaRow.cells.generationSpeed, /^20[.,]0 tok\/s$/);
    assert.equal(
      await page(option('models-row', alpha) + `.querySelector('[data-id="toolRejectionRate"]').title`),
      '1 of 4 tool calls rejected'
    );
    assert.equal(await page(one(at('models-name')) + '.title'), beta);
    assert.deepEqual(await page(toolsOnPage), [
      ['read_file', '2', snapshot.tools.rows[0].medianText, '50%', '0%', '0%'],
      ['MCP server tools', '1', '—', '0%', '100%', '0%'],
    ]);
    assert.equal(await page(one(at('analytics-notes')) + '.textContent'), snapshot.notes.join(' '));
    // The chart drew three responses long enough to chart, and each model has a bar beside
    // its speed, the fastest one's the longest.
    assert.equal(await page(one(at('speed-model')) + '.textContent'), 'Alpha-4bit');
    const bars = await page(all(at('models-speed-bar'), 'node.getBoundingClientRect().width'));
    assert.equal(bars.length, 2);
    const fastest = Math.max(...snapshot.table.rows.map((row) => row.values.generationSpeed));
    for (const [index, row] of snapshot.table.rows.entries())
      assert.ok(Math.abs(bars[index] / Math.max(...bars) - row.values.generationSpeed / fastest) < 0.02, row.modelRef);
    assert.equal(await page(`document.querySelectorAll(${JSON.stringify(at('speed-point'))}).length`), 3);
    assert.deepEqual(await page(all(at('speed-version') + ' title', 'node.textContent')), ['App 0.0.2']);
    // Pointing at the chart reads out the nearest response, in the app's words.
    await page(`{ const area = ${one(at('speed-hover'))}; const box = area.getBoundingClientRect();
      area.dispatchEvent(new PointerEvent('pointermove', { bubbles: true, pointerType: 'mouse',
        clientX: box.right - 1, clientY: box.top + box.height / 2 })); }`);
    await until(() => page(has(at('speed-tooltip'))), 'the chart’s tooltip');
    assert.equal(await page(one(at('speed-tooltip')) + '.textContent'), snapshot.speedOverTime.points.at(-1).detail);
    assert.match(await page(one(at('speed-tooltip')) + '.textContent'), /^30[.,]0 tok\/s · 100 tokens · /);
    // (React hears a pointer leave as the pointer going out.)
    await page(one(at('speed-hover')) + ".dispatchEvent(new PointerEvent('pointerout', { bubbles: true, pointerType: 'mouse' }))");
    await until(async () => !(await page(has(at('speed-tooltip')))), 'the tooltip to go with the pointer');

    // A filter: chosen in the window, applied by the app, drawn when the app says it changed.
    let before = announced;
    await page(openMenu(at('filter-range')));
    await until(() => page(has(at('filter-range-option'))), 'the date menu');
    assert.deepEqual(await page(all(at('filter-range-option'), 'node.textContent')), [
      'Last 24 Hours', 'Last 7 Days', 'Last 30 Days', 'All Time', 'Custom Range',
    ]);
    await page(option('filter-range-option', 'last30Days') + '.click()');
    await until(async () => (await page(one(at('filter-range')) + '.textContent')) === 'Last 30 Days', 'the chosen range');
    snapshot = await shows('the filtered dashboard');
    assert.ok(announced > before, 'the app announced the change to the window');
    assert.equal(snapshot.filters.range, 'last30Days');
    assert.equal((await page(tilesOnPage))[0][1], '4');
    // Asked from Quick Ask only: one response.
    assert.equal(await page(one(at('filter-origin')) + '.textContent'), 'Windows and Quick Ask');
    await page(openMenu(at('filter-origin')));
    await until(() => page(has(at('filter-origin-option'))), 'the origin menu');
    await page(option('filter-origin-option', 'quick_ask') + '.click()');
    await until(async () => (await page(one(at('filter-origin')) + '.textContent')) === 'Quick Ask', 'the chosen origin');
    snapshot = await shows('the dashboard of Quick Ask');
    assert.equal(snapshot.filters.origin.value, 'quick_ask');
    assert.equal((await page(tilesOnPage))[0][1], '1');
    // A model with no response left in view: the notice, over the tool calls of the range.
    await page(openMenu(at('filter-model')));
    await until(() => page(has(at('filter-model-option'))), 'the model menu');
    assert.deepEqual(await page(all(at('filter-model-option'), 'node.textContent')), [
      'All Models', 'Alpha-4bit', 'Beta-8bit',
    ]);
    await page(option('filter-model-option', beta) + '.click()');
    await until(() => page(has(at('responses-notice'))), 'the notice');
    snapshot = await shows('the tool calls alone');
    assert.equal(snapshot.filters.model, beta);
    assert.equal(await page(one(at('responses-notice') + ' h2') + '.textContent'), 'No Matching Responses');
    assert.equal(await page(has(at('tiles'))), false);
    assert.equal((await page(toolsOnPage)).length, 2);
    await page(click(at('notice-reset')));
    await until(async () => (await page(one(at('filter-range')) + '.textContent')) === 'All Time', 'the filters reset');
    snapshot = await shows('everything again');
    assert.equal(snapshot.filters.isFiltered, false);
    assert.equal((await page(tilesOnPage))[0][1], '5');
    // A custom range of whole days, a month back: the oldest response alone, and no tool call.
    const local = (seconds) => {
      const date = new Date((seconds + 978307200) * 1000);
      const pad = (number) => String(number).padStart(2, '0');
      return date.getFullYear() + '-' + pad(date.getMonth() + 1) + '-' + pad(date.getDate());
    };
    await page(openMenu(at('filter-range')));
    await until(() => page(has(at('filter-range-option'))), 'the date menu again');
    await page(option('filter-range-option', 'custom') + '.click()');
    await until(() => page(has(at('filter-from'))), 'the two day fields');
    const setDay = (testid, value) =>
      page(`{ const field = ${one(at(testid))};
        Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(field, ${JSON.stringify(value)});
        field.dispatchEvent(new Event('input', { bubbles: true })); }`);
    await setDay('filter-from', local(now - 45 * day));
    await setDay('filter-to', local(now - 35 * day));
    await until(async () => (await page(tilesOnPage))[0]?.[1] === '1', 'the custom range');
    snapshot = await shows('the custom range');
    assert.equal(snapshot.filters.customStart, local(now - 45 * day));
    assert.equal(snapshot.filters.customEnd, local(now - 35 * day));
    assert.equal(await page(has(at('section-tools'))), false);
    await rpc('analytics.resetFilters');
    await until(async () => !(await page(has(at('filter-from')))), 'a reset made outside the window to reach it');
    await shows('everything once more');

    // Sorting: a heading asks, the app orders, the window draws the app's order.
    const sorted = all(at('models-sort'), "[node.dataset.id, node.dataset.sorted ?? '']");
    assert.deepEqual((await page(sorted)).filter(([, direction]) => direction), [['generationSpeed', 'descending']]);
    before = announced;
    await page(option('models-sort', 'name') + '.click()');
    await until(async () => (await page(rowsOnPage))[0][0] === alpha, 'the table sorted by name');
    snapshot = await shows('the sorted table');
    assert.ok(announced > before);
    assert.deepEqual(snapshot.table.sort, { column: 'name', ascending: true });
    assert.deepEqual((await page(sorted)).filter(([, direction]) => direction), [['name', 'ascending']]);
    assert.equal(await page(option('models-sort', 'name') + '.closest("th").getAttribute("aria-sort")'), 'ascending');
    await page(option('models-sort', 'name') + '.click()');
    await until(async () => (await page(rowsOnPage))[0][0] === beta, 'the same heading to turn the order round');
    assert.deepEqual((await page(sorted)).filter(([, direction]) => direction), [['name', 'descending']]);
    // A row is the model of the speed chart.
    await page(option('models-row', beta) + '.click()');
    await until(async () => (await page(one(at('speed-model')) + '.textContent')) === 'Beta-8bit', 'the chart’s model');
    snapshot = await shows('the selected row');
    assert.equal(snapshot.table.selected, beta);
    assert.equal(await page(`document.querySelectorAll(${JSON.stringify(at('speed-point'))}).length`), 1);

    // Export. The window never names a place on disk: a path is the main process's stand-in
    // for the save panel's answer, and what it writes is told to the window by the app.
    const exported = path.join(root, 'window-export.csv');
    await rpc('analytics.exportTo', { kind: 'responses', path: exported });
    await until(
      async () => (await page(one(at('export-message')) + '?.textContent')) === 'Exported 5 responses.',
      'the outcome of the export in the window'
    );
    const lines = fs.readFileSync(exported, 'utf8').split('\r\n');
    assert.ok(lines[0].startsWith('id,created_at,model_ref,'));
    assert.equal(lines.filter((line) => line.includes(alpha)).length, 4);
    // From the window's own menu, the app puts up its save panel.
    assert.equal(await page(one(at('export-button')) + '.textContent'), 'Export All Rows (CSV)');
    await page(openMenu(at('export-button')));
    await until(() => page(has(at('export-choice'))), 'the export menu');
    assert.deepEqual(await page(all(at('export-choice'), 'node.textContent')), ['Responses…', 'Tool Calls…']);
    if (headful) {
      await page(option('export-choice', 'toolCalls') + '.click()');
      await until(() => savePanel.savePanelVisible(), 'the app’s save panel');
      await until(() => page(one(at('export-button')) + '.disabled'), 'the export to wait for the panel');
      assert.equal((await rpc('analytics.snapshot')).export.saving, true);
    }

    // Nothing the window did was refused by its content security policy, menus and charts included.
    assert.equal(violations, 0, 'the Analytics window broke its content security policy');
    assert.equal(await page('window.policyEvents'), 0);

    // Closing the window lets go of the dashboard, and of the panel it had put up.
    const closed = once(analytics, 'closed');
    analytics.close();
    await closed;
    await until(() => !savePanel.savePanelVisible(), 'the save panel to close with the window');
    await until(() => rejects(rpc('analytics.snapshot')), 'the app to let go of the dashboard');
    assert.deepEqual(analyticsWindows(), []);
    assert.equal(titled('Analytics'), 0);

    // Opened again it is a new window over the same numbers, with the filters and the order it starts with.
    const again = await openSurface('analytics');
    assert.notEqual(again, analytics);
    const second = (code) => again.webContents.executeJavaScript(code);
    await until(async () => (await second(state)) === 'content', 'the dashboard in a new window');
    assert.equal((await second(tilesOnPage))[0][1], '5');
    assert.deepEqual((await second(sorted)).filter(([, direction]) => direction), [['generationSpeed', 'descending']]);
    assert.equal(await second(has(at('export-message'))), false);
    const closedAgain = once(again, 'closed');
    again.close();
    await closedAgain;
    await until(() => rejects(rpc('analytics.snapshot')), 'the second window’s dashboard to be let go');
    assert.equal(violations, 0);
  } finally {
    app.off('web-contents-created', watch);
    stopListening();
    for (const window of analyticsWindows()) window.destroy();
    // Leave the tables as they were found: later checks count what a real model records.
    sqlite('DELETE FROM generations; DELETE FROM tool_runs;');
    focusWindow(win);
  }
  process.stdout.write('The Analytics window passed: menu, chat, filters, sorting, charts, export and close.\n');
}

module.exports = { verifyAnalyticsWindow };
