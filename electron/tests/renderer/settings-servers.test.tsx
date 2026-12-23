import { fireEvent, screen, within } from '@testing-library/react';
import { expect, test } from 'vitest';
import {
  filesystemID,
  githubID,
  noServers,
  selectedServer,
  serverEditor,
  serverImport,
  serverRows,
} from '../../scripts/gallery/settings-fixtures.cjs';
import { settle } from './harness';
import { change, choose, fold, hint, openMenuOf, options, renderSettings, type } from './settings-harness';

const rows = () => screen.getAllByTestId('server-row');
const row = (id: string) => rows().find((node) => node.dataset.id === id) as HTMLElement;
const part = (node: HTMLElement, testid: string) => within(node).getByTestId(testid);

/** What the app holds once a server is opened: it is the selected one, with what there is to know about it. */
const opened = (id: string, details: Partial<typeof selectedServer> = {}) => ({
  servers: {
    rows: serverRows.map((item) => ({ ...item, selected: item.id === id })),
    selected: { ...selectedServer, id, ...details },
  },
});

test('MCP Servers: each line leads with its state, in a shape and in words', async () => {
  const { app } = await renderSettings({ selectedTab: 'servers' });
  expect(rows().map((node) => [node.dataset.status, part(node, 'server-status').textContent])).toEqual([
    ['running', 'Running · 3 tools'],
    ['failed', 'Failed'],
    ['starting', 'Starting…'],
    ['off', 'Switched off'],
    ['failed', 'Not supported'],
  ]);
  expect(rows().map((node) => node.querySelector('[data-mark]')?.getAttribute('data-mark'))).toEqual([
    'running',
    'failed',
    'starting',
    'off',
    'failed',
  ]);
  expect(part(row(githubID), 'server-status').className).toContain('text-destructive');
  expect(part(row(filesystemID), 'server-status').className).not.toContain('text-destructive');
  // Why one failed is read without opening it.
  expect(part(row(githubID), 'fold-detail').textContent).toBe(
    'FailedThe server stopped before it answered (exit code 1).'
  );
  // Only a server that is starting spins.
  expect(rows().map((node) => within(node).queryByRole('img', { name: 'Starting' }) !== null)).toEqual([
    false,
    false,
    true,
    false,
    false,
  ]);
  // An entry the app cannot start has no switch.
  expect(rows().map((node) => within(node).queryByRole('switch', { name: /^Use / })?.getAttribute('aria-checked') ?? null)).toEqual([
    'true',
    'true',
    'true',
    'false',
    null,
  ]);
  // The switch works on a line that is closed, and does not open it.
  fireEvent.click(within(row(githubID)).getByRole('switch', { name: 'Use github' }));
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.servers.setEnabled', args: { id: githubID, on: false } }]);
  expect(screen.getByTestId('servers-list').textContent).toContain(
    'A server is a program on this Mac that LocalAgent starts.'
  );
});

test('MCP Servers: a server opens in place, one at a time, and closes again', async () => {
  const { app } = await renderSettings({ selectedTab: 'servers' });
  const isOpen = () => rows().map((node) => part(node, 'fold-toggle').getAttribute('aria-expanded') === 'true');
  expect(isOpen()).toEqual([true, false, false, false, false]);
  expect(row(filesystemID).contains(screen.getByTestId('server-detail'))).toBe(true);
  await fold(row(githubID));
  await fold(row(filesystemID));
  expect(app.calls).toEqual([
    { command: 'settings.servers.select', args: { id: githubID } },
    { command: 'settings.servers.select', args: {} },
  ]);
  await change(app, opened(githubID));
  expect(isOpen()).toEqual([false, true, false, false, false]);
  expect(row(githubID).contains(screen.getByTestId('server-detail'))).toBe(true);
  await change(app, { servers: { rows: serverRows.map((item) => ({ ...item, selected: false })), selected: undefined } });
  expect(isOpen()).toEqual([false, false, false, false, false]);
  expect(screen.queryByTestId('server-detail')).toBeNull();
});

test('MCP Servers: one that failed opens on why, what it wrote, and what can be done', async () => {
  const { app } = await renderSettings({
    selectedTab: 'servers',
    ...opened(githubID, { toolsMessage: 'Test the server to see its tools.', tools: [], unlisted: [] }),
  });
  const failed = row(githubID);
  expect(part(failed, 'server-failure').textContent).toBe('The server stopped before it answered (exit code 1).');
  // Said once: the line itself no longer has the reason.
  expect(part(failed, 'fold-detail').textContent).toBe('Failed');
  expect(part(failed, 'server-change-notice').textContent).toBe(
    'Its tools ask again, because what it starts was changed.'
  );
  const output = part(failed, 'server-error-output');
  expect(output.tagName).toBe('PRE');
  expect(output.textContent?.split('\n')).toHaveLength(3);
  expect(await hint(output)).toBe('The last lines the server wrote to its error stream. They are not saved.');
  // Trying again is the test, so there is no second button for it, nor a line that asks for one.
  expect(within(failed).queryByTestId('server-test')).toBeNull();
  expect(within(failed).queryByTestId('server-tools-message')).toBeNull();
  fireEvent.click(within(failed).getByRole('button', { name: 'Try Again' }));
  fireEvent.click(within(failed).getByRole('button', { name: 'Copy Details' }));
  fireEvent.click(within(failed).getByRole('button', { name: 'Edit…' }));
  await settle();
  expect(app.calls).toEqual([
    { command: 'settings.servers.tryAgain', args: { id: githubID } },
    { command: 'settings.servers.copyDetails', args: { id: githubID } },
    { command: 'settings.servers.edit', args: { id: githubID } },
  ]);

  // The app has nothing to say about an entry it cannot start but why, so opening it asks the app for nothing.
  app.calls.length = 0;
  const unusable = rows()[4];
  await fold(unusable);
  expect(app.calls).toEqual([]);
  expect(part(unusable, 'server-failure').textContent).toContain('does not connect to web addresses');
  expect(within(unusable).queryByRole('button', { name: 'Try Again' })).toBeNull();
  expect(within(unusable).queryByTestId('server-detail')).toBeNull();
  fireEvent.click(within(unusable).getByRole('button', { name: 'Copy Details' }));
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.servers.copyDetails', args: { id: unusable.dataset.id } }]);
  await fold(unusable);
  expect(within(unusable).queryByTestId('server-failure')).toBeNull();
});

test('MCP Servers: the ways to add one, the file they are in, and what the last thing came to', async () => {
  const { app } = await renderSettings({
    selectedTab: 'servers',
    servers: { notice: 'The path was copied.', error: 'The server could not be saved.' },
  });
  expect(screen.queryByTestId('servers-setup')).toBeNull();
  expect(screen.getByTestId('servers-notice').textContent).toBe('The path was copied.');
  expect(screen.getByTestId('servers-error').textContent).toBe('The server could not be saved.');
  const add = () => screen.getByRole('button', { name: 'Add' });
  const file = () => screen.getByRole('button', { name: 'The file mcp.json' });
  expect((await openMenuOf(add())).map((item) => item.textContent)).toEqual([
    'Paste from ClipboardJSON from a README, or a command line',
    'Use a Coding AgentCopies a prompt for Claude Code or Codex',
    'Fill In a Form…A name, a command and its arguments',
  ]);
  fireEvent.keyDown(screen.getByRole('menu'), { key: 'Escape' });
  await settle();
  for (const name of [/^Paste/, /^Use a Coding Agent/, /^Fill In a Form…/]) await choose(add(), name);
  // Where the file is heads the menu of what is done with it.
  await openMenuOf(file());
  expect(screen.getByTestId('list-path').textContent).toBe('~/Library/Application Support/LocalAgent Electron/mcp.json');
  fireEvent.keyDown(screen.getByRole('menu'), { key: 'Escape' });
  await settle();
  for (const name of ['Reveal mcp.json in Finder', 'Copy Path']) await choose(file(), name);
  expect(app.names()).toEqual([
    'settings.servers.paste',
    'settings.servers.copyAgentPrompt',
    'settings.servers.add',
    'settings.servers.revealFile',
    'settings.servers.copyPath',
  ]);

  // With no servers, the ways in are the card: a headline, a sentence and a button for each.
  await change(app, { servers: { ...noServers, notice: undefined, error: undefined } });
  const empty = screen.getByTestId('servers-setup');
  expect(empty.textContent).toContain('No servers yet.');
  expect(empty.textContent).toContain('Three ways to add a server:');
  expect(within(empty).getAllByRole('button').map((button) => button.textContent)).toEqual([
    'Paste from Clipboard',
    'Use a Coding Agent',
    'Fill In a Form…',
  ]);
  expect(within(empty).getByRole('button', { name: 'Paste from Clipboard' }).dataset.size).toBe('lg');
  fireEvent.click(within(empty).getByRole('button', { name: 'Fill In a Form…' }));
  await settle();
  expect(app.names().at(-1)).toBe('settings.servers.add');
  // They are not said twice, and the file is still at hand.
  expect(screen.queryByRole('button', { name: 'Add' })).toBeNull();
  expect((await openMenuOf(file())).map((item) => item.textContent)).toEqual(['Reveal mcp.json in Finder', 'Copy Path']);
  expect(screen.queryByTestId('server-row')).toBeNull();
  expect(screen.queryByTestId('server-detail')).toBeNull();
});

test('MCP Servers: a file that cannot be read is said at the top, with the way to it', async () => {
  const { app } = await renderSettings({
    selectedTab: 'servers',
    servers: { fileProblem: 'The file is not valid JSON: unexpected character "}" at line 14, column 3.' },
  });
  const banner = screen.getByTestId('servers-file-problem');
  expect(banner.textContent).toContain('mcp.json could not be read');
  expect(banner.textContent).toContain('line 14, column 3');
  expect(banner.textContent).toContain('The servers from the last good read stay in use');
  fireEvent.click(within(banner).getByRole('button', { name: 'Reveal mcp.json in Finder' }));
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.servers.revealFile', args: {} }]);
  // The servers of the last good read stay listed.
  expect(rows()).toHaveLength(5);
});

test('MCP Servers: the opened server, its tools and what may be done with it', async () => {
  const { app } = await renderSettings({ selectedTab: 'servers' });
  const detail = screen.getByTestId('server-detail');
  expect(detail.textContent).toContain('Commandnpx');
  expect(within(detail).getAllByTestId('server-argument').map((node) => node.textContent)).toEqual([
    '-y',
    '@modelcontextprotocol/server-filesystem',
    '/Users/me/Documents',
  ]);
  // The names of its variables, never their values.
  expect(detail.textContent).toContain('EnvironmentAPI_TOKEN, LOG_LEVEL');
  expect(within(detail).getByTestId('server-split-note').textContent).toBe(
    'The command line was split into a program and 3 arguments.'
  );
  expect(within(detail).queryByRole('img', { name: 'Testing' })).toBeNull();
  fireEvent.click(within(detail).getByRole('button', { name: 'Restart' }));
  fireEvent.click(within(detail).getByRole('button', { name: 'Edit…' }));
  fireEvent.click(within(detail).getByRole('button', { name: 'Remove…' }));

  const tools = screen.getAllByTestId('server-tool');
  expect(tools.map((tool) => tool.dataset.id)).toEqual(['read_file', 'list_directory', 'write_file']);
  // A line has the tool's title, or its name if it has none, and what it does as far as that fits.
  expect(tools[0].textContent).toMatch(/^Read FileRead the complete contents/);
  expect(tools[1].textContent).toMatch(/^list_directoryList a folder\./);
  // The name a model calls it by, and all of what it does, are in its tooltip.
  expect(await hint(within(tools[0]).getByText('Read File').parentElement as HTMLElement)).toMatch(
    /^read_fileRead the complete contents .* cannot be read\.$/
  );
  const permission = (name: string) => screen.getByRole('combobox', { name: 'Permission for ' + name }) as HTMLButtonElement;
  expect(permission('read_file').textContent).toBe('Always Allow');
  expect(permission('list_directory').textContent).toBe('Ask First');
  // A tool that is not offered has no permission to set.
  expect(permission('write_file').disabled).toBe(true);
  const offer = screen.getByRole('switch', { name: 'Offer write_file' });
  expect(offer.getAttribute('aria-checked')).toBe('false');
  expect(await hint(offer.parentElement as HTMLElement)).toBe(
    'A tool that is switched off is never offered to a model. A call asks first unless its tool is set to Always Allow.'
  );
  fireEvent.click(permission('list_directory'));
  await settle();
  expect(options()).toEqual(['Ask First', 'Always Allow']);
  fireEvent.click(screen.getByRole('option', { name: 'Always Allow' }));
  await settle();
  fireEvent.click(screen.getByRole('switch', { name: 'Offer read_file' }));
  const unlisted = screen.getByTestId('server-unlisted');
  expect(within(unlisted).getByRole('heading').textContent).toBe('Set to always allow, no longer offered by the server');
  expect(unlisted.textContent).toContain('move_file');
  fireEvent.click(within(unlisted).getByRole('button', { name: 'Revoke' }));
  await settle();
  expect(app.calls).toEqual([
    { command: 'settings.servers.test', args: { id: filesystemID } },
    { command: 'settings.servers.edit', args: { id: filesystemID } },
    { command: 'settings.servers.remove', args: { id: filesystemID } },
    { command: 'settings.servers.setToolPermission', args: { id: filesystemID, tool: 'list_directory', mode: 'alwaysAllow' } },
    { command: 'settings.servers.setToolOffered', args: { id: filesystemID, tool: 'read_file', on: false } },
    { command: 'settings.servers.setToolPermission', args: { id: filesystemID, tool: 'move_file', mode: 'ask' } },
  ]);
  expect(screen.getByTestId('server-context-cost').textContent).toBe('About 214 tokens in every prompt (approximate)');
  expect(screen.getByTestId('server-statistics').textContent).toBe(
    '12 calls since the app was launched, 2 failed. Median duration 1.2 s.'
  );

  // A server that has not been asked for its tools, while it is being asked.
  await change(app, {
    servers: {
      selected: {
        ...selectedServer,
        arguments: [],
        variableNames: [],
        splitNote: undefined,
        testLabel: 'Test',
        canTest: false,
        testing: true,
        tools: [],
        toolsMessage: 'Test the server to see its tools.',
        contextCost: undefined,
        unlisted: [],
        statistics: undefined,
      },
    },
  });
  const quiet = screen.getByTestId('server-detail');
  expect((within(quiet).getByRole('button', { name: 'Test' }) as HTMLButtonElement).disabled).toBe(true);
  expect(within(quiet).getByRole('img', { name: 'Testing' })).toBeTruthy();
  expect(within(quiet).queryByTestId('server-argument')).toBeNull();
  expect(within(quiet).queryByTestId('server-variables')).toBeNull();
  expect(screen.getByTestId('server-tools-message').textContent).toBe('Test the server to see its tools.');
  expect(screen.queryByTestId('server-tool')).toBeNull();
  expect(screen.queryByTestId('server-unlisted')).toBeNull();
  expect(screen.queryByTestId('server-statistics')).toBeNull();
  expect(screen.queryByTestId('server-context-cost')).toBeNull();
});

test('MCP Servers: the form is the app’s draft, sent as it is typed', async () => {
  const { app } = await renderSettings({ selectedTab: 'servers' });
  expect(screen.queryByRole('dialog')).toBeNull();
  await change(app, { servers: { editor: serverEditor } });
  const sheet = screen.getByRole('dialog', { name: 'Edit Server' });
  const name = within(sheet).getByLabelText('Name') as HTMLInputElement;
  const command = within(sheet).getByLabelText('Command') as HTMLInputElement;
  expect(name.value).toBe('filesystem');
  expect(command.value).toBe('npx');
  expect(command.placeholder).toBe('npx -y @example/server /path');
  expect(sheet.textContent).toContain('The command is one program.');
  expect(sheet.textContent).toContain('Each row is one argument, passed to the program exactly as written.');
  expect(sheet.textContent).toContain('Values are stored unencrypted in the file mcp.json');
  const argumentFields = () => within(sheet).getAllByPlaceholderText('Argument') as HTMLTextAreaElement[];
  expect(argumentFields().map((field) => field.value)).toEqual([
    '-y',
    '@modelcontextprotocol/server-filesystem',
    '/Users/me/Documents',
  ]);
  expect((within(sheet).getAllByPlaceholderText('NAME') as HTMLInputElement[]).map((field) => field.value)).toEqual([
    'API_TOKEN',
    'LOG_LEVEL',
  ]);
  expect((within(sheet).getAllByPlaceholderText('value') as HTMLInputElement[])[0].value).toBe('example-token-value');
  expect(within(sheet).queryByTestId('server-editor-message')).toBeNull();

  type(name, 'files');
  type(command, 'node server.js');
  type(argumentFields()[2], '/Users/me/My Documents');
  type(within(sheet).getAllByPlaceholderText('NAME')[1], 'LEVEL');
  type(within(sheet).getAllByPlaceholderText('value')[1], 'info');
  fireEvent.click(within(sheet).getAllByRole('button', { name: 'Remove' })[0]);
  fireEvent.click(within(sheet).getAllByRole('button', { name: 'Remove' })[4]);
  fireEvent.click(within(sheet).getByRole('button', { name: 'Add Argument' }));
  fireEvent.click(within(sheet).getByRole('button', { name: 'Add Variable' }));
  await settle();
  const [, , third] = serverEditor.arguments;
  const [, second] = serverEditor.variables;
  expect(app.calls).toEqual([
    { command: 'settings.servers.editor.setName', args: { text: 'files' } },
    { command: 'settings.servers.editor.setCommand', args: { text: 'node server.js' } },
    { command: 'settings.servers.editor.setArgument', args: { id: third.id, text: '/Users/me/My Documents' } },
    { command: 'settings.servers.editor.setVariable', args: { id: second.id, name: 'LEVEL' } },
    { command: 'settings.servers.editor.setVariable', args: { id: second.id, value: 'info' } },
    { command: 'settings.servers.editor.removeArgument', args: { id: serverEditor.arguments[0].id } },
    { command: 'settings.servers.editor.removeVariable', args: { id: second.id } },
    { command: 'settings.servers.editor.addArgument', args: {} },
    { command: 'settings.servers.editor.addVariable', args: {} },
  ]);

  // The app's draft comes back with the rows it now has. The field being typed in keeps its own text.
  const value = within(sheet).getAllByPlaceholderText('value')[0] as HTMLInputElement;
  type(value, 'new-secret');
  await change(app, {
    servers: {
      editor: {
        ...serverEditor,
        name: 'files',
        arguments: [
          serverEditor.arguments[1],
          { ...serverEditor.arguments[2], text: '/Users/me/My Documents' },
          { id: 'NEW-ARGUMENT', text: '' },
        ],
        message: 'Give the server a command.',
      },
    },
  });
  expect(argumentFields().map((field) => field.value)).toEqual([
    '@modelcontextprotocol/server-filesystem',
    '/Users/me/My Documents',
    '',
  ]);
  expect(value.value).toBe('new-secret');
  expect(within(sheet).getByTestId('server-editor-message').textContent).toBe('Give the server a command.');
});

test('MCP Servers: Return saves the form, Escape cancels it, and a click outside does neither', async () => {
  const { app } = await renderSettings({ selectedTab: 'servers', servers: { editor: serverEditor } });
  const sheet = screen.getByRole('dialog', { name: 'Edit Server' });
  fireEvent.pointerDown(document.body);
  fireEvent.click(document.body);
  await settle();
  expect(app.calls).toEqual([]);
  fireEvent.keyDown(within(sheet).getByLabelText('Name'), { key: 'Enter' });
  // In an argument, Return saves too; with Option or Shift it is a new line.
  const argument = within(sheet).getAllByPlaceholderText('Argument')[0];
  fireEvent.keyDown(argument, { key: 'Enter', altKey: true });
  fireEvent.keyDown(argument, { key: 'Enter', shiftKey: true });
  fireEvent.keyDown(argument, { key: 'Enter' });
  // On a button, Return presses the button and nothing else.
  fireEvent.keyDown(within(sheet).getByRole('button', { name: 'Add Argument' }), { key: 'Enter' });
  await settle();
  expect(app.names()).toEqual(['settings.servers.editor.save', 'settings.servers.editor.save']);
  fireEvent.click(within(sheet).getByRole('button', { name: 'Save' }));
  fireEvent.click(within(sheet).getByRole('button', { name: 'Cancel' }));
  fireEvent.keyDown(sheet, { key: 'Escape' });
  await settle();
  expect(app.names().slice(2)).toEqual([
    'settings.servers.editor.save',
    'settings.servers.editor.cancel',
    'settings.servers.editor.cancel',
  ]);
  // The sheet stays until the app has let the draft go, and a new one starts with new fields.
  expect(screen.getByRole('dialog')).toBeTruthy();
  type(within(sheet).getByLabelText('Name'), 'left behind');
  await change(app, { servers: { editor: undefined } });
  await change(app, {
    servers: { editor: { title: 'Add Server', isNew: true, name: '', command: '', arguments: [], variables: [] } },
  });
  const fresh = screen.getByRole('dialog', { name: 'Add Server' });
  expect((within(fresh).getByLabelText('Name') as HTMLInputElement).value).toBe('');
  expect(within(fresh).queryByPlaceholderText('Argument')).toBeNull();
});

test('MCP Servers: the paste sheet shows what the text is understood as', async () => {
  const { app } = await renderSettings({ selectedTab: 'servers', servers: { import: serverImport } });
  const sheet = screen.getByRole('dialog', { name: 'Add Pasted Servers' });
  expect(sheet.textContent).toContain('Paste what you copied:');
  expect(sheet.textContent).toContain('{"mcpServers": {"files": {"command": "npx"');
  const field = within(sheet).getByRole('textbox', { name: 'Pasted text' }) as HTMLTextAreaElement;
  expect(field.value).toBe(serverImport.text);
  expect(within(sheet).getByTestId('server-import-summary').textContent).toBe('2 servers understood, 1 skipped');
  const understood = within(sheet).getAllByTestId('server-import-server');
  // The command and its arguments are two spaces apart, so an argument with a space in it can be told.
  expect(understood[0].textContent).toBe('filesnpx  -y  @example/server  /pathVariables: API_TOKEN');
  expect(understood[1].textContent).toBe(
    'server-filesystem (name made from the command)npx  -y  @modelcontextprotocol/server-filesystem  /Users/me/DocumentsReplaces the server of the same name.'
  );
  expect(within(sheet).getByTestId('server-import-skipped').textContent).toBe(
    'remote: LocalAgent starts servers as local programs and does not connect to web addresses.'
  );
  expect(within(sheet).queryByTestId('server-import-report')).toBeNull();

  type(field, 'npx -y @example/other');
  // In the text Return is a new line; ⌘Return adds, as the button does.
  fireEvent.keyDown(field, { key: 'Enter' });
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.servers.import.setText', args: { text: 'npx -y @example/other' } }]);
  fireEvent.keyDown(field, { key: 'Enter', metaKey: true });
  fireEvent.click(within(sheet).getByRole('button', { name: 'Add' }));
  await settle();
  expect(app.names().slice(1)).toEqual(['settings.servers.import.add', 'settings.servers.import.add']);

  // Added: the app empties the text and says what happened. Nothing is left to add.
  await change(app, {
    servers: {
      import: {
        text: '',
        importing: false,
        canAdd: false,
        preview: { summary: 'Nothing to read yet.', understood: false, servers: [], skipped: [] },
        report: { summary: 'Added 1 server: files.', notes: ['remote: not a local program.'] },
        error: 'One server could not be saved.',
      },
    },
  });
  expect(field.value).toBe('');
  expect(within(sheet).getByTestId('server-import-report').textContent).toBe(
    'Added 1 server: files.remote: not a local program.'
  );
  expect(within(sheet).getByTestId('server-import-error').textContent).toBe('One server could not be saved.');
  expect((within(sheet).getByRole('button', { name: 'Add' }) as HTMLButtonElement).disabled).toBe(true);
  fireEvent.keyDown(within(sheet).getByRole('button', { name: 'Done' }), { key: 'Enter', metaKey: true });
  await settle();
  expect(app.sent('settings.servers.import.add')).toHaveLength(2);
  fireEvent.click(within(sheet).getByRole('button', { name: 'Done' }));
  fireEvent.keyDown(sheet, { key: 'Escape' });
  await settle();
  expect(app.names().slice(-2)).toEqual(['settings.servers.import.done', 'settings.servers.import.done']);
});

test('MCP Servers: removing a server is asked about first', async () => {
  const { app } = await renderSettings({ selectedTab: 'servers' });
  expect(screen.queryByRole('alertdialog')).toBeNull();
  await change(app, {
    servers: {
      removal: {
        id: filesystemID,
        name: 'filesystem',
        title: 'Remove "filesystem"?',
        message: "Its tools' permissions are removed with it. This cannot be undone.",
      },
    },
  });
  const dialog = screen.getByRole('alertdialog');
  expect(within(dialog).getByRole('heading').textContent).toBe('Remove "filesystem"?');
  expect(dialog.textContent).toContain("Its tools' permissions are removed with it. This cannot be undone.");
  fireEvent.keyDown(dialog, { key: 'Escape' });
  fireEvent.click(within(dialog).getByRole('button', { name: 'Remove Server' }));
  await settle();
  expect(app.names()).toEqual(['settings.servers.cancelRemoval', 'settings.servers.confirmRemoval']);
  // What was asked stays readable while the question closes.
  await change(app, { servers: { removal: undefined, rows: serverRows.slice(1) } });
  expect(screen.queryByRole('alertdialog', { hidden: true })?.textContent ?? 'Remove "filesystem"?').toContain(
    'Remove "filesystem"?'
  );
});
