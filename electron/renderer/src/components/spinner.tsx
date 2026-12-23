import { cn } from 'cn';
import { LoaderCircleIcon } from 'lucide-react';

/**
 * Something is under way. With a label it is an image with that name, for a spinner that
 * stands alone; without one it is decoration beside words that already say it.
 */
export function Spinner({ label, className }: { label?: string; className?: string }) {
  return (
    <LoaderCircleIcon
      {...(label ? { role: 'img', 'aria-label': label } : { 'aria-hidden': true })}
      className={cn('size-3.5 shrink-0 animate-spin text-muted-foreground', className)}
    />
  );
}
