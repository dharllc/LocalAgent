import { cn } from 'cn';
import type { ComponentProps, ReactNode } from 'react';
import { ToggleGroup, ToggleGroupItem } from '@/components/ui/toggle-group';

/**
 * One of a few choices, side by side, the one in effect raised: the same control for the
 * appearance in Settings, a new chat's session type and an HTML block's view. Choosing
 * the choice in effect leaves it in effect. `sm` fits a 32px header.
 */
export function Segmented({
  value,
  options,
  onChange,
  label,
  size = 'default',
  disabled,
  className,
  ...props
}: {
  value: string;
  options: { id: string; label: ReactNode; testid?: string }[];
  onChange: (id: string) => void;
  /** What the choice is about, for assistive technology. */
  label: string;
  size?: 'default' | 'sm';
  disabled?: boolean;
  className?: string;
} & Omit<ComponentProps<'div'>, 'onChange' | 'defaultValue' | 'dir'>) {
  return (
    <ToggleGroup
      type="single"
      aria-label={label}
      value={value}
      disabled={disabled}
      // A hair between the choices, so each keeps its own corners.
      spacing={0.5}
      className={cn('rounded-md bg-accent p-0.5 dark:bg-muted', className)}
      onValueChange={(next) => next && onChange(next)}
      {...props}
    >
      {options.map((option) => (
        <ToggleGroupItem
          key={option.id}
          value={option.id}
          data-id={option.id}
          data-testid={option.testid}
          className={cn(
            'rounded-sm dark:data-[state=on]:bg-input/50',
            size === 'sm' ? 'h-5 px-2 text-xs' : 'h-6 px-3'
          )}
        >
          {option.label}
        </ToggleGroupItem>
      ))}
    </ToggleGroup>
  );
}
