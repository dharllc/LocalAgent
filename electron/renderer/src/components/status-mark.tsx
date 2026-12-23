import { cn } from 'cn';
import {
  CircleCheckIcon,
  CircleDashedIcon,
  CirclePauseIcon,
  ClockIcon,
  OctagonXIcon,
  TriangleAlertIcon,
  type LucideIcon,
} from 'lucide-react';
import type { ComponentProps } from 'react';

/**
 * The states a server or a skill can be in, as the app names them, and `warning` for
 * something that worked but wants a look: a task that is on and not running, a run with
 * a screenshot left for review.
 */
export type StatusKind = 'running' | 'failed' | 'starting' | 'off' | 'unchecked' | 'warning';

// Colour is never the only sign: each state has its own shape, and words beside it say it.
const marks: Record<StatusKind, { icon: LucideIcon; colour: string }> = {
  running: { icon: CircleCheckIcon, colour: 'text-success' },
  failed: { icon: OctagonXIcon, colour: 'text-destructive' },
  starting: { icon: ClockIcon, colour: 'text-warning' },
  off: { icon: CirclePauseIcon, colour: 'text-muted-foreground' },
  unchecked: { icon: CircleDashedIcon, colour: 'text-muted-foreground' },
  warning: { icon: TriangleAlertIcon, colour: 'text-warning' },
};

/**
 * The mark beside an MCP server's or a skill's name, the same in the chat window and in
 * Settings, and beside a task's state and each of its runs in the Tasks window. The line
 * beside it says the state in words, so the mark is not read out.
 * Nothing is drawn for a state the app does not give (a server that is no longer set up).
 */
export function StatusMark({
  kind,
  className,
  ...props
}: { kind: StatusKind | undefined } & Omit<ComponentProps<'svg'>, 'children'>) {
  const mark = kind ? marks[kind] : undefined;
  if (!mark) return null;
  return (
    <mark.icon
      aria-hidden
      data-mark={kind}
      className={cn('size-4 shrink-0', mark.colour, className)}
      {...props}
    />
  );
}
