import { createContext, useContext, useSyncExternalStore } from 'react';
import type { Bridge } from '@/lib/bridge';
import { share } from '@/lib/share';
import type { AnalyticsSnapshot } from './types';

export interface AnalyticsView {
  snapshot: AnalyticsSnapshot | undefined;
  /** The window could not complete an action, or could not read the dashboard. */
  failed: boolean;
}

export { share };

export type AnalyticsStore = ReturnType<typeof createAnalyticsStore>;

// The one place the window's state lives. The dashboard is the app's: this window
// reads it whole, asks for changes one command at a time, and reads it again whenever
// it is told that something changed. Nothing here is computed from it.
export function createAnalyticsStore(
  api: Bridge,
  schedule: (callback: () => void) => number = (callback) => requestAnimationFrame(callback)
) {
  let view: AnalyticsView = { snapshot: undefined, failed: false };
  let commands: Promise<unknown> = Promise.resolve();
  let fetching = false;
  let needsRefresh = false;
  let scheduled = 0;
  const listeners = new Set<() => void>();

  function update(change: Partial<AnalyticsView>) {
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
    try {
      const next = await api.request<AnalyticsSnapshot>('analytics.snapshot');
      if (next?.surface !== 'analytics') throw new Error('Analytics unavailable');
      update({ snapshot: share(view.snapshot, next) });
    } catch {
      update({ failed: true });
    } finally {
      fetching = false;
      if (needsRefresh) refresh();
    }
  }

  /** Asks the app for one change, in the order asked, and shows what came of it. */
  function act(command: string, args: Record<string, unknown> = {}): Promise<void> {
    const work = commands
      .then(() => api.request(command, args))
      .then(
        () => undefined,
        () => update({ failed: true })
      )
      .finally(refresh);
    commands = work;
    return work;
  }

  return {
    act,
    refresh,
    dismissFailure: () => update({ failed: false }),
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

export const AnalyticsContext = createContext<AnalyticsStore | null>(null);

export function useAnalyticsStore(): AnalyticsStore {
  const store = useContext(AnalyticsContext);
  if (!store) throw new Error('No analytics store');
  return store;
}

export function useAnalyticsView<T>(select: (view: AnalyticsView) => T): T {
  const store = useAnalyticsStore();
  return useSyncExternalStore(store.subscribe, () => select(store.getView()));
}

/** One part of the snapshot. A component re-renders only when that part changes. */
export function useAnalytics<T>(select: (snapshot: AnalyticsSnapshot) => T): T {
  return useAnalyticsView((view) => select(view.snapshot as AnalyticsSnapshot));
}
