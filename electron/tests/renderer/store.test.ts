import { expect, test } from 'vitest';
import { syncInput } from '@/surfaces/chat/env';
import { createChatStore } from '@/surfaces/chat/store';
import type { Snapshot } from '@/surfaces/chat/types';
import { assistant, chat, user } from '../../scripts/gallery/fixtures.cjs';
import { fakeApp, loadedStore, settle } from './harness';

// Reads happen when the test says so, as frames do in the window.
function manual(app: ReturnType<typeof fakeApp>) {
  const frames: (() => void)[] = [];
  const store = createChatStore(app.api, (callback) => {
    frames.push(callback);
    return frames.length;
  });
  return {
    store,
    /** Runs the read that was scheduled, and waits for it. */
    async frame() {
      const callback = frames.shift();
      callback?.();
      await settle();
      return Boolean(callback);
    },
    pendingFrames: () => frames.length,
  };
}

function deferred<T = unknown>() {
  let resolve!: (value: T) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((yes, no) => {
    resolve = yes;
    reject = no;
  });
  return { promise, resolve, reject };
}

function field(chatID?: string, value = '') {
  const node = document.createElement('textarea');
  node.value = value;
  if (chatID) node.dataset.chat = chatID;
  return node;
}

test('a chat action names the chat it was meant for; a window action does not', async () => {
  const app = fakeApp(chat({ chatID: 'chat-a' }));
  const store = await loadedStore(app);
  await store.act('draft', { text: 'Hello' });
  await store.act('answerPermission', { id: 'call', decision: 'deny' });
  for (const command of ['search', 'newChat', 'selectChat', 'deleteChat', 'refreshModels', 'pickerOpen', 'pickerClose'])
    await store.act(command, {});
  expect(app.sent('draft')).toEqual([{ text: 'Hello', expectedChatID: 'chat-a' }]);
  expect(app.sent('answerPermission')[0].expectedChatID).toBe('chat-a');
  for (const command of ['search', 'newChat', 'selectChat', 'deleteChat', 'refreshModels', 'pickerOpen', 'pickerClose'])
    expect(app.sent(command)).toEqual([{}]);
});

test('actions reach the app one at a time, in the order they were made', async () => {
  const app = fakeApp(chat());
  const store = await loadedStore(app);
  const first = deferred();
  const order: string[] = [];
  app.on('chooseAttachments', async () => {
    order.push('picker opened');
    await first.promise;
    order.push('picker closed');
  });
  app.on('draft', (args) => void order.push('draft ' + args.text));
  void store.act('chooseAttachments');
  void store.act('draft', { text: 'a' });
  const last = store.act('draft', { text: 'ab' });
  await settle();
  expect(order).toEqual(['picker opened']);
  first.resolve(undefined);
  await last;
  expect(order).toEqual(['picker opened', 'picker closed', 'draft a', 'draft ab']);
});

test('what the app holds never overwrites a field while the user’s own edit is in flight', async () => {
  const app = fakeApp(chat({ chatID: 'chat-a', draft: '' }));
  const { store, frame } = manual(app);
  store.start();
  await frame();
  expect(store.canSync()).toBe(true);
  const draft = field();
  syncInput(draft, 'chat-a', '', store.canSync());
  expect(draft.dataset.chat).toBe('chat-a');

  // The user types "Hel". The save is slow, and a token arrives meanwhile.
  const saving = deferred();
  app.on('draft', () => saving.promise);
  draft.value = 'Hel';
  const saved = store.act('draft', { text: 'Hel' });
  app.set(chat({ chatID: 'chat-a', draft: '' })); // the app still holds the old draft
  await frame();
  expect(store.canSync()).toBe(false);
  syncInput(draft, 'chat-a', store.getView().snapshot?.draft, store.canSync());
  expect(draft.value).toBe('Hel');

  // The save lands; the read that follows it may sync again, and agrees with the field.
  app.set(chat({ chatID: 'chat-a', draft: 'Hel' }));
  saving.resolve(undefined);
  await saved;
  await frame();
  expect(store.canSync()).toBe(true);
  syncInput(draft, 'chat-a', store.getView().snapshot?.draft, store.canSync());
  expect(draft.value).toBe('Hel');
});

test('a read that began before an action is not trusted, even if the action has finished', async () => {
  const app = fakeApp(chat({ chatID: 'chat-a', draft: 'old' }));
  const { store, frame } = manual(app);
  store.start();
  await frame();
  const reading = deferred<Snapshot>();
  app.on('snapshot', () => reading.promise);
  store.refresh();
  const read = frame();
  await store.act('draft', { text: 'new' });
  reading.resolve(chat({ chatID: 'chat-a', draft: 'old' }));
  await read;
  expect(store.canSync()).toBe(false);
});

test('another chat always takes the field, and a composing field is left alone', async () => {
  const draft = field('chat-a', 'typed in a');
  // A switch while a save is in flight: the new chat's draft wins regardless.
  syncInput(draft, 'chat-b', 'draft of b', false);
  expect(draft.value).toBe('draft of b');
  expect(draft.dataset.chat).toBe('chat-b');
  // Same chat, nothing in flight: the app's value is shown (a queued send cleared it).
  syncInput(draft, 'chat-b', '', true);
  expect(draft.value).toBe('');
  // Same chat, an edit in flight, as during IME composition: untouched.
  draft.value = 'にほ';
  syncInput(draft, 'chat-b', 'に', false);
  expect(draft.value).toBe('にほ');
  // A snapshot without the field (no editor open) changes nothing.
  syncInput(draft, 'chat-b', undefined, true);
  expect(draft.value).toBe('にほ');
  syncInput(null, 'chat-b', 'x', true);
});

test('switching chats tells the window before the first frame of the new chat', async () => {
  const app = fakeApp(chat({ chatID: 'chat-a' }));
  const store = await loadedStore(app);
  const seen: (string | undefined)[] = [];
  store.onChatChange(() => seen.push(store.getView().snapshot?.chatID));
  store.failure();
  app.set(chat({ chatID: 'chat-a', busy: true }));
  await settle();
  expect(seen).toEqual([]);
  expect(store.getView().failed).toBe(true);
  app.set(chat({ chatID: 'chat-b' }));
  await settle();
  expect(seen).toEqual(['chat-a']);
  expect(store.getView().snapshot?.chatID).toBe('chat-b');
  expect(store.getView().failed).toBe(false);
});

test('the transcript is read as a patch from the last revision, and in full when the patch does not fit', async () => {
  const question = user('Question');
  const answer = assistant('One');
  const app = fakeApp(chat({ chatID: 'chat-a', messages: [question, answer], transcriptRevision: 4 }));
  const store = await loadedStore(app);
  const asked: Record<string, unknown>[] = [];
  const longer = { ...answer, text: 'One token' };
  app.on('snapshot', (args) => {
    asked.push(args);
    const { messages: _messages, ...rest } = chat({ chatID: 'chat-a', transcriptRevision: 5 });
    return { ...rest, messagePatch: { rows: [longer] } };
  });
  store.refresh();
  await settle();
  expect(asked).toEqual([{ since: 4, chatID: 'chat-a' }]);
  const messages = store.getView().snapshot?.messages;
  expect(messages?.[0]).toBe(question);
  expect(messages?.[1]).toBe(longer);

  // A patch for rows this window never had: ask again for everything.
  asked.length = 0;
  app.on('snapshot', (args) => {
    asked.push(args);
    if ('since' in args) {
      const { messages: _messages, ...rest } = chat({ chatID: 'chat-a', transcriptRevision: 9 });
      return { ...rest, messagePatch: { rows: [], order: ['unknown'] } };
    }
    return chat({ chatID: 'chat-a', messages: [question], transcriptRevision: 9 });
  });
  store.refresh();
  await settle();
  expect(asked).toEqual([{ since: 5, chatID: 'chat-a' }, {}]);
  expect(store.getView().snapshot?.messages).toHaveLength(1);
});

test('a burst of changes is one read, and a change during a read is read again', async () => {
  const app = fakeApp(chat());
  const { store, frame, pendingFrames } = manual(app);
  let reads = 0;
  const slow = deferred<Snapshot>();
  app.on('snapshot', () => {
    reads++;
    return reads === 1 ? slow.promise : chat({ busy: true });
  });
  store.refresh();
  store.refresh();
  store.refresh();
  expect(pendingFrames()).toBe(1);
  const first = frame();
  store.refresh(); // arrives while the first read is still out
  expect(pendingFrames()).toBe(0);
  slow.resolve(chat());
  await first;
  expect(pendingFrames()).toBe(1);
  await frame();
  expect(reads).toBe(2);
  expect(store.getView().snapshot?.busy).toBe(true);
});

test('a failed action or read shows the failure and leaves the chat as it was', async () => {
  const app = fakeApp(chat({ chatID: 'chat-a' }));
  const store = await loadedStore(app);
  app.on('regenerate', () => Promise.reject(new Error('gone')));
  await expect(store.act('regenerate')).resolves.toBeUndefined();
  expect(store.getView().failed).toBe(true);
  expect(store.getView().snapshot?.chatID).toBe('chat-a');
  store.dismissFailure();
  expect(store.getView().failed).toBe(false);
  app.on('snapshot', () => ({ chatID: '' }));
  store.refresh();
  await settle();
  expect(store.getView().failed).toBe(true);
  expect(store.getView().snapshot?.chatID).toBe('chat-a');
});

test('send needs a loaded chat and something to send, and sends once', async () => {
  const app = fakeApp(chat({ loaded: false }));
  const store = await loadedStore(app);
  await store.send('Hello');
  expect(app.sent('send')).toEqual([]);
  app.set(chat({ chatID: 'chat-a', loaded: true }));
  await settle();
  await store.send('   ');
  expect(app.sent('send')).toEqual([]);
  const sending = deferred();
  app.on('send', () => sending.promise);
  const first = store.send('Hello');
  expect(store.getView().submitting).toBe(true);
  await store.send('Hello'); // Return pressed twice
  sending.resolve(undefined);
  await first;
  expect(app.sent('send')).toEqual([{ text: 'Hello', expectedChatID: 'chat-a' }]);
  expect(store.getView().submitting).toBe(false);
});
