import { createContext, useContext, useRef, useSyncExternalStore } from 'react';
import type { Bridge } from '@/lib/bridge';
import { share } from '@/lib/share';
import type { TasksSnapshot } from './types';

export interface TasksView {
  snapshot: TasksSnapshot | undefined;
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

export type TasksStore = ReturnType<typeof createTasksStore>;

// The one place the window's state lives: the last snapshot the app gave. The task, its
// settings and its runs are the app's. A control changes them only by asking the app
// (act), and the window reads again whenever the app says something it showed is out of
// date: a setting saved, a run the tool wrote while the window was open.
export function createTasksStore(
  api: Bridge,
  schedule: (callback: () => void) => number = (callback) => requestAnimationFrame(callback)
) {
  let view: TasksView = { snapshot: undefined, failed: false, reads: 0 };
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

  function update(change: Partial<TasksView>) {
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
      const snapshot = await api.request<TasksSnapshot>('tasks.snapshot');
      if (snapshot?.surface !== 'tasks') throw new Error('Tasks unavailable');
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
   * waiting under that key is sent: the slider being dragged, the instructions being typed.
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

export const TasksContext = createContext<TasksStore | null>(null);

export function useTasksStore(): TasksStore {
  const store = useContext(TasksContext);
  if (!store) throw new Error('No tasks store');
  return store;
}

export function useTasksView<T>(select: (view: TasksView) => T): T {
  const store = useTasksStore();
  return useSyncExternalStore(store.subscribe, () => select(store.getView()));
}

/** One part of the snapshot. Only read where the window has its first snapshot. */
export function useTasks<T>(select: (snapshot: TasksSnapshot) => T): T {
  return useTasksView((view) => select(view.snapshot as TasksSnapshot));
}

/** What a dialog showed last, so that it keeps its words while it closes. */
export function useLast<T>(value: T | undefined): T | undefined {
  const last = useRef<T | undefined>(undefined);
  if (value !== undefined) last.current = value;
  return last.current;
}
