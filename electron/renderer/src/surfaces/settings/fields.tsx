import { cn } from 'cn';
import { useEffect, useLayoutEffect, useRef, useState, type ComponentProps, type RefObject } from 'react';
import { Input } from '@/components/ui/input';
import { Textarea } from '@/components/ui/textarea';
import { useSettingsStore, useSettingsView } from './store';

type Field = HTMLInputElement | HTMLTextAreaElement;

// A text field belongs to the user while they are in it. What the app holds replaces
// what it shows only when they are elsewhere and nothing they typed is still on its
// way: an older echo must never undo a keystroke.
export function useSyncedText(field: RefObject<Field | null>, value: string) {
  const store = useSettingsStore();
  const reads = useSettingsView((view) => view.reads);
  useLayoutEffect(() => {
    const node = field.current;
    if (!node || node.value === value) return;
    if (document.activeElement === node || !store.canSync()) return;
    node.value = value;
  }, [field, value, reads, store]);
}

interface TextProps {
  /** What the app holds. */
  value: string;
  /** Called with the whole text at every change. */
  onText: (text: string) => void;
}

/** A one-line field that tells the app what it holds as it is typed in. */
export function TextField({ value, onText, ...props }: TextProps & Omit<ComponentProps<typeof Input>, 'value'>) {
  const store = useSettingsStore();
  const field = useRef<HTMLInputElement>(null);
  useSyncedText(field, value);
  return (
    <Input
      ref={field}
      defaultValue={value}
      autoComplete="off"
      autoCapitalize="off"
      spellCheck={false}
      onInput={(event) => onText(event.currentTarget.value)}
      // Left alone again: show what the app holds, should it differ.
      onBlur={store.refresh}
      {...props}
    />
  );
}

/** The same, on several lines. */
export function TextArea({ value, onText, ...props }: TextProps & Omit<ComponentProps<typeof Textarea>, 'value'>) {
  const store = useSettingsStore();
  const field = useRef<HTMLTextAreaElement>(null);
  useSyncedText(field, value);
  return (
    <Textarea
      ref={field}
      defaultValue={value}
      autoComplete="off"
      autoCapitalize="off"
      spellCheck={false}
      onInput={(event) => onText(event.currentTarget.value)}
      onBlur={store.refresh}
      {...props}
    />
  );
}

/**
 * A field for a whole number, as digits. It is sent when it is committed (Return, or
 * leaving the field), not as it is typed: the app keeps each value it is sent within
 * its range, and would replace a half-typed number under the cursor.
 */
export function DigitsField({
  value,
  accepts,
  onCommit,
  className,
  ...props
}: {
  value: string;
  /** Whether these digits are a number the setting can hold. */
  accepts: (digits: string) => boolean;
  onCommit: (digits: string) => void;
} & Omit<ComponentProps<typeof Input>, 'value'>) {
  const store = useSettingsStore();
  const reads = useSettingsView((view) => view.reads);
  const field = useRef<HTMLInputElement>(null);
  const editing = useRef(false);
  useLayoutEffect(() => {
    const node = field.current;
    if (node && !editing.current && store.canSync() && node.value !== value) node.value = value;
  }, [value, reads, store]);
  const commit = () => {
    const node = field.current;
    if (!node || !editing.current) return;
    editing.current = false;
    const digits = node.value;
    if (digits !== value && accepts(digits)) onCommit(digits);
    else node.value = value;
  };
  return (
    <Input
      ref={field}
      defaultValue={value}
      inputMode="numeric"
      autoComplete="off"
      spellCheck={false}
      className={cn('text-right tabular-nums', className)}
      onInput={(event) => {
        editing.current = true;
        const digits = event.currentTarget.value.replace(/\D/g, '');
        if (digits !== event.currentTarget.value) event.currentTarget.value = digits;
      }}
      onBlur={commit}
      onKeyDown={(event) => {
        if (event.key === 'Enter') commit();
        if (event.key === 'Escape' && editing.current) {
          // Their edit is dropped, and nothing else is.
          event.stopPropagation();
          editing.current = false;
          event.currentTarget.value = value;
        }
      }}
      {...props}
    />
  );
}

/**
 * What a control shows while the user moves it: their own value, until the app has
 * answered everything they did. A slider follows the pointer, not the echo.
 */
export function useMoved<T>(value: T): [T, (next: T) => void] {
  const store = useSettingsStore();
  const reads = useSettingsView((view) => view.reads);
  const [moved, setMoved] = useState<{ to: T } | null>(null);
  useEffect(() => {
    if (store.canSync()) setMoved(null);
  }, [reads, store]);
  return [moved ? moved.to : value, (next) => setMoved({ to: next })];
}
