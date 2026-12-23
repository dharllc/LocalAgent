import { cn } from 'cn';

/**
 * Names and their values, as in a response's measurements or the context breakdown.
 * `align="start"` is for values that are words and may run to several lines (a reason, a
 * path): they begin beside their names and wrap, where numbers line up at the right.
 */
export function LabelledRows({
  rows,
  align = 'end',
  className,
}: {
  rows: { label: string; value: string }[] | undefined;
  align?: 'start' | 'end';
  className?: string;
}) {
  return (
    <dl className={cn('grid grid-cols-[auto_1fr] gap-x-6 gap-y-1 text-sm', className)}>
      {(rows ?? []).map((row, index) => (
        <div key={index} className="contents">
          <dt className="text-muted-foreground">{row.label}</dt>
          <dd className={align === 'end' ? 'text-right tabular-nums' : 'min-w-0 wrap-anywhere select-text'}>
            {row.value}
          </dd>
        </div>
      ))}
    </dl>
  );
}
