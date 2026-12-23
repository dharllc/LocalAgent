import { cn } from 'cn';
import { AlertCircleIcon, InfoIcon, TriangleAlertIcon, XIcon } from 'lucide-react';
import type { ComponentProps, ReactNode } from 'react';
import { IconButton } from '@/components/icon-button';
import { Button } from '@/components/ui/button';

const tones = {
  info: { box: 'border-border bg-muted', icon: <InfoIcon aria-hidden className="text-info" /> },
  warning: { box: 'border-warning bg-warning-subtle', icon: <TriangleAlertIcon aria-hidden className="text-warning" /> },
  error: {
    box: 'border-destructive bg-destructive-subtle',
    icon: <AlertCircleIcon aria-hidden className="text-destructive" />,
  },
};

/**
 * A line across the window that says what it is waiting for or what went wrong, with what
 * can be done about it at its end: the same banner in every window. The icon, as well as
 * the colour, says which kind it is.
 */
export function Notice({
  tone = 'info',
  children,
  actions,
  className,
  ...props
}: {
  tone?: keyof typeof tones;
  children: ReactNode;
  actions?: ReactNode;
} & ComponentProps<'div'>) {
  return (
    <div
      data-tone={tone}
      className={cn(
        'flex min-h-9 items-center gap-2 rounded-lg border px-3 py-1 text-sm [&>svg]:size-4 [&>svg]:shrink-0',
        tones[tone].box,
        className
      )}
      {...props}
    >
      {tones[tone].icon}
      <span className="min-w-0 flex-1 py-0.5 select-text">{children}</span>
      {actions ? <span className="chrome flex shrink-0 items-center gap-1">{actions}</span> : null}
    </div>
  );
}

/**
 * An action did not reach the app, or the window could not read its state. The app's
 * refusal has no detail, and none is invented. Retry reads the window's state again.
 */
export function FailureNotice({
  onRetry,
  onDismiss,
  ...props
}: { onRetry?: () => void; onDismiss: () => void } & Omit<ComponentProps<typeof Notice>, 'children' | 'tone'>) {
  return (
    <Notice
      tone="error"
      role="status"
      actions={
        <>
          {onRetry ? (
            <Button variant="outline" size="sm" data-testid="failure-retry" onClick={onRetry}>
              Retry loading
            </Button>
          ) : null}
          <IconButton label="Dismiss" size="icon-sm" onClick={onDismiss}>
            <XIcon />
          </IconButton>
        </>
      }
      {...props}
    >
      LocalAgent could not complete this action.
    </Notice>
  );
}
