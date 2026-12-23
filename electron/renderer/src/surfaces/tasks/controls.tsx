import { useId, type ReactNode } from 'react';
import { MiddleTruncate } from '@/components/middle-truncate';
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/components/ui/select';
import type { Option } from './types';

// The parts the Tasks window's forms are made of: a labelled setting, a menu of the app's
// options, and a folder as the app writes it.

/**
 * One setting: its name, the value in effect when the control does not say it, the
 * control, a note. The name labels the control (`htmlFor`), or, for a setting of more
 * than one part, the group they make.
 */
export function Field({
  label,
  htmlFor,
  value,
  note,
  children,
}: {
  label: string;
  htmlFor?: string;
  value?: ReactNode;
  note?: ReactNode;
  children: ReactNode;
}) {
  const name = useId();
  return (
    <div
      className="flex flex-col gap-1.5"
      {...(htmlFor ? {} : { role: 'group', 'aria-labelledby': name })}
    >
      <div className="chrome flex min-h-5 items-baseline justify-between gap-2">
        {htmlFor ? (
          <label htmlFor={htmlFor} className="text-sm font-medium">
            {label}
          </label>
        ) : (
          <span id={name} className="text-sm font-medium">
            {label}
          </span>
        )}
        {value}
      </div>
      {children}
      {note ? <p className="text-xs text-muted-foreground select-text">{note}</p> : null}
    </div>
  );
}

/** A menu of the app's options. */
export function Choice({
  id,
  testid,
  value,
  options,
  placeholder,
  disabled,
  className,
  onChoose,
}: {
  id: string;
  testid: string;
  value: string | undefined;
  options: Option[];
  placeholder?: string;
  disabled?: boolean;
  /** The trigger's width: all of its room unless told otherwise. */
  className?: string;
  onChoose: (id: string) => void;
}) {
  const chosen = options.find((option) => option.id === value);
  return (
    // An empty value is no choice: the menu then shows its placeholder.
    <Select value={chosen ? chosen.id : ''} onValueChange={onChoose} disabled={disabled}>
      <SelectTrigger id={id} data-testid={testid} className={className ?? 'w-full'}>
        <SelectValue placeholder={placeholder}>
          {/* A long name loses its middle: the end tells two models apart. */}
          {chosen ? <MiddleTruncate text={chosen.label} tail={10} /> : null}
        </SelectValue>
      </SelectTrigger>
      <SelectContent className="max-w-96">
        {options.map((option) => (
          <SelectItem
            key={option.id}
            value={option.id}
            title={option.label}
            data-testid={testid + '-option'}
            data-id={option.id}
          >
            {option.label}
          </SelectItem>
        ))}
      </SelectContent>
    </Select>
  );
}

/** A path, in a box that cuts it in the middle. */
export function PathBox({ path, testid, empty }: { path: string | undefined; testid: string; empty?: string }) {
  return (
    <span className="flex h-7 min-w-0 flex-1 items-center rounded-md border bg-muted/50 px-2 text-sm">
      {path ? (
        <MiddleTruncate data-testid={testid} text={path} title={path} className="select-text" />
      ) : (
        <span data-testid={testid} className="text-muted-foreground">
          {empty}
        </span>
      )}
    </span>
  );
}
