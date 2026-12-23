import { act, fireEvent, screen, within } from '@testing-library/react';
import { expect, test } from 'vitest';
import { hasBlockingOverlay, tooltipRects } from '@/lib/native-overlays';
import { setAppearance } from '@/lib/theme';
import { Composer } from '@/surfaces/chat/composer';
import { Confirmations } from '@/surfaces/chat/confirmations';
import { EmptyState } from '@/surfaces/chat/empty-state';
import { ModelPicker } from '@/surfaces/chat/model-picker';
import { Sidebar } from '@/surfaces/chat/sidebar';
import { repeatsSubject } from '@/surfaces/chat/tool-calls';
import { Toolbar } from '@/surfaces/chat/toolbar';
import { Transcript } from '@/surfaces/chat/transcript';
import type { DiffLine } from '@/surfaces/chat/types';
import { agent, assistant, call, chat, file, inspector, permission, user } from '../../scripts/gallery/fixtures.cjs';
import { renderChat, settle } from './harness';

const tooLarge = {
  title: 'This model is too large for this Mac',
  message: 'It needs more memory than there is.',
  confirm: 'Load Anyway',
  cancel: 'Cancel',
  fit: 'tooLarge' as const,
};

const transcript = <Transcript messagesRef={{ current: null }} />;
const composer = <Composer pickerOpen={false} onPickerOpenChange={() => {}} />;
const pointerDown = (node: Element) =>
  fireEvent.pointerDown(node, { button: 0, ctrlKey: false, pointerType: 'mouse' });

test('model text reaches the page as text, never as markup', async () => {
  const hostile = '<img src=x onerror="window.pwned = true"> and <script>window.pwned = true</script>';
  const { container } = await renderChat(
    transcript,
    chat({
      messages: [
        user(hostile),
        assistant(hostile + '\n\n```html\n<b onclick="x()">bold</b>\n```', {
          thinking: hostile,
          showsThinking: true,
          error: hostile,
          calls: [call('read_file', hostile, 'Done', { output: hostile })],
        }),
      ],
      rendersHTML: false,
    })
  );
  expect(container.querySelector('img, script, b, iframe')).toBeNull();
  expect(screen.getByTestId('message-text').textContent).toBe(hostile);
  expect(screen.getByTestId('message-markdown').textContent).toContain('<img src=x onerror=');
  expect(screen.getByTestId('code-source').textContent).toBe('<b onclick="x()">bold</b>');
  expect((window as { pwned?: boolean }).pwned).toBeUndefined();
});

test('Markdown from the shared parser is drawn as headings, tables, lists and highlighted code', async () => {
  const text = ['## Title', '| A | B |\n| :-- | --: |\n| 1 | 2 |', '- one\n- two', '```swift\nlet x = 1\n```', 'See [docs](https://example.org/a) and `code`.'].join('\n\n');
  const { app } = await renderChat(transcript, chat({ messages: [assistant(text)] }));
  const body = screen.getByTestId('message-markdown');
  expect(body.querySelector('h2')?.textContent).toBe('Title');
  expect(body.querySelectorAll('tbody tr')).toHaveLength(1);
  expect(body.querySelector('td.text-right')?.textContent).toBe('2');
  expect(body.querySelectorAll('li')).toHaveLength(2);
  expect(body.querySelector('[data-syntax="keyword"]')?.textContent).toBe('let');
  // A link is a button that asks the app; there is no href for Chromium to follow.
  expect(body.querySelector('a')).toBeNull();
  const link = within(body).getByRole('link', { name: 'docs' });
  fireEvent.click(link);
  expect(app.sent('openLink')).toEqual([{ url: 'https://example.org/a' }]);
});

test('an HTML block offers Page, Text and Code, and only Page reserves a slot for the native view', async () => {
  const html = '<h3>Offline preview</h3>';
  const { env } = await renderChat(transcript, chat({ messages: [assistant('```html\n' + html + '\n```')] }));
  const slot = screen.getByTestId('page-slot');
  expect(slot.textContent).toBe('');
  expect(slot.style.height).toBe('240px');
  const id = slot.dataset.pageId as string;
  act(() => env.overlays.result(id, 73, false));
  expect(screen.getByTestId('page-slot').style.height).toBe('73px');
  fireEvent.click(screen.getByTestId('html-mode-code'));
  expect(screen.queryByTestId('page-slot')).toBeNull();
  expect(screen.getByTestId('code-source').textContent).toBe(html);
  expect(env.htmlChoices.get(id)).toBe('code');
  fireEvent.click(screen.getByTestId('html-mode-text'));
  await settle();
  expect(screen.getByTestId('html-text').textContent).toBe('Offline preview');
  fireEvent.click(screen.getByTestId('html-mode-page'));
  expect(screen.getByTestId('page-slot').style.height).toBe('73px');
  act(() => env.overlays.result(id, 0, true));
  expect(screen.getByTestId('page-slot').textContent).toBe('This HTML page could not be displayed safely.');
});

const diff: DiffLine[] = [
  { kind: 'fileHeader', text: '--- a/Reader.swift' },
  { kind: 'fileHeader', text: '+++ b/Reader.swift' },
  { kind: 'hunkHeader', text: '@@ -1,2 +1,2 @@' },
  { kind: 'removed', text: '-let data = try! Data(contentsOf: url)' },
  { kind: 'added', text: '+let data = try Data(contentsOf: url)' },
  { kind: 'context', text: '' },
];

test('a diff prompt shows each line by kind and answers with the decision chosen', async () => {
  const waiting = call('edit_file', 'Reader.swift', 'Needs permission', {
    permission: permission('diff', {
      title: 'Change this file?',
      subject: 'Reader.swift',
      summary: '+1 −1 lines',
      explanation: 'Stops asking in this folder.',
      alwaysLabel: 'Always Allow in This Folder',
      lines: diff,
      truncated: true,
      truncatedNotice: 'This diff is too long to show in full. The counts above cover the whole change.',
      caution: 'This cannot be undone.',
    }),
  });
  const { app } = await renderChat(transcript, agent({ messages: [user('Fix it'), assistant('', { calls: [waiting] })] }));
  const prompt = screen.getByTestId('permission-prompt');
  expect(prompt.dataset.permission).toBe(waiting.id);
  expect(prompt.dataset.kind).toBe('diff');
  expect(prompt.textContent).toContain('Change this file?');
  expect(screen.getByTestId('permission-summary').textContent).toBe('+1 −1 lines');
  expect(screen.getByTestId('permission-subject').textContent).toBe('Reader.swift');
  expect(prompt.textContent).toContain('This cannot be undone.');
  expect(prompt.textContent).toContain('This diff is too long to show in full.');
  // The prompt is its call's row while it waits, and the only thing in the transcript with an edge.
  expect(screen.getByTestId('tool-call').contains(prompt)).toBe(true);
  expect(screen.getByTestId('tool-call').dataset.state).toBe('awaitingPermission');
  expect(prompt.className).toContain('border-warning');
  expect(screen.queryByTestId('tool-call-toggle')).toBeNull();
  // The file is named over the diff: the diff's own two lines for it are not said as well.
  const lines = [...prompt.querySelectorAll('[data-diff]')];
  expect(lines.map((line) => line.getAttribute('data-diff'))).toEqual(['hunkHeader', 'removed', 'added', 'context']);
  expect(lines[1].textContent).toBe('-let data = try! Data(contentsOf: url)');
  expect(lines[1].className).toContain('text-destructive');
  expect(lines[2].className).toContain('text-success');
  expect(lines[3].textContent).toBe(' '); // an empty line keeps its height
  fireEvent.pointerMove(screen.getByTestId('permission-always-allow'));
  await settle();
  expect(screen.getByRole('tooltip').textContent).toBe('Stops asking in this folder.');
  for (const [button, decision] of [
    ['permission-deny', 'deny'],
    ['permission-always-allow', 'alwaysAllow'],
    ['permission-allow-once', 'allowOnce'],
  ]) {
    fireEvent.click(screen.getByTestId(button));
    await settle();
    expect(app.sent('answerPermission').at(-1)).toMatchObject({ id: waiting.id, decision });
  }
});

test('a diff that names any other file than the one asked about shows that line', () => {
  const header = (text: string): DiffLine => ({ kind: 'fileHeader', text });
  expect(repeatsSubject(header('--- a/Reader.swift'), 'Reader.swift')).toBe(true);
  expect(repeatsSubject(header('+++ b/Reader.swift'), 'Reader.swift')).toBe(true);
  // A new file is made from nothing. One that is deleted leaves nothing, which is worth saying.
  expect(repeatsSubject(header('--- /dev/null'), 'Reader.swift')).toBe(true);
  expect(repeatsSubject(header('+++ /dev/null'), 'Reader.swift')).toBe(false);
  expect(repeatsSubject(header('--- a/Other.swift'), 'Reader.swift')).toBe(false);
  expect(repeatsSubject(header('+++ b/Reader.swift.bak'), 'Reader.swift')).toBe(false);
  expect(repeatsSubject({ kind: 'removed', text: '--- a/Reader.swift' }, 'Reader.swift')).toBe(false);
});

test('a command prompt shows the command, and a prompt with no "always" choice offers none', async () => {
  const waiting = call('run_command', 'rm -rf .build', 'Needs permission', {
    permission: permission('command', {
      title: 'Run this command?',
      subject: '~/project',
      summary: 'Stops after 2 minutes',
      detail: 'rm -rf .build',
    }),
  });
  await renderChat(transcript, agent({ messages: [assistant('', { calls: [waiting] })] }));
  expect(screen.getByTestId('permission-prompt').dataset.kind).toBe('command');
  expect(screen.getByTestId('permission-detail').textContent).toBe('rm -rf .build');
  expect(screen.getByTestId('permission-subject').textContent).toBe('~/project');
  expect(screen.queryByTestId('permission-always-allow')).toBeNull();
  expect(screen.getByTestId('permission-deny')).toBeTruthy();
  expect(screen.getByTestId('permission-allow-once')).toBeTruthy();
});

test('a tool call is one line, opens to its arguments and output, and stays open as the row updates', async () => {
  const done = call('run_command', 'swift test', 'Done', {
    server: 'builder',
    duration: '14.2 s',
    arguments: [
      { name: 'command', value: 'swift test' },
      { name: 'folder', value: '~/importer' },
    ],
    output: '42 tests passed',
  });
  const reply = assistant('', { calls: [done], summary: '1 tool call · 14.2 s' });
  const { app } = await renderChat(transcript, agent({ messages: [reply] }));
  const row = screen.getByTestId('tool-call');
  expect(row.dataset.kind).toBe('server');
  expect(screen.getByTestId('tool-call-server').textContent).toBe('builder');
  // A server's tool has the name its server gave it.
  expect(screen.getByTestId('tool-call-name').textContent).toBe('run_command');
  // That it went as it should is said to assistive technology; on screen the time it took is enough.
  const status = screen.getByTestId('tool-call-status');
  expect(status.textContent).toBe('Done · 14.2 s');
  expect(within(status).getByText('Done').className).toContain('sr-only');
  expect(status.querySelector('svg')).toBeNull();
  expect(row.textContent).not.toContain('42 tests passed');
  fireEvent.click(screen.getByTestId('tool-call-toggle'));
  const details = screen.getByTestId('tool-call-details');
  expect(details.textContent).toContain('42 tests passed');
  // Every argument, also the one the line shows: a narrow window cuts it there.
  expect(within(details).getAllByRole('heading').map((heading) => heading.textContent)).toEqual([
    'command',
    'folder',
    'Output',
  ]);
  app.set(agent({ messages: [{ ...reply, summary: '1 tool call · 14.3 s' }] }));
  await settle();
  expect(screen.getByTestId('tool-call').textContent).toContain('42 tests passed');
  expect(screen.getByTestId('message-summary').textContent).toBe('1 tool call · 14.3 s');
});

test('one of the app’s own tools is called by what it does, in the app’s words', async () => {
  const calls = [call('read_file', 'Reader.swift', 'Done'), call('run_command', 'swift build', 'Error', { duration: '3 s' })];
  await renderChat(transcript, agent({ messages: [assistant('', { calls })] }));
  expect(screen.getAllByTestId('tool-call-name').map((name) => name.textContent)).toEqual(['Read', 'Run']);
  // One that went wrong says so for all to see.
  const failed = screen.getAllByTestId('tool-call-status')[1];
  expect(within(failed).getByText('Error').className).not.toContain('sr-only');
  expect(failed.querySelector('svg')?.getAttribute('class')).toContain('text-destructive');
});

test('a row whose snapshot did not change is not drawn again when another row streams', async () => {
  const question = user('Question');
  const first = assistant('A finished answer.');
  const streaming = assistant('One', { streaming: true });
  const { app } = await renderChat(transcript, chat({ messages: [question, first, streaming] }));
  const rows = () => screen.getAllByTestId('message');
  const [questionNode, firstNode] = rows();
  const paragraph = firstNode.querySelector('p');
  app.set(chat({ messages: [question, first, { ...streaming, text: 'One token more' }] }));
  await settle();
  expect(rows()[0]).toBe(questionNode);
  expect(rows()[1].querySelector('p')).toBe(paragraph);
  expect(rows()[2].textContent).toContain('One token more');
});

test('a response that is still arriving shows a spinner, beside its live speed once there is one', async () => {
  const streaming = assistant('One', { streaming: true, stats: undefined, canCopy: false });
  const { app } = await renderChat(transcript, chat({ messages: [user('Question'), streaming] }));
  const reply = () => screen.getAllByTestId('message')[1];
  expect(reply().querySelector('.animate-spin')).toBeTruthy();
  app.set(chat({ messages: [user('Question'), { ...streaming, speed: '44.0 tok/s' }] }));
  await settle();
  expect(reply().querySelector('.animate-spin')).toBeTruthy();
  expect(reply().textContent).toContain('44.0 tok/s');
  // Finished: the spinner goes, and the stats line takes the speed's place.
  app.set(chat({ messages: [user('Question'), assistant('One and done.')] }));
  await settle();
  expect(reply().querySelector('.animate-spin')).toBeNull();
});

test('thinking, stats, the context marker, placeholders, errors and the footer are shown where they belong', async () => {
  const question = user('Question', { canEdit: true, attachments: [file('notes.txt', '3 KB')] });
  const reply = assistant('', {
    thinking: 'Reasoning',
    showsThinking: false,
    placeholder: 'Waiting for model',
    error: 'Out of memory.',
    canRegenerate: true,
    speed: '12 tok/s',
  });
  const { app } = await renderChat(
    transcript,
    chat({
      messages: [question, reply],
      contextMarker: reply.id,
      footer: { kind: 'turn', text: 'The turn stopped.', label: 'Continue', action: 'continueTurn' },
    })
  );
  const [userRow, replyRow] = screen.getAllByTestId('message');
  expect(userRow.dataset.role).toBe('user');
  expect(within(userRow).getByTestId('attachment-chip').textContent).toContain('notes.txt');
  expect(within(userRow).queryByTestId('attachment-remove')).toBeNull();
  expect(within(replyRow).getByTestId('context-marker').textContent).toContain('no longer in the model’s context');
  expect(within(replyRow).getByTestId('message-thinking').dataset.state).toBe('closed');
  expect(replyRow.textContent).not.toContain('Reasoning');
  expect(replyRow.textContent).toContain('Waiting for model');
  expect(replyRow.textContent).toContain('12 tok/s');
  fireEvent.click(screen.getByTestId('thinking-toggle'));
  fireEvent.click(screen.getByTestId('message-retry'));
  fireEvent.click(screen.getByTestId('message-regenerate'));
  fireEvent.click(screen.getByTestId('message-edit'));
  fireEvent.click(screen.getByTestId('footer-action'));
  await settle();
  expect(app.sent('thinking')).toMatchObject([{ id: reply.id, open: true }]);
  expect(app.calls.map((item) => item.command)).toEqual(['thinking', 'retry', 'regenerate', 'beginEdit', 'continueTurn']);
});

test('Edit and Copy are under your own message at its right edge, Copy last, and Copy copies it', async () => {
  const question = user('Compare the readings 18, 21, and 24.', { canEdit: true });
  const { app } = await renderChat(transcript, chat({ messages: [question, assistant('They average 21.')] }));
  const [mine] = screen.getAllByTestId('message');
  const text = within(mine).getByTestId('message-text');
  const edit = within(mine).getByTestId('message-edit');
  const copy = within(mine).getByTestId('message-copy');
  // A row of their own after the bubble, not beside it, drawn at the right.
  const row = copy.parentElement!;
  expect(text.nextElementSibling).toBe(row);
  expect(row.classList).toContain('self-end');
  expect([...row.querySelectorAll('button')]).toEqual([edit, copy]);
  fireEvent.click(copy);
  await settle();
  expect(app.sent('copy')).toEqual([{ id: question.id }]);
  expect(copy.dataset.copied).toBe('true');
});

test('the last message is edited in place, with its own files, and Return resends it', async () => {
  const question = user('Original', { canEdit: true });
  const attached = file('notes.txt', '3 KB');
  const { app } = await renderChat(
    transcript,
    chat({
      messages: [question, assistant('Answer')],
      editingID: question.id,
      editDraft: 'Original',
      editAttachments: [attached],
      editNotice: 'An image is not shown to this model.',
      canCommitEdit: false,
    })
  );
  app.on('editDraft', (args) => app.change({ editDraft: String(args.text) }));
  const editor = screen.getByTestId('edit-frame');
  const draft = screen.getByTestId<HTMLTextAreaElement>('edit-draft');
  expect(draft.value).toBe('Original');
  expect(editor.textContent).toContain('An image is not shown to this model.');
  expect(screen.getByTestId<HTMLButtonElement>('edit-resend').disabled).toBe(true);
  expect(screen.queryByTestId('message-text')).toBeNull();
  fireEvent.click(within(editor).getByTestId('attachment-remove'));
  draft.value = 'Edited';
  fireEvent.input(draft);
  fireEvent.keyDown(draft, { key: 'Enter', shiftKey: true });
  fireEvent.keyDown(draft, { key: 'Enter', isComposing: true });
  await settle();
  expect(app.sent('commitEdit')).toEqual([]);
  fireEvent.keyDown(draft, { key: 'Enter' });
  fireEvent.click(screen.getByTestId('edit-attach'));
  fireEvent.click(screen.getByTestId('edit-cancel'));
  await settle();
  expect(app.sent('removeAttachment')).toMatchObject([{ id: attached.id, edit: true }]);
  expect(app.sent('editDraft')).toMatchObject([{ text: 'Edited' }]);
  expect(app.sent('commitEdit')).toMatchObject([{ text: 'Edited' }]);
  expect(app.calls.map((item) => item.command).slice(-2)).toEqual(['chooseAttachments', 'cancelEdit']);
});

test('the composer sends on Return, not while composing, and says what Send will do', async () => {
  const { app } = await renderChat(composer, chat({ canSend: true, draft: 'Saved draft', composerPrompt: 'Message' }));
  app.on('draft', (args) => app.change({ draft: String(args.text) }));
  const draft = screen.getByTestId<HTMLTextAreaElement>('composer-draft');
  expect(draft.value).toBe('Saved draft');
  expect(document.activeElement).toBe(draft);
  expect(screen.getByTestId('composer-send').getAttribute('aria-label')).toBe('Send');
  expect(screen.queryByTestId('composer-stop')).toBeNull();
  draft.value = 'こんにちは';
  fireEvent.input(draft);
  fireEvent.keyDown(draft, { key: 'Enter', isComposing: true });
  fireEvent.keyDown(draft, { key: 'Enter', shiftKey: true });
  fireEvent.keyDown(draft, { key: 'Enter', metaKey: true });
  await settle();
  expect(app.sent('draft')).toMatchObject([{ text: 'こんにちは' }]);
  expect(app.sent('send')).toEqual([]);
  fireEvent.keyDown(draft, { key: 'Enter' });
  await settle();
  expect(app.sent('send')).toMatchObject([{ text: 'こんにちは' }]);
  fireEvent.click(screen.getByTestId('composer-attach'));
  await settle();
  expect(app.sent('chooseAttachments')).toHaveLength(1);
});

test('while a turn runs the composer offers Stop, and Add to queue only when something can be queued', async () => {
  const { app } = await renderChat(composer, chat({ busy: true, canQueue: false, canSend: false }));
  expect(screen.queryByTestId('composer-send')).toBeNull();
  fireEvent.click(screen.getByTestId('composer-stop'));
  await settle();
  expect(app.sent('stop')).toHaveLength(1);
  app.set(chat({ busy: true, canQueue: true, canSend: false, canAttach: false }));
  await settle();
  const send = screen.getByTestId<HTMLButtonElement>('composer-send');
  expect(send.getAttribute('aria-label')).toBe('Add to queue');
  expect(send.disabled).toBe(false);
  expect(screen.getByTestId<HTMLButtonElement>('composer-attach').disabled).toBe(true);
  app.set(chat({ busy: false, canQueue: false, canSend: false }));
  await settle();
  expect(screen.getByTestId<HTMLButtonElement>('composer-send').disabled).toBe(true);
});

test('the queue lists what waits, resumes, reorders and removes', async () => {
  const queue = [
    { id: 'q1', text: 'First' },
    { id: 'q2', text: 'Second', note: '2 files' },
    { id: 'q3', text: 'Third' },
  ];
  const { app } = await renderChat(
    composer,
    chat({ busy: true, canQueue: true, queue, queuePaused: true, queueTitle: '3 messages queued, paused' })
  );
  expect(screen.getByTestId('queue-title').textContent).toBe('3 messages queued, paused');
  const rows = screen.getAllByTestId('queue-row');
  expect(rows.map((row) => row.title)).toEqual(['First', 'Second', 'Third']);
  expect(rows[1].textContent).toContain('2 files');
  fireEvent.click(screen.getByTestId('queue-resume'));
  fireEvent.click(within(rows[1]).getByTestId('queue-remove'));
  // Dragging the third row onto the first.
  const dataTransfer = { setData() {}, effectAllowed: '' };
  fireEvent.dragStart(rows[2], { dataTransfer });
  fireEvent.dragOver(rows[0], { dataTransfer });
  fireEvent.drop(rows[0], { dataTransfer });
  // The row's menu, from the keyboard.
  fireEvent.keyDown(rows[1], { key: 'Enter' });
  await settle();
  const items = screen.getAllByRole('menuitem');
  expect(items.map((item) => item.textContent)).toEqual(['Send Next', 'Move Up', 'Move Down', 'Remove from Queue']);
  fireEvent.click(items[2]);
  await settle();
  expect(app.calls).toMatchObject([
    { command: 'resumeQueue' },
    { command: 'removeQueued', args: { id: 'q2' } },
    { command: 'moveQueued', args: { id: 'q3', index: 0 } },
    { command: 'moveQueued', args: { id: 'q2', index: 2 } },
  ]);
});

test('composer files, notices and the context meter', async () => {
  const attached = file('notes.txt', '3 KB · about 760 tokens');
  const { app } = await renderChat(
    composer,
    agent({
      attachments: [attached],
      attachmentReading: true,
      // The app says it as what the chat waits for as well.
      notice: 'archive.zip could not be attached.',
      attachmentNotice: 'archive.zip could not be attached.',
      serverProblems: [{ id: 'server-1', text: 'github is not available.' }],
      context: {
        label: 'about 201,400 of 262,144',
        level: 'warning',
        fraction: 0.77,
        detail: [{ label: 'In use', value: 'about 201,400' }],
        notes: ['Estimated since the last response.'],
      },
    })
  );
  // Reading, with the button that stops it.
  expect(screen.getByTestId('attachments-reading').textContent).toBe('Reading…');
  expect(screen.getByTestId('composer-notice').textContent).toBe('archive.zip could not be attached.');
  expect(screen.getByTestId('composer-notice').dataset.tone).toBe('warning');
  fireEvent.click(screen.getByRole('button', { name: 'Dismiss attachment notice' }));
  fireEvent.click(screen.getByRole('button', { name: 'Open in Settings…' }));
  fireEvent.click(screen.getByTestId('attachment-remove'));
  fireEvent.click(screen.getByRole('button', { name: 'Stop Reading' }));
  await settle();
  expect(app.calls).toMatchObject([
    { command: 'dismissAttachment' },
    { command: 'aux.settings', args: { tab: 'servers', serverID: 'server-1' } },
    { command: 'removeAttachment', args: { id: attached.id, edit: false } },
    { command: 'cancelReading', args: { edit: false } },
  ]);
  const meter = screen.getByTestId('context-meter');
  expect(meter.dataset.level).toBe('warning');
  expect(within(meter).getByRole('progressbar').getAttribute('aria-valuenow')).toBe('77');
  fireEvent.click(meter);
  await settle();
  expect(screen.getByTestId('context-detail').textContent).toContain('Estimated since the last response.');
  // An open file chip asks for the file only then, and shows its text as text.
  app.on('attachmentPreview', () => ({ id: attached.id, name: 'notes.txt', detail: '3 KB', kind: 'text', text: '<b>raw</b>' }));
  fireEvent.click(screen.getByTestId('attachment-open'));
  await settle();
  expect(screen.getByTestId('preview-text').textContent).toBe('<b>raw</b>');
  expect(app.sent('attachmentPreview')).toMatchObject([{ id: attached.id }]);
});

test('what the chat waits for is a plain line, which nothing puts away', async () => {
  const refusal = 'archive.zip could not be attached.';
  const { app } = await renderChat(composer, agent({ notice: 'The model is waiting.', attachmentNotice: refusal }));
  const said = () => screen.queryByTestId('composer-notice');
  // One thing at a time, and which comes first is the app's to say: here it is not the files.
  expect([said()?.textContent, said()?.dataset.tone]).toEqual(['The model is waiting.', 'info']);
  expect(screen.queryByTestId('attachment-notice-dismiss')).toBeNull();
  app.change({ notice: refusal });
  await settle();
  expect([said()?.textContent, said()?.dataset.tone]).toEqual([refusal, 'warning']);
  expect(screen.getByTestId('attachment-notice-dismiss')).toBeTruthy();
  // What could not be saved is said when nothing else is.
  app.change({ notice: undefined, attachmentNotice: undefined, toolError: 'The setting could not be saved.' });
  await settle();
  expect([said()?.textContent, said()?.dataset.tone]).toEqual(['The setting could not be saved.', 'error']);
  app.change({ toolError: undefined });
  await settle();
  expect(said()).toBeNull();
  // A saved folder that is gone is chosen again from the line; with none, the composer's button asks.
  app.change({ notice: 'The folder could not be found.', offersFolderChoice: true });
  await settle();
  fireEvent.click(within(said()!).getByRole('button', { name: 'Choose Folder…' }));
  await settle();
  expect(app.sent('chooseFolder')).toHaveLength(1);
  app.change({ folder: undefined });
  await settle();
  expect(within(said()!).queryByRole('button')).toBeNull();
});

test('the model picker filters as you type, marks unavailable models, and Return picks the first match', async () => {
  let open = true;
  const changes: [boolean, boolean | undefined][] = [];
  const { app } = await renderChat(
    <ModelPicker open={open} onOpenChange={(next, remember) => void changes.push([(open = next), remember])} />,
    chat({ refreshingModels: false })
  );
  const search = screen.getByTestId<HTMLInputElement>('model-search');
  const names = () => screen.queryAllByTestId('model-item').map((item) => item.dataset.id);
  // The ones that can be chosen. The rest are one line until they are asked for.
  expect(names()).toEqual(['m-qwen', 'm-inkling', 'm-gemma', 'm-big']);
  expect(screen.getAllByTestId('model-item')[0].getAttribute('aria-selected')).toBe('true');
  const unavailable = screen.getByTestId('model-unavailable');
  expect([unavailable.textContent, unavailable.getAttribute('aria-expanded')]).toEqual(['1 unavailable', 'false']);
  fireEvent.click(unavailable);
  expect(names()).toEqual(['m-qwen', 'm-inkling', 'm-gemma', 'm-big', 'm-gguf']);
  expect(screen.getAllByTestId<HTMLButtonElement>('model-item').at(-1)?.disabled).toBe(true);
  expect(screen.getAllByTestId('model-item').at(-1)?.textContent).toContain('LocalAgent runs MLX models only.');
  fireEvent.click(unavailable);
  expect(names()).toHaveLength(4);
  // A search looks through them too, and shows what it finds. Their line is then a heading:
  // it has nothing to open.
  search.value = 'gguf';
  fireEvent.input(search);
  expect(names()).toEqual(['m-gguf']);
  expect(screen.getByRole('heading', { name: '1 unavailable' })).toBe(screen.getByTestId('model-unavailable'));
  search.value = 'unmatched model fixture';
  fireEvent.input(search);
  expect(screen.getByTestId('model-list').textContent).toContain('No matching models.');
  search.value = '4bit  gemma';
  fireEvent.input(search);
  expect(names()).toEqual(['m-gemma']);
  fireEvent.keyDown(search, { key: 'Enter', isComposing: true });
  expect(changes).toEqual([]);
  fireEvent.keyDown(search, { key: 'Enter' });
  await settle();
  expect(app.sent('selectModel')).toMatchObject([{ id: 'm-gemma' }]);
  expect(changes).toEqual([[false, false]]); // chosen: the app is not told to close its picker again
  fireEvent.click(screen.getByTestId('model-refresh'));
  await settle();
  expect(app.sent('refreshModels')).toHaveLength(1);
  // Everything else about models is in Settings.
  fireEvent.click(screen.getByTestId('model-settings'));
  await settle();
  expect(app.sent('aux.settings')).toEqual([{ tab: 'models' }]);
  expect(changes.at(-1)).toEqual([false, undefined]);
});

test('with no models the picker and the empty chat say where to put one', async () => {
  const noModels = { folders: ['~/.cache/huggingface/hub'], exampleCommand: 'hf download org/model' };
  const empty = chat({ models: [], noModels, modelTitle: 'No Models' });
  const picker = await renderChat(<ModelPicker open onOpenChange={() => {}} />, empty);
  expect(screen.getByTestId('model-list').textContent).toContain('hf download org/model');
  expect(screen.getByTestId('model-trigger').textContent).toContain('No Models');
  picker.unmount();
  const { app } = await renderChat(<EmptyState kind="noModels" />, empty);
  expect(screen.getByTestId('empty-state').textContent).toContain('No models found');
  expect(screen.getByTestId('empty-model-folder').textContent).toBe('~/.cache/huggingface/hub');
  expect(screen.getByTestId('empty-model-command').textContent).toBe('hf download org/model');
  fireEvent.click(screen.getByRole('button', { name: 'Check Again' }));
  fireEvent.click(screen.getByRole('button', { name: 'Model Folders…' }));
  await settle();
  expect(app.calls).toMatchObject([{ command: 'refreshModels' }, { command: 'aux.settings', args: { tab: 'models' } }]);
});

test('With installed chat models unchecked, the empty chat and the picker point to Models', async () => {
  const disabledNotice = 'Enable a chat model in Settings > Models.';
  const disabled = chat({ noModels: { folders: [], exampleCommand: '', disabledNotice } });
  disabled.models = disabled.models.filter((model) => !model.available);
  const picker = await renderChat(<ModelPicker open onOpenChange={() => {}} />, disabled);
  expect(screen.getByText(disabledNotice)).toBeTruthy();
  picker.unmount();
  const { app } = await renderChat(<EmptyState kind="noModels" />, disabled);
  expect(screen.getByText(disabledNotice)).toBeTruthy();
  expect(screen.queryByTestId('empty-model-command')).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Model Settings…' }));
  await settle();
  expect(app.sent('aux.settings')).toEqual([{ tab: 'models' }]);
});

test('a chat that has not started asks only what kind it is', async () => {
  const { app } = await renderChat(<EmptyState kind="freshChat" />, agent({ folder: undefined }));
  const page = screen.getByTestId('empty-state');
  expect(within(page).getByRole('heading').textContent).toBe('New chat');
  expect(within(page).getAllByRole('radio').map((node) => node.textContent)).toEqual(['Chat', 'Agent']);
  expect(within(page).queryByRole('button')).toBeNull();
  fireEvent.click(screen.getByTestId('empty-session-chat'));
  await settle();
  expect(app.calls).toMatchObject([{ command: 'sessionType', args: { type: 'chat' } }]);
});

test('what an agent’s next message is sent with is on the composer: its folder, whether it asks, its tools', async () => {
  const { app } = await renderChat(composer, agent({ hasFailedServer: true, loadingProgress: 0.42 }));
  const line = screen.getByTestId('composer-controls');
  expect(within(line).getAllByRole('button').map((button) => button.dataset.testid)).toEqual([
    'composer-attach',
    'session-trigger',
    'permission-trigger',
    'tools-trigger',
    'context-meter',
    'model-trigger',
    'composer-send',
  ]);
  expect(screen.getByTestId('session-folder-name').textContent).toBe('importer');
  fireEvent.pointerMove(screen.getByTestId('session-trigger'));
  await settle();
  expect(screen.getByRole('tooltip').textContent).toBe('Agent in /Users/alex/Developer/importer');
  expect(screen.getByTestId('permission-trigger').textContent).toBe('Ask First');
  expect(screen.getByTestId('model-trigger').textContent).toContain('42%');

  // The tools: each server with a switch, and each skill. The menu stays open while servers are switched.
  const tools = screen.getByTestId('tools-trigger');
  expect(tools.dataset.problem).toBe('true');
  expect(within(tools).getByRole('img', { name: 'A server has failed' })).toBeTruthy();
  pointerDown(tools);
  await settle();
  const options = screen.getAllByTestId('server-option');
  expect(options.map((node) => node.getAttribute('aria-checked'))).toEqual(['true', 'false', 'true']);
  fireEvent.click(options[1]);
  await settle();
  expect(app.sent('setServer')).toMatchObject([{ id: 's-2', on: true }]);
  expect(screen.getByTestId('tools-menu')).toBeTruthy();
  expect(hasBlockingOverlay()).toBe(true);
  fireEvent.click(screen.getByTestId('servers-reset-grants'));
  await settle();
  expect(app.sent('resetServerGrants')).toHaveLength(1);
  expect(screen.queryByTestId('tools-menu')).toBeNull();

  pointerDown(screen.getByTestId('permission-trigger'));
  await settle();
  fireEvent.click(screen.getByTestId('permission-always'));
  await settle();
  expect(app.sent('permissionMode')).toMatchObject([{ mode: 'alwaysAllow' }]);

  pointerDown(screen.getByTestId('session-trigger'));
  await settle();
  expect(screen.getByTestId('session-folder').textContent).toBe('~/Developer/importer');
  fireEvent.click(screen.getByTestId('session-choose-folder'));
  await settle();
  pointerDown(screen.getByTestId('session-trigger'));
  await settle();
  fireEvent.click(screen.getByTestId('session-reveal-folder'));
  await settle();
  expect(app.sent('chooseFolder')).toHaveLength(1);
  expect(app.sent('revealFolder')).toHaveLength(1);
});

test('an agent chat without a folder asks for one, and has no permission to set until it has it', async () => {
  const { app } = await renderChat(composer, agent({ folder: undefined }));
  expect(screen.queryByTestId('session-trigger')).toBeNull();
  expect(screen.queryByTestId('permission-trigger')).toBeNull();
  // It keeps its tools: a server's need no folder.
  expect(screen.getByTestId('tools-trigger')).toBeTruthy();
  const choose = screen.getByTestId('session-folder-choose');
  expect(choose.textContent).toBe('Choose Folder…');
  fireEvent.click(choose);
  await settle();
  expect(app.sent('chooseFolder')).toHaveLength(1);
});

test('that the agent does not ask in this folder stands out on the composer', async () => {
  await renderChat(composer, agent({ permissionMode: 'alwaysAllow', permissionLabel: 'Always Allow' }));
  const trigger = screen.getByTestId('permission-trigger');
  expect(trigger.textContent).toBe('Always Allow');
  expect(trigger.className).toContain('text-warning');
});

test('a plain chat’s composer has its files, its context and its model, and nothing of an agent’s', async () => {
  await renderChat(composer, chat());
  expect(within(screen.getByTestId('composer-controls')).getAllByRole('button').map((button) => button.dataset.testid)).toEqual([
    'composer-attach',
    'context-meter',
    'model-trigger',
    'composer-send',
  ]);
});

const toolbar = (sidebar: boolean) => <Toolbar sidebar={sidebar} onToggleSidebar={() => {}} />;

test('over the conversation are its two panes and this chat’s own settings', async () => {
  const changed = inspector([['src/index.html', 'modified'], ['src/new.css', 'created']]);
  const { app } = await renderChat(toolbar(true), agent({ hasChatSettings: true, inspectorOpen: true, inspector: changed }));
  const shown = () => within(screen.getByTestId('toolbar')).getAllByRole('button').map((button) => button.dataset.testid);
  expect(shown()).toEqual(['sidebar-toggle', 'generation-button', 'inspector-button']);
  expect(screen.getByTestId('generation-button').dataset.overridden).toBe('true');
  const files = screen.getByTestId('inspector-button');
  expect([files.textContent, files.getAttribute('aria-pressed')]).toEqual(['2', 'true']);
  fireEvent.click(screen.getByTestId('generation-button'));
  fireEvent.click(files);
  await settle();
  // The chat's settings and the inspector are the window's own: it asks the app to open them,
  // and draws them from what comes back.
  expect(app.calls).toMatchObject([
    { command: 'chatSettings', args: { open: true } },
    { command: 'setInspector', args: { open: false } },
  ]);
  // With no file changed and the pane shut there is nothing to open.
  app.set(agent());
  await settle();
  expect(shown()).toEqual(['sidebar-toggle', 'generation-button']);
});

test('with the sidebar hidden, a new chat and Settings are over the conversation', async () => {
  const { app } = await renderChat(toolbar(false), chat());
  fireEvent.click(screen.getByTestId('toolbar-new-chat'));
  fireEvent.click(screen.getByTestId('toolbar-settings'));
  await settle();
  expect(app.calls).toMatchObject([{ command: 'newChat' }, { command: 'aux.settings' }]);
});

test('an anonymous chat says what it is, and has no sidebar to show', async () => {
  await renderChat(toolbar(false), agent({ folder: undefined, anonymous: true }));
  expect(screen.getByTestId('anonymous-badge').textContent).toBe('Zero retention');
  fireEvent.pointerMove(screen.getByTestId('anonymous-badge'));
  await settle();
  expect(screen.getByRole('tooltip').textContent).toBe(
    'Closing this window discards the conversation. Local usage metrics remain.'
  );
  expect(screen.queryByTestId('sidebar-toggle')).toBeNull();
  expect(screen.queryByTestId('toolbar-new-chat')).toBeNull();
  expect(screen.getByTestId('toolbar-settings')).toBeTruthy();
});

test('the app’s own windows are at the foot of the sidebar', async () => {
  const { app } = await renderChat(<Sidebar hidden={false} search={{ current: null }} />, chat());
  expect(screen.getByTestId('settings-button').textContent).toBe('Settings');
  expect(screen.getByTestId('analytics-button').getAttribute('aria-label')).toBe('Analytics');
  fireEvent.click(screen.getByTestId('settings-button'));
  fireEvent.click(screen.getByTestId('analytics-button'));
  await settle();
  expect(app.calls).toEqual([
    { command: 'aux.settings', args: {} },
    { command: 'aux.analytics', args: {} },
  ]);
});

test('the sidebar’s Scheduled row asks for the Tasks window', async () => {
  const { app } = await renderChat(<Sidebar hidden={false} search={{ current: null }} />, chat());
  const row = screen.getByTestId('sidebar-scheduled');
  expect(row.textContent).toBe('Scheduled');
  fireEvent.click(row);
  await settle();
  expect(app.calls).toEqual([{ command: 'aux.tasks', args: {} }]);
});

test('the sidebar lists chats by day with their marks, searches, and deletes only after confirmation', async () => {
  const { app } = await renderChat(<Sidebar hidden={false} search={{ current: null }} />, chat({ chatID: 'c-2' }));
  const rows = screen.getAllByTestId('chat-row');
  expect(rows).toHaveLength(9);
  expect(rows.filter((row) => row.getAttribute('aria-current') === 'true').map((row) => row.dataset.id)).toEqual(['c-2']);
  expect(screen.getAllByTestId('chat-row-mark').map((mark) => mark.getAttribute('aria-label'))).toEqual([
    'Working',
    'Needs permission',
    'New response',
  ]);
  expect(screen.getByTestId('sidebar-version').textContent).toBe('v0.8.0');
  const search = screen.getByTestId<HTMLInputElement>('sidebar-search');
  search.value = 'importer';
  fireEvent.input(search);
  fireEvent.click(within(rows[4]).getByTestId('chat-row-open'));
  fireEvent.click(screen.getByTestId('sidebar-new-chat'));
  await settle();
  expect(app.calls).toMatchObject([
    { command: 'search', args: { text: 'importer' } },
    { command: 'selectChat', args: { id: 'c-5' } },
    { command: 'newChat' },
  ]);

  fireEvent.contextMenu(rows[0]);
  await settle();
  fireEvent.click(screen.getByRole('menuitem', { name: 'Delete Chat…' }));
  await settle();
  expect(screen.getByTestId('delete-chat-dialog').textContent).toContain('Averaging sensor readings in Swift');
  fireEvent.click(screen.getByTestId('delete-chat-cancel'));
  await settle();
  expect(app.sent('deleteChat')).toEqual([]);

  pointerDown(within(rows[1]).getByTestId('chat-row-menu'));
  await settle();
  fireEvent.click(screen.getByTestId('chat-delete'));
  await settle();
  fireEvent.click(screen.getByTestId('delete-chat-confirm'));
  await settle();
  expect(app.sent('deleteChat')).toEqual([{ id: 'c-2' }]);
});

test('the sidebar is as wide as asked, and its edge makes it wider or narrower, within limits', async () => {
  const widths: number[] = [];
  await renderChat(
    <Sidebar hidden={false} search={{ current: null }} width={352} onResize={(width) => widths.push(width)} />,
    chat()
  );
  expect(screen.getByTestId('sidebar').style.width).toBe('352px');
  const edge = screen.getByTestId('sidebar-resizer');
  expect(edge.getAttribute('aria-valuemin')).toBe('200');
  expect(edge.getAttribute('aria-valuemax')).toBe('360');
  fireEvent.keyDown(edge, { key: 'ArrowRight' });
  fireEvent.keyDown(edge, { key: 'ArrowLeft' });
  fireEvent.keyDown(edge, { key: 'Enter' });
  fireEvent.doubleClick(edge);
  expect(widths).toEqual([360, 336, 240]);
});

test('the arrow keys go from chat to chat in the sidebar and open each, Home and End to the ends', async () => {
  const { app } = await renderChat(<Sidebar hidden={false} search={{ current: null }} />, chat({ chatID: 'c-2' }));
  const rows = screen.getAllByTestId('chat-row');
  const open = (index: number) => within(rows[index]).getByTestId('chat-row-open');
  open(1).focus();
  fireEvent.keyDown(open(1), { key: 'ArrowDown' });
  expect(document.activeElement).toBe(open(2));
  fireEvent.keyDown(open(2), { key: 'ArrowUp' });
  fireEvent.keyDown(open(1), { key: 'End' });
  expect(document.activeElement).toBe(open(rows.length - 1));
  fireEvent.keyDown(open(rows.length - 1), { key: 'ArrowDown' });
  fireEvent.keyDown(open(rows.length - 1), { key: 'Home' });
  fireEvent.keyDown(open(0), { key: 'ArrowUp' });
  fireEvent.keyDown(open(0), { key: 'a' });
  // On a row's menu button, ArrowDown opens the menu and leaves the list alone.
  fireEvent.keyDown(within(rows[0]).getByTestId('chat-row-menu'), { key: 'ArrowDown' });
  await settle();
  expect(screen.getByTestId('chat-delete')).toBeTruthy();
  fireEvent.keyDown(document.activeElement ?? document.body, { key: 'Escape' });
  await settle();
  open(0).focus();
  expect(document.activeElement).toBe(open(0));
  // The last chat and the first are not opened again by a key that goes nowhere.
  expect(app.sent('selectChat').map((args) => args.id)).toEqual([
    rows[2].dataset.id,
    rows[1].dataset.id,
    rows[rows.length - 1].dataset.id,
    rows[0].dataset.id,
  ]);
});

test('the memory question is a panel above the composer, and the window stays usable', async () => {
  const { app } = await renderChat(composer, agent({ memory: tooLarge }));
  const panel = screen.getByTestId('memory-prompt');
  expect(panel.dataset.fit).toBe('tooLarge');
  expect(screen.getByTestId('memory-title').textContent).toBe('This model is too large for this Mac');
  expect(panel.textContent).toContain('It needs more memory than there is.');
  expect(hasBlockingOverlay()).toBe(false);
  expect(screen.queryByRole('alertdialog')).toBeNull();
  fireEvent.click(screen.getByTestId('memory-confirm'));
  fireEvent.click(screen.getByTestId('memory-cancel'));
  await settle();
  expect(screen.getByTestId('memory-confirm').textContent).toBe('Load Anyway');
  expect(app.calls.map((item) => item.command)).toEqual(['confirmMemory', 'cancelMemory']);
  app.set(agent());
  await settle();
  expect(screen.queryByTestId('memory-prompt')).toBeNull();
});

test('the sidebar says when there is nothing to list or the list could not be read', async () => {
  await renderChat(
    <Sidebar hidden search={{ current: null }} />,
    chat({ groups: [], sidebarEmpty: 'No chats yet.', sidebarError: 'The list could not be read.' })
  );
  expect(screen.getByTestId('sidebar').hidden).toBe(true);
  expect(screen.getByTestId('sidebar-empty').textContent).toBe('No chats yet.');
  expect(screen.getByTestId('sidebar-error').textContent).toBe('The list could not be read.');
});

test('a question from the app is a dialog: Cancel and Escape cancel it, the action confirms it, never both', async () => {
  const asking = agent({
    alwaysConfirm: 'The agent will stop asking in this folder.',
    alwaysTitle: 'Always allow changes in this folder?',
  });
  const { app } = await renderChat(<Confirmations />, asking);
  const dialog = screen.getByTestId('confirm-dialog');
  expect(dialog.getAttribute('role')).toBe('alertdialog');
  expect(screen.getByTestId('confirm-title').textContent).toBe('Always allow changes in this folder?');
  expect(dialog.textContent).toContain('The agent will stop asking in this folder.');
  expect(hasBlockingOverlay()).toBe(true);
  fireEvent.click(screen.getByTestId('confirm-accept'));
  await settle();
  expect(app.calls.map((item) => item.command)).toEqual(['confirmAlways']);
  fireEvent.click(screen.getByTestId('confirm-cancel'));
  await settle();
  fireEvent.keyDown(document, { key: 'Escape' });
  await settle();
  expect(app.calls.map((item) => item.command)).toEqual(['confirmAlways', 'cancelAlways', 'cancelAlways']);

  app.calls.length = 0;
  // The memory question is not a dialog: it is a panel above the composer.
  app.set(agent({ memory: tooLarge }));
  await settle();
  expect(screen.queryByTestId('confirm-dialog')?.getAttribute('data-state') ?? 'closed').toBe('closed');
  app.set(agent({ rerunConfirm: 'This turn ran tools.', rerunTitle: 'Run this turn again?' }));
  await settle();
  expect(screen.getByTestId('confirm-title').textContent).toBe('Run this turn again?');
  fireEvent.click(screen.getByTestId('confirm-cancel'));
  await settle();
  expect(app.calls.map((item) => item.command)).toEqual(['cancelRerun']);
  app.set(agent());
  await settle();
  await settle();
  expect(screen.queryByTestId('confirm-dialog')?.getAttribute('data-state') ?? 'closed').toBe('closed');
});

test('anything floating over the window hides the native views; a tooltip only where it is', () => {
  const root = document.body.appendChild(Object.assign(document.createElement('div'), { id: 'root' }));
  expect(hasBlockingOverlay()).toBe(false);
  const tooltip = document.body.appendChild(document.createElement('div'));
  tooltip.innerHTML = '<div role="tooltip">Copy</div>';
  expect(hasBlockingOverlay()).toBe(false);
  expect(tooltipRects()).toHaveLength(1);
  const guard = document.body.appendChild(document.createElement('span'));
  guard.setAttribute('data-radix-focus-guard', '');
  expect(hasBlockingOverlay()).toBe(false);
  const menu = document.body.appendChild(document.createElement('div'));
  menu.setAttribute('data-radix-popper-content-wrapper', '');
  expect(hasBlockingOverlay()).toBe(true);
  for (const node of [root, tooltip, guard, menu]) node.remove();
});

test('the appearance preference decides the theme, and an anonymous window is always dark', () => {
  const root = document.documentElement;
  setAppearance('light');
  expect(root.classList.contains('dark')).toBe(false);
  expect(root.dataset.appearance).toBe('light');
  setAppearance('dark');
  expect(root.classList.contains('dark')).toBe(true);
  setAppearance('light', true);
  expect([root.classList.contains('dark'), root.classList.contains('anonymous'), root.dataset.appearance]).toEqual([true, true, 'dark']);
  setAppearance('system');
  expect(root.classList.contains('anonymous')).toBe(false);
  expect(root.dataset.appearance).toBe('system');
});
