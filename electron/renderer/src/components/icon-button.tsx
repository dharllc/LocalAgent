import type { ComponentProps, ReactNode } from 'react';
import { Button } from '@/components/ui/button';
import { Tooltip, TooltipContent, TooltipTrigger } from '@/components/ui/tooltip';

/**
 * A button that is only an icon: named for assistive technology, with the name as its
 * tooltip. `tip` says more than the name when the name alone would not ("Remove" names
 * the button; "Stop looking in this folder" is what it does).
 */
export function IconButton({
  label,
  tip,
  hint,
  side,
  children,
  ...props
}: Omit<ComponentProps<typeof Button>, 'aria-label'> & {
  label: string;
  /** What the tooltip says, when it is not the name. */
  tip?: string;
  /** The keyboard shortcut, shown after the tooltip. */
  hint?: string;
  side?: ComponentProps<typeof TooltipContent>['side'];
  children: ReactNode;
}) {
  return (
    <Tooltip>
      <TooltipTrigger asChild>
        <Button variant="ghost" size="icon" aria-label={label} {...props}>
          {children}
        </Button>
      </TooltipTrigger>
      <TooltipContent side={side}>
        {tip ?? label}
        {hint ? <span className="ml-2 opacity-70">{hint}</span> : null}
      </TooltipContent>
    </Tooltip>
  );
}
