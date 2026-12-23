import { useEffect, useLayoutEffect, useState, type RefObject } from 'react';
import { useTasksStore, useTasksView } from './store';

// A text field belongs to the user while they are in it. What the app holds replaces
// what it shows only when they are elsewhere and nothing they typed is still on its
// way: an older echo must never undo a keystroke.
export function useSyncedText(field: RefObject<HTMLTextAreaElement | HTMLInputElement | null>, value: string) {
  const store = useTasksStore();
  const reads = useTasksView((view) => view.reads);
  useLayoutEffect(() => {
    const node = field.current;
    if (!node || node.value === value) return;
    if (document.activeElement === node || !store.canSync()) return;
    node.value = value;
  }, [field, value, reads, store]);
}

/**
 * What a control shows while the user moves it: their own value, until the app has
 * answered everything they did. A slider follows the pointer, not the echo.
 */
export function useMoved<T>(value: T): [T, (next: T) => void] {
  const store = useTasksStore();
  const reads = useTasksView((view) => view.reads);
  const [moved, setMoved] = useState<{ to: T } | null>(null);
  useEffect(() => {
    if (store.canSync()) setMoved(null);
  }, [reads, store]);
  return [moved ? moved.to : value, (next) => setMoved({ to: next })];
}
