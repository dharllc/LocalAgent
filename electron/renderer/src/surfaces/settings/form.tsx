import { cn } from 'cn';
import { ChevronRightIcon } from 'lucide-react';
import { Collapsible } from 'radix-ui';
import { useId, type ComponentProps, type ReactNode } from 'react';
import { SectionHeading } from '@/components/section-heading';
import { settingGrid } from '@/components/setting-line';
import { Card } from '@/components/ui/card';

// What every tab is laid out with: a column of sections, each a titled card of lines. A
// line puts its words on the left and its control on the right, on one grid for the whole
// window; one that has more to it opens in place. Controls, hints, notes and marks are the
// app's shared ones (components/), so a tab looks as the chat and Analytics windows do.

/** One tab's content: its title, with what can be added to it at its right, then its sections. */
export function Pane({
  title,
  actions,
  children,
  ...props
}: { title: string; actions?: ReactNode; children: ReactNode } & ComponentProps<'div'>) {
  return (
    <div className="mx-auto flex w-full max-w-[720px] flex-col gap-5 px-8 pt-5 pb-8" {...props}>
      <header className="chrome flex min-h-7 items-center gap-1">
        <h1 className="flex-1 text-xl font-semibold tracking-tight">{title}</h1>
        {actions}
      </header>
      {children}
    </div>
  );
}

export function Section({
  title,
  aside,
  footer,
  children,
  className,
  ...props
}: {
  title?: ReactNode;
  /** Sits opposite the title: a choice, a button. */
  aside?: ReactNode;
  /** Small secondary text under the card. */
  footer?: ReactNode;
  children: ReactNode;
} & Omit<ComponentProps<'section'>, 'title'>) {
  const heading = useId();
  return (
    <section aria-labelledby={title ? heading : undefined} className="flex flex-col gap-1.5" {...props}>
      {title || aside ? <SectionHeading id={heading} title={title} aside={aside} className="min-h-6 items-center" /> : null}
      <Card className={cn('gap-0 divide-y overflow-hidden p-0', className)}>{children}</Card>
      {footer ? <Footnote>{footer}</Footnote> : null}
    </section>
  );
}

/** The note under a section: what the section is for, in a sentence. */
export function Footnote({ className, ...props }: ComponentProps<'div'>) {
  return <div className={cn('flex flex-col gap-1 text-xs text-muted-foreground select-text', className)} {...props} />;
}

/** A row of a section: what it is on the left, the control that sets it on the right. */
export function Row({
  label,
  description,
  htmlFor,
  children,
  className,
  disabled,
  ...props
}: {
  label: ReactNode;
  description?: ReactNode;
  /** The control's id, so that clicking the words works it. */
  htmlFor?: string;
  children?: ReactNode;
  disabled?: boolean;
} & ComponentProps<'div'>) {
  return (
    <div
      data-disabled={disabled || undefined}
      className={cn('flex min-h-11 items-center gap-6 px-4 py-2', className)}
      {...props}
    >
      <div className={cn('flex min-w-0 flex-1 flex-col', disabled && 'opacity-50')}>
        <label htmlFor={htmlFor} className="chrome text-sm">
          {label}
        </label>
        {description ? <p className="text-xs text-muted-foreground">{description}</p> : null}
      </div>
      {children ? <div className="chrome flex shrink-0 items-center gap-2">{children}</div> : null}
    </div>
  );
}

/**
 * A line of a list that opens in place: its sign, its name, a word about it, what is at its
 * end and its controls, which work whether or not it is open; and under it, once it is open,
 * the rest. However long its words are, the controls keep their place.
 */
export function Fold({
  open,
  onToggle,
  lead,
  name,
  detail,
  aside,
  controls,
  children,
  ...props
}: {
  open: boolean;
  onToggle: () => void;
  /** The mark for the state it is in. */
  lead?: ReactNode;
  name: ReactNode;
  detail?: ReactNode;
  /** Words at the end of the line, beside the controls. They may take up to half of it. */
  aside?: ReactNode;
  controls?: ReactNode;
  children: ReactNode;
} & Omit<ComponentProps<typeof Collapsible.Root>, 'open' | 'onOpenChange'>) {
  return (
    <Collapsible.Root open={open} onOpenChange={onToggle} {...props}>
      <div className={cn('flex items-center gap-3 pr-4 hover:bg-accent/40', open && 'bg-accent/40')}>
        <Collapsible.Trigger
          data-testid="fold-toggle"
          className="chrome flex min-h-10 min-w-0 flex-1 items-center gap-2 pl-3 text-left -outline-offset-2"
        >
          <ChevronRightIcon
            className={cn('size-3.5 shrink-0 text-muted-foreground transition-transform', open && 'rotate-90')}
            aria-hidden
          />
          {lead}
          <span data-testid="fold-name" className="flex min-w-0 shrink-[0.2] text-sm">
            {name}
          </span>
          <span data-testid="fold-detail" className="flex min-w-0 flex-1 gap-1.5 text-xs text-muted-foreground">
            {detail}
          </span>
          {aside ? (
            <span
              data-testid="fold-aside"
              className="flex max-w-1/2 shrink-0 items-center gap-2.5 text-xs text-muted-foreground tabular-nums"
            >
              {aside}
            </span>
          ) : null}
        </Collapsible.Trigger>
        {controls ? <div className="chrome flex shrink-0 items-center gap-3">{controls}</div> : null}
      </div>
      <Collapsible.Content data-testid="fold-content" className="flex flex-col gap-3 border-t py-3 pr-4 pl-8.5">
        {children}
      </Collapsible.Content>
    </Collapsible.Root>
  );
}

/** A line inside an opened row, on the grid its settings are on: a name, and what it holds. */
export function Line({
  label,
  htmlFor,
  aside,
  tall,
  words,
  children,
  className,
  ...props
}: {
  label: ReactNode;
  htmlFor?: string;
  /** Beside the name: the way back to what is inherited. */
  aside?: ReactNode;
  /** What it holds is a field of several lines: the name stays at the top. */
  tall?: boolean;
  /** What it holds is words, which may take several lines: the name is beside the first. */
  words?: boolean;
  children: ReactNode;
} & ComponentProps<'div'>) {
  return (
    <div className={cn(settingGrid, tall && 'items-start', words && 'items-baseline py-1.5', className)} {...props}>
      <label htmlFor={htmlFor} className={cn('chrome text-sm', tall && 'pt-1.5')}>
        {label}
      </label>
      <span className={cn('flex', tall && 'pt-0.5')}>{aside}</span>
      <div className="min-w-0 pl-2">{children}</div>
    </div>
  );
}

/** A row that lays itself out. */
export function Cell({ className, ...props }: ComponentProps<'div'>) {
  return <div className={cn('px-4 py-3', className)} {...props} />;
}

/** A row of buttons under a list: the ways in on the left, what is rarely needed on the right. */
export function Actions({ className, ...props }: ComponentProps<'div'>) {
  return <div className={cn('chrome flex flex-wrap items-center gap-2', className)} {...props} />;
}

/** Secondary words in a card: an empty list, a status line. */
export function Quiet({ className, ...props }: ComponentProps<'p'>) {
  return <p className={cn('text-sm text-muted-foreground select-text', className)} {...props} />;
}
