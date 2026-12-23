import { cn } from 'cn';
import type { ReactNode } from 'react';

/**
 * The heading over a section's card, in Settings and in Analytics alike: its title, a
 * line under it when the section needs one, and at its right a count or a control.
 */
export function SectionHeading({
  id,
  title,
  subtitle,
  aside,
  className,
}: {
  /** For the section's `aria-labelledby`. */
  id?: string;
  title?: ReactNode;
  subtitle?: ReactNode;
  aside?: ReactNode;
  className?: string;
}) {
  return (
    <header className={cn('chrome flex min-h-5 items-end justify-between gap-3', className)}>
      <div className="min-w-0 flex-1">
        <h2 id={id} className="text-sm font-semibold">
          {title}
        </h2>
        {subtitle ? <p className="text-xs text-muted-foreground select-text">{subtitle}</p> : null}
      </div>
      {aside ? <div className="flex shrink-0 items-center">{aside}</div> : null}
    </header>
  );
}
