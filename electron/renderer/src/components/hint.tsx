import { Slot } from 'radix-ui';
import type { ComponentProps, ReactNode } from 'react';
import { Tooltip, TooltipContent, TooltipTrigger } from '@/components/ui/tooltip';

/**
 * A tooltip on any one control or line: what it is for, and its keyboard shortcut. The
 * child must be a single element. With nothing to say, the child is drawn as it is.
 *
 * Anything a hint is given that is not its own goes on to the child, so a hint can sit
 * inside a menu's or a popover's trigger (`<PopoverTrigger asChild><Hint>…`): the trigger's
 * state then wins over the tooltip's, and a button whose menu is open looks pressed.
 */
export function Hint({
  text,
  keys,
  side,
  align,
  around = false,
  suppressed = false,
  children,
  ...props
}: {
  text: ReactNode;
  /** The keyboard shortcut, shown after the text. */
  keys?: string;
  side?: ComponentProps<typeof TooltipContent>['side'];
  align?: ComponentProps<typeof TooltipContent>['align'];
  /**
   * The tooltip marks what it is attached to with its own `data-state`. A control drawn
   * from a mark of the same name (a switch, a checkbox) is wrapped instead.
   */
  around?: boolean;
  /** Says nothing for now, as while the menu the control opens is showing. */
  suppressed?: boolean;
  children: ReactNode;
} & Omit<ComponentProps<'button'>, 'children'>) {
  if (!text) return <Slot.Root {...props}>{children}</Slot.Root>;
  return (
    <Tooltip>
      <TooltipTrigger asChild {...props}>
        {around ? <span className="inline-flex">{children}</span> : children}
      </TooltipTrigger>
      {suppressed ? null : (
        <TooltipContent side={side} align={align}>
          {text}
          {keys ? <span className="ml-2 opacity-70">{keys}</span> : null}
        </TooltipContent>
      )}
    </Tooltip>
  );
}
