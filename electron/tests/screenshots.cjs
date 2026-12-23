'use strict';

// Development only: pictures of the real windows. The gallery (scripts/gallery.cjs) draws
// every state from fixtures and a stand-in Markdown parser, so it cannot show where what
// the Swift bridge really sends and what the renderer expects part ways. This draws the
// packaged app's own windows, fed by its own bridge, in a disposable profile:
//
//   LOCALAGENT_SMOKE_SHOTS=<folder> make test-electron
//
// writes one PNG per window and state, in light and in dark, to <folder>. Without the
// variable it does nothing, and the test run is as it always was. What it sets up (a
// server, a skill, a saved agent chat, rows of analytics) is removed again before the
// checks that follow it, and the appearance goes back to the system's.
const { randomUUID } = require('node:crypto');
const { execFileSync } = require('node:child_process');
const { once } = require('node:events');
const fs = require('node:fs');
const path = require('node:path');
const { at, one, has, click, pressEscape } = require('./page.cjs');

const delay = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

async function until(read, description, timeout = 15000) {
  const deadline = Date.now() + timeout;
  for (;;) {
    const value = await read();
    if (value) return value;
    if (Date.now() > deadline) throw new Error('Timed out waiting for ' + description);
    await delay(40);
  }
}

// A saved agent chat with one finished turn: two tool calls and their results, then an
// answer in Markdown with a table, a link and code. Stored as the tool loop stores a turn.
function seedAgentChat(dataDir, folder) {
  const ids = Object.fromEntries(
    ['chat', 'user', 'calls', 'list', 'read', 'answer'].map((name) => [name, randomUUID().toUpperCase()])
  );
  const blob = (uuid) => "X'" + uuid.replaceAll('-', '') + "'";
  const text = (value) => "CAST(X'" + Buffer.from(value).toString('hex') + "' AS TEXT)";
  const fence = '```';
  const answer = [
    '## What the importer does',
    '',
    'It reads **every file** in `Sources/Importer` and checks each URL first. See the',
    '[Foundation documentation](https://developer.apple.com/documentation/foundation) for `URL`.',
    '',
    '| File | Lines |',
    '| --- | ---: |',
    '| Reader.swift | 84 |',
    '| ReaderError.swift | 12 |',
    '',
    fence + 'swift',
    'enum ReaderError: Error {',
    '    case notAFile(URL)',
    '}',
    fence,
    '',
    '1. Throw instead of crashing.',
    '2. Run the tests.',
  ].join('\n');
  const calls = JSON.stringify([
    { arguments: { path: { string: 'Sources/Importer' } }, id: 'call-1', name: 'list_files' },
    { arguments: { path: { string: 'Sources/Importer/Reader.swift' } }, id: 'call-2', name: 'read_file' },
  ]);
  const result = (id, name, content, duration) =>
    JSON.stringify({ call_id: id, content, duration_ms: duration, is_error: false, tool_name: name, was_denied: false });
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
    'VALUES(' + [blob(ids.chat), "'Reader errors'", 1, 2, "'agent'", "''", "'{}'", text(folder)].join(',') + ');',
    'INSERT INTO messages(id,chat_id,seq,role,content,thinking,status,created_at,tool_calls_json,tool_result_json) VALUES',
    [
      message(ids.user, 0, 'user', 'Make the reader throw instead of crashing on a bad URL.'),
      message(ids.calls, 1, 'assistant', 'I will look at the importer first.', calls),
      message(ids.list, 2, 'tool', '', undefined, result('call-1', 'list_files', 'Reader.swift\nReaderError.swift', 40)),
      message(ids.read, 3, 'tool', '', undefined, result('call-2', 'read_file', 'struct Reader {}', 30)),
      message(ids.answer, 4, 'assistant', answer),
    ].join(',\n') + ';',
    'COMMIT;',
  ].join('\n');
  execFileSync('/usr/bin/sqlite3', ['-bail', '-cmd', '.timeout 5000', path.join(dataDir, 'localagent.sqlite')], {
    input: sql,
  });
  return ids;
}

// Responses and tool calls of two models over six weeks, as the analytics test writes them.
function seedAnalytics(sqlite) {
  const id = () => "X'" + randomUUID().replaceAll('-', '') + "'";
  const now = Date.now() / 1000 - 978307200;
  const day = 86400;
  const rows = ['BEGIN IMMEDIATE;'];
  const models = [
    ['mlx-community/Qwen3.6-35B-A3B-4bit@3c1f2aa', 48],
    ['mlx-community/gemma-4-12b-it-4bit@9b0e7d1', 61],
  ];
  for (let index = 0; index < 60; index++) {
    const [model, speed] = models[index % 2];
    const at = now - (60 - index) * 0.7 * day;
    const version = index < 30 ? '0.7.0' : '0.8.0';
    rows.push(
      'INSERT INTO generations(id,created_at,model_ref,engine_version,anonymous,prompt_tokens,prompt_tokens_cached,' +
        'output_tokens,ttft_ms,prompt_ms,generation_ms,prompt_tps,generation_tps,stop_reason,app_version,tools_offered,' +
        'tool_calls,tool_calls_rejected,images,origin) VALUES(' +
        [id(), at, "'" + model + "'", "'test'", 0, 400, 0, 120 + (index % 7) * 30, 300 + (index % 5) * 80, 500, 2400,
          640, speed + ((index * 7) % 11) - 5, "'end'", "'" + version + "'", index % 3 === 0 ? 6 : 0,
          index % 3 === 0 ? 2 : 0, index % 9 === 0 ? 1 : 0, 0, "'" + (index % 4 === 0 ? 'scheduled_task' : 'window') + "'"].join(',') +
        ');'
    );
  }
  for (const [kind, outcome, duration] of [
    ['read_file', 'done', 40],
    ['read_file', 'done', 60],
    ['list_files', 'done', 20],
    ['run_command', 'error', 2400],
    ['mcp', 'denied', 'NULL'],
  ])
    rows.push(
      'INSERT INTO tool_runs(id,created_at,kind,duration_ms,outcome,anonymous,app_version) VALUES(' +
        [id(), now - 3600, "'" + kind + "'", duration, "'" + outcome + "'", 0, "'0.8.0'"].join(',') +
        ');'
    );
  rows.push('COMMIT;');
  sqlite(rows.join('\n'));
}

async function captureScreens({ rpc: request, createWindow, openSurface, root, dataDir }) {
  const folder = process.env.LOCALAGENT_SMOKE_SHOTS;
  if (!folder) return;
  fs.mkdirSync(folder, { recursive: true });
  const bridge = (name, args = {}) => request(name, args, null);
  const database = path.join(dataDir, 'localagent.sqlite');
  const sqlite = (sql) =>
    execFileSync('/usr/bin/sqlite3', ['-bail', '-cmd', '.timeout 5000', database], { input: sql, encoding: 'utf8' });
  const page = (win) => (code) => win.webContents.executeJavaScript(code);
  const settled = (win) =>
    page(win)('new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve(true))))');
  const shoot = async (win, name) => {
    await delay(350);
    await settled(win);
    const image = await win.webContents.capturePage();
    fs.writeFileSync(path.join(folder, name + '.png'), image.toPNG());
  };
  const work = fs.mkdtempSync(path.join(root, 'screens-work-'));
  const skill = path.join(dataDir, 'skills', 'release-notes');
  const config = path.join(dataDir, 'mcp.json');
  const opened = [];
  let seeded;
  try {
    // What Settings shows: one server that runs (the shared MCP fixture), and one skill.
    fs.writeFileSync(
      config,
      JSON.stringify({
        mcpServers: { 'Screens fixture': { command: '/bin/sh', args: [path.join(root, 'fixture-server.sh'), 'modern'] } },
      })
    );
    fs.mkdirSync(skill, { recursive: true });
    fs.writeFileSync(
      path.join(skill, 'SKILL.md'),
      [
        '---',
        'name: release-notes',
        'description: Writes release notes from the commits since the last tag.',
        '---',
        '',
        '# Release notes',
        '',
        'Keep to **what a reader can now do**. The [changelog guide](https://keepachangelog.com) has examples.',
        '',
        '```sh',
        'git log --oneline "$(git describe --tags --abbrev=0)"..HEAD',
        '```',
        '',
      ].join('\n')
    );
    const settings = await openSurface('settings', { tab: 'servers' });
    opened.push(settings);
    const servers = await until(async () => {
      const state = (await bridge('settings.snapshot')).servers;
      return state.rows.find((row) => row.state === 'running');
    }, 'the fixture server to run', 30000);

    // A fresh chat, and the seeded agent chat in a window of its own.
    const fresh = await createWindow({});
    opened.push(fresh);
    await until(() => page(fresh)(has(at('composer-draft'))), 'a fresh chat window');
    const ids = seedAgentChat(dataDir, work);
    const agent = await createWindow({});
    opened.push(agent);
    await until(() => page(agent)(has(at('composer-draft'))), 'a second chat window');
    await request('selectChat', { id: ids.chat }, agent);
    seeded = { id: ids.chat, window: agent };
    await until(() => page(agent)(has(at('run-toggle'))), 'the agent chat and its finished run');

    // Analytics over nothing first, then over the seeded rows.
    sqlite('DELETE FROM generations; DELETE FROM tool_runs;');
    const analytics = await openSurface('analytics');
    opened.push(analytics);
    const analyticsState = () => page(analytics)(one(at('analytics')) + '?.dataset.state');
    await bridge('analytics.refresh');
    await until(async () => (await analyticsState()) === 'empty', 'the empty dashboard');

    const themes = ['light', 'dark'];
    const wear = async (theme) => {
      await bridge('settings.general.setAppearance', { value: theme });
      for (const win of [settings, fresh, agent, analytics])
        await until(
          async () => (await page(win)('document.documentElement.classList.contains("dark")')) === (theme === 'dark'),
          'the ' + theme + ' appearance'
        );
    };
    for (const theme of themes) {
      await wear(theme);
      await shoot(fresh, 'chat-fresh-' + theme);
      await page(fresh)(click(at('generation-button')));
      await until(() => page(fresh)(has(at('chat-settings') + ' ' + at('chat-setting'))), 'the generation popover');
      await shoot(fresh, 'chat-generation-popover-' + theme);
      await page(fresh)(pressEscape);
      await until(async () => !(await page(fresh)(has(at('chat-settings')))), 'the popover to close');
      // The finished run as it is, then opened on its steps, beside the inspector.
      await shoot(agent, 'chat-agent-' + theme);
      const inspect = async (open) => {
        await page(agent)(click(at('run-toggle')));
        await until(async () => (await page(agent)(has(at('tool-call')))) === open, 'the run’s steps');
        agent.webContents.send('localagent:command', 'toggleInspector');
        await until(async () => (await page(agent)(one(at('inspector')) + '.hidden')) === !open, 'the inspector');
      };
      await inspect(true);
      await shoot(agent, 'chat-agent-inspector-' + theme);
      await inspect(false);
      for (const tab of (await bridge('settings.snapshot')).tabs.map((item) => item.id)) {
        await bridge('settings.selectTab', { tab });
        if (tab === 'servers') await bridge('settings.servers.select', { id: servers.id });
        if (tab === 'skills') await bridge('settings.skills.select', { name: 'release-notes' });
        await until(() => page(settings)(has(at('settings-pane', '[data-id="' + tab + '"]'))), 'the ' + tab + ' tab');
        if (tab === 'skills') await until(() => page(settings)(has(at('skill-markdown'))), 'the skill');
        await page(settings)('document.querySelector("main").scrollTop = 0');
        await shoot(settings, 'settings-' + tab + '-' + theme);
        if (tab === 'models') {
          // What every model starts from is inside the first line.
          const defaults = at('models-defaults') + ' ' + at('fold-toggle');
          await page(settings)(click(defaults));
          await until(() => page(settings)(has(at('generation-setting'))), 'the defaults');
          await shoot(settings, 'settings-models-defaults-' + theme);
          await page(settings)(click(defaults));
          await until(async () => !(await page(settings)(has(at('generation-setting')))), 'the defaults to close');
        }
        // A tab longer than the window, at its end too.
        if (await page(settings)('(() => { const main = document.querySelector("main"); return main.scrollHeight > main.clientHeight; })()')) {
          await page(settings)('document.querySelector("main").scrollTop = 1e6');
          await shoot(settings, 'settings-' + tab + '-end-' + theme);
        }
      }
      await shoot(analytics, 'analytics-empty-' + theme);
    }
    seedAnalytics(sqlite);
    await bridge('analytics.refresh');
    await until(async () => (await analyticsState()) === 'content', 'the dashboard over the seeded rows');
    for (const theme of themes) {
      await wear(theme);
      await page(analytics)(one(at('analytics-content')) + '.scrollTop = 0');
      await shoot(analytics, 'analytics-dashboard-' + theme);
      await page(analytics)(one(at('analytics-content')) + '.scrollTop = 1e6');
      await shoot(analytics, 'analytics-dashboard-end-' + theme);
    }
    process.stdout.write('Screens of the real windows were written to ' + folder + '.\n');
  } finally {
    await bridge('settings.general.setAppearance', { value: 'system' }).catch(() => {});
    if (seeded && !seeded.window.isDestroyed()) await request('deleteChat', { id: seeded.id }, seeded.window).catch(() => {});
    sqlite('DELETE FROM generations; DELETE FROM tool_runs;');
    fs.rmSync(config, { force: true });
    fs.rmSync(skill, { recursive: true, force: true });
    for (const win of opened.reverse()) {
      if (win.isDestroyed()) continue;
      const closed = once(win, 'closed');
      win.close();
      await closed;
    }
    fs.rmSync(work, { recursive: true, force: true });
  }
}

module.exports = { captureScreens };
