import { cn } from 'cn';
import { TriangleAlertIcon } from 'lucide-react';
import type { ComponentProps, ComponentType } from 'react';

const tones = {
  muted: 'text-muted-foreground',
  warning: 'text-warning',
  error: 'text-destructive',
  info: 'text-info',
};

/**
 * A line under a control or in a list that says what is wrong or needs care: an icon and
 * the words, never colour alone. The same in every window: `xs` under a field or in a
 * card, `sm` where the text around it is the interface's size.
 */
export function InlineNote({
  tone = 'muted',
  icon: Icon = TriangleAlertIcon,
  size = 'xs',
  className,
  children,
  ...props
}: {
  tone?: keyof typeof tones;
  /** Its sign: a warning triangle unless the note is of another kind. */
  icon?: ComponentType<{ className?: string; 'aria-hidden'?: boolean }>;
  size?: 'xs' | 'sm';
} & ComponentProps<'p'>) {
  return (
    <p
      data-tone={tone}
      className={cn(
        'flex items-start select-text',
        size === 'xs' ? 'gap-1.5 text-xs' : 'gap-2 text-sm',
        tones[tone],
        className
      )}
      {...props}
    >
      <Icon aria-hidden className={cn('size-3.5 shrink-0', size === 'xs' ? 'mt-px' : 'mt-0.5')} />
      <span className="min-w-0">{children}</span>
    </p>
  );
}
