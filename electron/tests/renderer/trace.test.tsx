import { act, fireEvent, render, screen, within } from '@testing-library/react';
import { expect, test } from 'vitest';
import { App } from '@/surfaces/chat/app';
import { createChatStore } from '@/surfaces/chat/store';
import type { Snapshot } from '@/surfaces/chat/types';
import { assistant, chat, user } from '../../scripts/gallery/fixtures.cjs';
import { fakeApp, root, settle } from './harness';

// Copy Trace (docs/spec/trace-export.md, "In the window"): the item of a sidebar row and of
// the Chat menu, which copies at once with no question, and the line that says how it went.
// The page sends a chat's id and nothing else; the app does the rest.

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

const pointerDown = (node: Element) => fireEvent.pointerDown(node, { button: 0, ctrlKey: false, pointerType: 'mouse' });
const row = (id: string) => screen.getAllByTestId('chat-row').find((node) => node.dataset.id === id) as HTMLElement;
const traceCalls = (app: { calls: { command: string }[] }) =>
  app.calls.filter((call) => call.command.includes('Trace')).map((call) => call.command);

async function openRowMenu(id: string) {
  pointerDown(within(row(id)).getByTestId('chat-row-menu'));
  await settle();
}

test('a row’s More menu copies that chat’s trace at once, with no question', async () => {
  const { app } = await open(chat({ messages: [user('Hi'), assistant('Hello')] }));
  await openRowMenu('c-2');
  const items = screen.getAllByRole('menuitem').map((item) => item.textContent);
  expect(items).toEqual(['Copy Trace (Unredacted)', 'Delete Chat…']);
  fireEvent.click(screen.getByTestId('chat-trace-copy'));
  await settle();
  // The chat named by the row, not the one on screen.
  expect(app.sent('copyTrace')).toEqual([{ id: 'c-2' }]);
  expect(screen.queryByRole('dialog')).toBeNull();
  expect(screen.queryByRole('alertdialog')).toBeNull();
});

test('a row’s right-click menu copies that chat’s trace at once', async () => {
  const { app } = await open(chat());
  fireEvent.contextMenu(row('c-5'));
  await settle();
  const items = screen.getAllByRole('menuitem').map((item) => item.textContent);
  expect(items).toEqual(['Copy Trace (Unredacted)', 'Delete Chat…']);
  fireEvent.click(screen.getByTestId('chat-context-trace-copy'));
  await settle();
  expect(app.sent('copyTrace')).toEqual([{ id: 'c-5' }]);
  expect(screen.queryByRole('alertdialog')).toBeNull();
});

test('the Chat menu’s Copy Trace copies the chat the window shows at once', async () => {
  const { app } = await open(chat({ chatID: 'c-4', title: 'A haiku about memory pressure' }));
  act(() => app.command('copyTrace'));
  await settle();
  expect(app.sent('copyTrace')).toEqual([{ id: 'c-4' }]);
  expect(screen.queryByRole('alertdialog')).toBeNull();
  // There is no Export Trace… any more: its old command does nothing.
  act(() => app.command('exportTrace'));
  await settle();
  expect(traceCalls(app)).toEqual(['copyTrace']);
});

test('an anonymous window has no trace, and the Chat menu’s Copy Trace does nothing in it', async () => {
  const { app } = await open(chat({ anonymous: true, groups: [] }));
  act(() => app.command('copyTrace'));
  await settle();
  expect(screen.queryByTestId('chat-trace-copy')).toBeNull();
  expect(traceCalls(app)).toEqual([]);
});

test('while a trace is made, the trace items are off and the Chat menu’s Copy Trace does nothing', async () => {
  const { app } = await open(chat({ trace: { busy: true, notice: { tone: 'info', text: 'Preparing the trace…' } } }));
  expect(screen.getByTestId('banner-trace').textContent).toContain('Preparing the trace…');
  expect(screen.queryByTestId('trace-dismiss')).toBeNull();
  act(() => app.command('copyTrace'));
  await settle();
  expect(traceCalls(app)).toEqual([]);
  await openRowMenu('c-1');
  expect(screen.getByTestId('chat-trace-copy').hasAttribute('data-disabled')).toBe(true);
  expect(screen.getByTestId('chat-delete').hasAttribute('data-disabled')).toBe(false);
});

test('the line says how it went, and is dismissed', async () => {
  const copied = 'Copied the trace of “Refactor the importer”: 412 messages, 3.4 MB.';
  const { app } = await open(chat({ trace: { busy: false, notice: { tone: 'info', text: copied } } }));
  const banner = screen.getByTestId('banner-trace');
  expect(banner.textContent).toContain(copied);
  expect(banner.getAttribute('data-tone')).toBe('info');
  expect(within(banner).getAllByRole('button').map((button) => button.getAttribute('aria-label'))).toEqual([
    'Dismiss',
  ]);
  fireEvent.click(screen.getByTestId('trace-dismiss'));
  await settle();
  expect(app.calls.map((call) => call.command)).toEqual(['dismissTrace']);

  const failed = 'The chat could not be read, so its trace was not made.';
  app.change({ trace: { busy: false, notice: { tone: 'error', text: failed } } });
  await settle();
  await settle();
  expect(screen.getByTestId('banner-trace').getAttribute('data-tone')).toBe('error');
  app.change({ trace: { busy: false } });
  await settle();
  await settle();
  expect(screen.queryByTestId('banner-trace')).toBeNull();
});
