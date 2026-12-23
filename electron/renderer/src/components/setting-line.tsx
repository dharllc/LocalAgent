import { cn } from 'cn';
import { Undo2Icon } from 'lucide-react';
import type { ComponentProps, ReactNode } from 'react';
import { Hint } from '@/components/hint';
import { IconButton } from '@/components/icon-button';

// What a generation setting looks like wherever it is set: a chat's own settings, and
// Settings > Models for every model or one. The app words every part of it.

/** Goes back to inheriting what is set further up. */
export function ResetButton({
  tip,
  ...props
}: { tip: string } & Omit<ComponentProps<typeof IconButton>, 'label' | 'tip' | 'children'>) {
  return (
    <IconButton label="Reset" tip={tip} size="icon-sm" {...props}>
      <Undo2Icon />
    </IconButton>
  );
}

/** The columns of a line: its name, the way back to what it inherits, and its control. */
export const settingGrid = 'grid min-h-8 grid-cols-[8.5rem_1.5rem_minmax(0,1fr)] items-center gap-x-1';

/**
 * One setting on one line: its name, then the control that sets it with the value in effect.
 * A name in bold is one that is set here, and has the way back to inheriting it beside it.
 * What the setting does, and where its value comes from, are the name's tooltip.
 */
export function SettingLine({
  title,
  help,
  sourceLabel,
  overridden,
  onReset,
  testids,
  children,
  className,
  ...props
}: {
  title: string;
  help: string;
  sourceLabel: string;
  overridden: boolean;
  onReset: () => void;
  testids: { source: string; reset: string };
  children: ReactNode;
} & Omit<ComponentProps<'div'>, 'title'>) {
  return (
    <div
      className={cn('chrome', settingGrid, className)}
      {...props}
    >
      <Hint
        side="top"
        align="start"
        text={
          <span className="flex flex-col gap-1">
            <span>{help}</span>
            <span className="opacity-70">{sourceLabel}</span>
          </span>
        }
      >
        <span className={cn('truncate text-sm', overridden && 'font-semibold')}>
          {title}
          <span data-testid={testids.source} className="sr-only">
            {sourceLabel}
          </span>
        </span>
      </Hint>
      {overridden ? (
        <ResetButton tip="Go back to the inherited value" data-testid={testids.reset} onClick={onReset} />
      ) : (
        <span />
      )}
      <div className="flex min-w-0 items-center justify-end gap-3 pl-2">{children}</div>
    </div>
  );
}

/** The value a slider stands at, in a column of its own so that the slider never moves under the pointer. */
export function SettingValue({ className, ...props }: ComponentProps<'span'>) {
  return (
    <span
      className={cn('w-20 shrink-0 text-right text-sm whitespace-nowrap text-muted-foreground tabular-nums', className)}
      {...props}
    />
  );
}

/**
 * A field for a number, at the end of its line and as wide as the largest seed, with its unit
 * after it. Empty, it says in its placeholder what having no number means: "No limit", "Random".
 */
export function SettingField({ unit, children }: { unit?: string; children: ReactNode }) {
  return (
    <span className="flex w-52 max-w-full items-center gap-2 [&>input]:min-w-0 [&>input]:flex-1 [&>input]:text-right [&>input]:tabular-nums">
      {children}
      {unit ? <span className="shrink-0 text-sm text-muted-foreground">{unit}</span> : null}
    </span>
  );
}
