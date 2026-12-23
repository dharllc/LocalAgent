import { act, fireEvent, render, screen } from '@testing-library/react';
import { expect, test, vi } from 'vitest';
import { App } from '@/surfaces/chat/app';
import { createChatStore } from '@/surfaces/chat/store';
import type { Snapshot } from '@/surfaces/chat/types';
import { agent, assistant, call, chat, permission, user } from '../../scripts/gallery/fixtures.cjs';
import { fakeApp, root, settle } from './harness';

// The whole window, over an app that answers from a fixture.
async function open(snapshot: Snapshot) {
  const app = fakeApp(snapshot);
  const store = createChatStore(app.api, (callback) => {
    queueMicrotask(callback);
    return 1;
  });
  const view = render(<App store={store} api={app.api} />, { container: root() });
  await settle();
  return { ...view, app, store };
}

const waiting = () =>
  call('edit_file', 'Reader.swift', 'Needs permission', {
    permission: permission('diff', { title: 'Change this file?', subject: 'Reader.swift', summary: '+1 −0 lines' }),
  });

test('the window shows the chat it is given, in the theme it asks for', async () => {
  await open(chat({ appearance: 'dark', title: 'Readings', messages: [user('Hi'), assistant('Hello')] }));
  expect(document.documentElement.classList.contains('dark')).toBe(true);
  expect(document.title).toBe('Readings');
  expect(screen.getByTestId('sidebar').hidden).toBe(false);
  expect(screen.getAllByTestId('message')).toHaveLength(2);
  expect(screen.queryByTestId('empty-state')).toBeNull();
  expect(screen.getByTestId('inspector').hidden).toBe(true);
});

test('an anonymous window is dark, has no sidebar, and never takes the chat’s title', async () => {
  await open(chat({ anonymous: true, appearance: 'light', title: 'A private subject', groups: [] }));
  expect(document.documentElement.classList.contains('dark')).toBe(true);
  expect(document.documentElement.classList.contains('anonymous')).toBe(true);
  expect(document.title).toBe('Zero Retention Chat');
  expect(screen.queryByTestId('sidebar')).toBeNull();
  expect(screen.getByTestId('empty-state').textContent).toContain('Zero retention chat');
});

test('Escape denies the pending call and Command-Return allows it once', async () => {
  const pending = waiting();
  const { app } = await open(agent({ busy: true, messages: [user('Fix it'), assistant('', { calls: [pending] })] }));
  fireEvent.keyDown(document, { key: 'Enter' });
  fireEvent.keyDown(document, { key: 'Escape', isComposing: true });
  await settle();
  expect(app.sent('answerPermission')).toEqual([]);
  fireEvent.keyDown(document, { key: 'Escape' });
  fireEvent.keyDown(document, { key: 'Enter', metaKey: true });
  await settle();
  expect(app.sent('answerPermission')).toMatchObject([
    { id: pending.id, decision: 'deny' },
    { id: pending.id, decision: 'allowOnce' },
  ]);
});

test('Escape belongs to an open menu first, then cancels an edit', async () => {
  const question = user('Original', { canEdit: true });
  const { app } = await open(
    agent({ messages: [question, assistant('Answer')], editingID: question.id, editDraft: 'Original' })
  );
  fireEvent.pointerDown(screen.getByTestId('session-trigger'), { button: 0, pointerType: 'mouse' });
  await settle();
  expect(screen.getByTestId('session-menu')).toBeTruthy();
  fireEvent.keyDown(document, { key: 'Escape' });
  await settle();
  expect(app.sent('cancelEdit')).toEqual([]);
  expect(screen.queryByTestId('session-menu')).toBeNull();
  fireEvent.keyDown(document, { key: 'Escape' });
  await settle();
  expect(app.sent('cancelEdit')).toHaveLength(1);
});

test('Escape answers Cancel to the memory question above the composer', async () => {
  const { app } = await open(
    chat({
      memory: { title: 'A tight fit', message: 'It may slow the Mac.', confirm: 'Load', cancel: 'Cancel', fit: 'tight' },
    })
  );
  expect(screen.getByTestId('memory-prompt')).toBeTruthy();
  fireEvent.keyDown(document, { key: 'Escape' });
  await settle();
  expect(app.sent('cancelMemory')).toHaveLength(1);
});

test('menu commands from the app reach the window', async () => {
  const { app } = await open(agent({ busy: true, messages: [user('Go'), assistant('Working')] }));
  act(() => app.command('toggleSidebar'));
  expect(screen.getByTestId('sidebar').hidden).toBe(true);
  act(() => app.command('searchChats'));
  expect(screen.getByTestId('sidebar').hidden).toBe(false);
  expect(document.activeElement).toBe(screen.getByTestId('sidebar-search'));
  act(() => app.command('stop'));
  act(() => app.command('toggleInspector'));
  act(() => app.command('chooseModel'));
  await settle();
  expect(screen.getByTestId('model-picker')).toBeTruthy();
  expect(document.activeElement).toBe(screen.getByTestId('model-search'));
  act(() => app.command('chooseModel'));
  await settle();
  expect(app.calls.map((item) => item.command)).toEqual(['stop', 'setInspector', 'pickerOpen', 'pickerClose']);
  expect(app.sent('setInspector')).toMatchObject([{ open: true }]);
});

test('the changelog fills the window and Escape returns to the chat as it was', async () => {
  const { app } = await open(chat({ draft: 'Half a thought' }));
  app.on('changelog', () => '# Changelog\n\n## v0.8.0\n\n- A new renderer.');
  fireEvent.click(screen.getByTestId('sidebar-version'));
  await settle();
  expect(screen.getByTestId('workspace').hidden).toBe(true);
  expect(screen.getByTestId('changelog-text').querySelector('h2')?.textContent).toBe('v0.8.0');
  expect(document.activeElement).toBe(screen.getByTestId('changelog-back'));
  // A menu command for the chat brings the chat back first.
  act(() => app.command('searchChats'));
  expect(screen.queryByTestId('changelog')).toBeNull();
  fireEvent.click(screen.getByTestId('sidebar-version'));
  await settle();
  fireEvent.keyDown(document, { key: 'Escape' });
  expect(screen.queryByTestId('changelog')).toBeNull();
  expect(screen.getByTestId('workspace').hidden).toBe(false);
  const draft = screen.getByTestId<HTMLTextAreaElement>('composer-draft');
  expect(draft.value).toBe('Half a thought');
  expect(document.activeElement).toBe(draft);
});

test('another chat starts at the bottom with its own draft and no leftover picker', async () => {
  const { app } = await open(chat({ chatID: 'chat-a', draft: 'Draft of a' }));
  act(() => app.command('chooseModel'));
  await settle();
  app.calls.length = 0;
  app.set(chat({ chatID: 'chat-b', draft: 'Draft of b' }));
  await settle();
  await settle();
  expect(screen.getByTestId<HTMLTextAreaElement>('composer-draft').value).toBe('Draft of b');
  expect(screen.queryByTestId('model-picker')?.getAttribute('data-state') ?? 'closed').toBe('closed');
  expect(app.sent('pickerClose')).toEqual([]); // the app closed its picker with the chat
});

test('dropped files are attached to the chat, or to the message being edited', async () => {
  const { app } = await open(chat({ chatID: 'chat-a', canAttach: true }));
  const attach = vi.spyOn(app.api, 'attachFiles');
  const file = new File(['x'], 'notes.txt');
  const dataTransfer = { types: ['Files'], files: [file], dropEffect: 'none' };
  fireEvent.dragEnter(document, { dataTransfer });
  expect(screen.getByTestId('drop-overlay').textContent).toBe('Drop files to attach');
  fireEvent.dragLeave(document, { dataTransfer });
  expect(screen.queryByTestId('drop-overlay')).toBeNull();
  fireEvent.dragEnter(document, { dataTransfer });
  fireEvent.drop(screen.getByTestId('conversation'), { dataTransfer });
  expect(screen.queryByTestId('drop-overlay')).toBeNull();
  expect(attach).toHaveBeenCalledWith([file], false, 'chat-a');
  // Text dragged within the page is not a file drop.
  fireEvent.dragEnter(document, { dataTransfer: { types: ['text/plain'], files: [] } });
  expect(screen.queryByTestId('drop-overlay')).toBeNull();
  // A chat that cannot take files ignores the drop.
  app.set(chat({ chatID: 'chat-a', canAttach: false }));
  await settle();
  fireEvent.drop(document, { dataTransfer });
  expect(attach).toHaveBeenCalledTimes(1);
});

test('pasting files attaches them; pasting text is left to the field', async () => {
  const { app } = await open(chat({ chatID: 'chat-a' }));
  const draft = screen.getByTestId<HTMLTextAreaElement>('composer-draft');
  const paste = (data: Record<string, string>, files: File[] = []) => {
    const event = new Event('paste', { bubbles: true, cancelable: true });
    Object.assign(event, { clipboardData: { getData: (type: string) => data[type] ?? '', files } });
    draft.dispatchEvent(event);
    return event.defaultPrevented;
  };
  expect(paste({ 'text/plain': 'just text' })).toBe(false);
  expect(app.sent('pasteFiles')).toEqual([]);
  app.on('pasteFiles', () => true);
  expect(paste({}, [new File(['x'], 'shot.png')])).toBe(true);
  await settle();
  expect(app.sent('pasteFiles')).toHaveLength(1);
  // A copied file that turned out not to be attachable: its name is pasted as text after all.
  app.on('pasteFiles', () => false);
  app.on('draft', (args) => app.change({ draft: String(args.text) }));
  expect(paste({ 'text/plain': 'notes.txt', 'text/uri-list': 'file:///notes.txt' })).toBe(true);
  await settle();
  expect(draft.value).toBe('notes.txt');
  expect(app.sent('draft').at(-1)).toMatchObject({ text: 'notes.txt' });
});

test('a window that cannot read its chat says so and can try again', async () => {
  const app = fakeApp(chat());
  let fail = true;
  app.on('snapshot', () => {
    if (fail) throw new Error('not yet');
    return chat({ title: 'Back' });
  });
  const store = createChatStore(app.api, (callback) => {
    queueMicrotask(callback);
    return 1;
  });
  render(<App store={store} api={app.api} />, { container: root() });
  await settle();
  expect(screen.getByTestId('banner-failure').textContent).toContain('LocalAgent could not complete this action.');
  expect(screen.queryByTestId('composer')).toBeNull();
  fail = false;
  fireEvent.click(screen.getByTestId('failure-retry'));
  await settle();
  expect(screen.queryByTestId('banner-failure')).toBeNull();
  expect(screen.getByTestId('composer')).toBeTruthy();
});
