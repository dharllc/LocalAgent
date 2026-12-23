import { cn } from 'cn';
import type { LucideIcon } from 'lucide-react';
import type { ComponentProps, ReactNode } from 'react';

/**
 * There is nothing here yet, or nothing to show, and why: an icon in a tile, a title, a
 * sentence, and what can be done. `page` fills a window or its content area; `card` sits
 * in a card where the list would be. What follows the buttons (`children`) is the page's.
 */
export function EmptyState({
  icon: Icon,
  title,
  description,
  actions,
  size = 'page',
  className,
  children,
  ...props
}: {
  icon: LucideIcon;
  title: ReactNode;
  description?: ReactNode;
  actions?: ReactNode;
  size?: 'page' | 'card';
} & Omit<ComponentProps<'section'>, 'title'>) {
  const page = size === 'page';
  // The window's own heading; in a card, one of the page's sections.
  const Heading = page ? 'h1' : 'h2';
  return (
    <section
      data-size={size}
      className={cn(
        'flex flex-col items-center text-center',
        page
          ? 'mx-auto min-h-full w-full max-w-[480px] justify-center gap-3 p-6'
          : 'gap-3 px-8 py-8',
        className
      )}
      {...props}
    >
      <span
        className={cn(
          'chrome grid shrink-0 place-items-center bg-muted text-muted-foreground',
          page ? 'size-12 rounded-xl' : 'size-10 rounded-lg'
        )}
      >
        <Icon className={page ? 'size-6' : 'size-5'} aria-hidden />
      </span>
      <div className="flex flex-col gap-1">
        <Heading className={cn('font-semibold tracking-tight', page ? 'text-xl' : 'text-lg')}>{title}</Heading>
        {description ? (
          <p className="mx-auto max-w-lg text-sm text-muted-foreground select-text">{description}</p>
        ) : null}
      </div>
      {actions ? <div className="chrome flex flex-wrap justify-center gap-2 pt-1">{actions}</div> : null}
      {children}
    </section>
  );
}
