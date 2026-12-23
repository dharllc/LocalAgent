import { createContext, useContext, useSyncExternalStore } from 'react';
import type { Bridge } from '@/lib/bridge';
import { mergeSnapshot, shareStructure } from './state';
import type { Snapshot, SnapshotReply } from './types';

// Sidebar and model-list actions belong to the window and may arrive just after
// the previous chat closed. Message, draft, and permission actions belong to a chat.
const windowActions = new Set([
  'search',
  'newChat',
  'selectChat',
  'deleteChat',
  'refreshModels',
  'pickerClose',
  'pickerOpen',
  // A trace names its chat by id, whichever chat the window shows when it is sent.
  'copyTrace',
  'dismissTrace',
]);

export interface ChatView {
  snapshot: Snapshot | undefined;
  /** The window could not complete an action, or could not read its state. */
  failed: boolean;
  /** A send is on its way to the app. */
  submitting: boolean;
}

export type ChatStore = ReturnType<typeof createChatStore>;

// The one place the window's state lives. Components read it through useChat and
// change it only by asking the app (act); nothing here is a second copy of the chat.
export function createChatStore(
  api: Bridge,
  schedule: (callback: () => void) => number = (callback) => requestAnimationFrame(callback)
) {
  let view: ChatView = { snapshot: undefined, failed: false, submitting: false };
  let revision = 0;
  let pending = 0;
  let canSync = true;
  let mutations: Promise<unknown> = Promise.resolve();
  let fetching = false;
  let needsRefresh = false;
  let scheduled = 0;
  const listeners = new Set<() => void>();
  const chatListeners = new Set<() => void>();

  const request = <T = unknown>(command: string, args: Record<string, unknown> = {}) =>
    api.request<T>(command, args);

  function update(change: Partial<ChatView>) {
    view = { ...view, ...change };
    for (const listener of [...listeners]) listener();
  }

  function failure() {
    update({ failed: true });
  }

  function refresh() {
    needsRefresh = true;
    if (!scheduled && !fetching) scheduled = schedule(read);
  }

  async function read() {
    scheduled = 0;
    needsRefresh = false;
    fetching = true;
    const atRevision = revision;
    const hadPending = pending > 0;
    try {
      const previous = view.snapshot;
      const baseline =
        previous?.transcriptRevision != null
          ? { since: previous.transcriptRevision, chatID: previous.chatID }
          : {};
      let next = mergeSnapshot(previous, await request<SnapshotReply>('snapshot', baseline));
      if (!next) next = mergeSnapshot(undefined, await request<SnapshotReply>('snapshot'));
      if (!next?.chatID) throw new Error('Chat unavailable');
      // A field shows what the app holds only when nothing the user did was in flight
      // while this was read. Otherwise the answer is older than what they have typed.
      canSync = atRevision === revision && !hadPending && !pending;
      const switched = previous?.chatID !== next.chatID;
      if (switched) for (const listener of [...chatListeners]) listener();
      update({ snapshot: shareStructure(previous, next), ...(switched ? { failed: false } : {}) });
    } catch {
      failure();
    } finally {
      fetching = false;
      if (needsRefresh) refresh();
    }
  }

  // Preserve UI order when a chat is switched while a picker or a save is in flight.
  // The bridge checks expectedChatID before applying a queued command to the window.
  function act<T = unknown>(command: string, args: Record<string, unknown> = {}): Promise<T | undefined> {
    const expectedChatID = windowActions.has(command) ? undefined : view.snapshot?.chatID;
    const current = ++revision;
    pending++;
    const work = mutations.then(() =>
      request<T>(command, { ...args, ...(expectedChatID ? { expectedChatID } : {}) })
    );
    const settled = work
      .catch(() => {
        failure();
        return undefined;
      })
      .finally(() => {
        pending--;
        if (current === revision || !pending) refresh();
      });
    mutations = settled;
    return settled;
  }

  /**
   * Opens another of the app's windows (Settings, Analytics, Tasks) once what was asked before
   * it has been, so the app knows which server or skill to show, without holding what is
   * asked after it until that window has loaded.
   */
  function openWindow(
    command: 'aux.settings' | 'aux.analytics' | 'aux.tasks',
    args: Record<string, unknown> = {}
  ): Promise<void> {
    return mutations.then(() => request(command, args)).then(
      () => undefined,
      () => failure()
    );
  }

  async function send(text: string) {
    const snapshot = view.snapshot;
    if (!snapshot?.loaded || view.submitting || (!text.trim() && !snapshot.attachments.length)) return;
    update({ submitting: true });
    try {
      await act('send', { text });
    } finally {
      update({ submitting: false });
      refresh();
    }
  }

  return {
    request,
    act,
    openWindow,
    send,
    refresh,
    failure,
    dismissFailure: () => update({ failed: false }),
    /** Whether the snapshot just delivered may overwrite what is in a text field. */
    canSync: () => canSync,
    getView: () => view,
    subscribe(listener: () => void) {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
    /** Called as the window moves to another chat, before its first frame is shown. */
    onChatChange(listener: () => void) {
      chatListeners.add(listener);
      return () => void chatListeners.delete(listener);
    },
    /** Follows the app's change notifications. Returns how to stop. */
    start() {
      const stop = api.onChange(refresh);
      refresh();
      return stop;
    },
  };
}

export const ChatContext = createContext<ChatStore | null>(null);

export function useChatStore(): ChatStore {
  const store = useContext(ChatContext);
  if (!store) throw new Error('No chat store');
  return store;
}

export function useChatView<T>(select: (view: ChatView) => T): T {
  const store = useChatStore();
  return useSyncExternalStore(store.subscribe, () => select(store.getView()));
}

/** One part of the snapshot. A component re-renders only when that part changes. */
export function useChat<T>(select: (snapshot: Snapshot) => T): T {
  return useChatView((view) => select(view.snapshot as Snapshot));
}
