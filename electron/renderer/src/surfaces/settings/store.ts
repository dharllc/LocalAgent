import { createContext, useContext, useSyncExternalStore } from 'react';
import type { Bridge } from '@/lib/bridge';
import type { SettingsSnapshot } from './types';

export interface SettingsView {
  snapshot: SettingsSnapshot | undefined;
  /** The window could not complete an action, or could not read its state. */
  failed: boolean;
  /** How many snapshots have been read. A field looks again at what the app holds after each. */
  reads: number;
}

interface Job {
  command: string;
  args: Record<string, unknown>;
  /** A later job with the same key, made before this one is sent, takes its place. */
  key?: string;
  done: Promise<void>;
  finish: () => void;
}

export type SettingsStore = ReturnType<typeof createSettingsStore>;

// Every read parses a new object. A part that did not change keeps its previous value,
// so a tab that reads `general` is not drawn again because a server started.
function share(previous: SettingsSnapshot | undefined, next: SettingsSnapshot): SettingsSnapshot {
  if (!previous) return next;
  const shared = { ...next } as Record<string, unknown>;
  const before = previous as unknown as Record<string, unknown>;
  for (const [key, value] of Object.entries(next)) {
    if (value !== null && typeof value === 'object' && JSON.stringify(before[key]) === JSON.stringify(value))
      shared[key] = before[key];
  }
  return shared as unknown as SettingsSnapshot;
}

// The one place the window's state lives: the last snapshot the app gave. A control
// changes it only by asking the app (act), and the window reads again whenever the app
// says something it showed is out of date.
export function createSettingsStore(
  api: Bridge,
  schedule: (callback: () => void) => number = (callback) => requestAnimationFrame(callback)
) {
  let view: SettingsView = { snapshot: undefined, failed: false, reads: 0 };
  // Counts what the user has done. The snapshot on screen answers all of it only when it
  // was read with nothing on its way, and nothing has been done since.
  let revision = 0;
  let answered = 0;
  let running = false;
  let fetching = false;
  let needsRefresh = false;
  let scheduled = 0;
  const queue: Job[] = [];
  const listeners = new Set<() => void>();

  function update(change: Partial<SettingsView>) {
    view = { ...view, ...change };
    for (const listener of [...listeners]) listener();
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
    const busy = running;
    try {
      const snapshot = await api.request<SettingsSnapshot>('settings.snapshot');
      if (snapshot?.surface !== 'settings') throw new Error('Settings unavailable');
      if (atRevision === revision && !busy && !running) answered = revision;
      update({ snapshot: share(view.snapshot, snapshot), reads: view.reads + 1 });
    } catch {
      update({ failed: true });
    } finally {
      fetching = false;
      if (needsRefresh) refresh();
    }
  }

  // Actions reach the app one at a time, in the order they were made.
  async function work() {
    if (running) return;
    running = true;
    for (let job = queue.shift(); job; job = queue.shift()) {
      try {
        await api.request(job.command, job.args);
      } catch {
        update({ failed: true });
      }
      job.finish();
    }
    running = false;
    refresh();
  }

  /**
   * Asks the app to do something. With a `key`, only the newest of the actions still
   * waiting under that key is sent: a slider being dragged, or a field being typed in.
   */
  function act(command: string, args: Record<string, unknown> = {}, key?: string): Promise<void> {
    revision++;
    const last = queue.at(-1);
    if (key && last?.key === key) {
      last.command = command;
      last.args = args;
      return last.done;
    }
    let finish = () => {};
    const done = new Promise<void>((resolve) => {
      finish = resolve;
    });
    queue.push({ command, args, key, done, finish });
    void work();
    return done;
  }

  return {
    act,
    /**
     * Asks the app for something at once, out of turn with the actions, and answers with
     * what it said: a copy, whose button says when it is done.
     */
    request: <T = unknown>(command: string, args: Record<string, unknown> = {}) => api.request<T>(command, args),
    refresh,
    dismissFailure: () => update({ failed: false }),
    /**
     * Whether the snapshot on screen may replace what a field shows. Not while something
     * the user did is on its way: that answer would be older than what they typed.
     */
    canSync: () => answered === revision && !running,
    getView: () => view,
    subscribe(listener: () => void) {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
    /** Follows the app's change notifications. Returns how to stop. */
    start() {
      const stop = api.onChange(refresh);
      refresh();
      return stop;
    },
  };
}

export const SettingsContext = createContext<SettingsStore | null>(null);

export function useSettingsStore(): SettingsStore {
  const store = useContext(SettingsContext);
  if (!store) throw new Error('No settings store');
  return store;
}

export function useSettingsView<T>(select: (view: SettingsView) => T): T {
  const store = useSettingsStore();
  return useSyncExternalStore(store.subscribe, () => select(store.getView()));
}

/** One part of the snapshot. Only read where the window has its first snapshot. */
export function useSettings<T>(select: (snapshot: SettingsSnapshot) => T): T {
  return useSettingsView((view) => select(view.snapshot as SettingsSnapshot));
}
