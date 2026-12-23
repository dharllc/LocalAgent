import { cn } from 'cn';
import type { ComponentProps } from 'react';

/**
 * One line of text that loses its middle, not its end, when there is no room: a path
 * keeps its file name, a prompt keeps how it finishes, and names that differ only at the
 * end (a quantization, a revision) stay apart. The whole text is in the page, in order,
 * selectable, and is what assistive technology reads: only what is painted is shortened.
 * It is one text to Copy as well: a selection in it copies all of it, as one line.
 */
export function MiddleTruncate({
  text,
  tail = 14,
  className,
  ...props
}: Omit<ComponentProps<'span'>, 'children'> & {
  text: string;
  /** How many characters of the end are always kept. */
  tail?: number;
}) {
  const line = text.replace(/\s*\n\s*/g, ' ');
  // A short text needs no second half; splitting it would only make it harder to select.
  const split = line.length > tail * 2 ? line.length - tail : line.length;
  return (
    // `pre` keeps a space that falls where the two halves meet. With no room even for
    // the end, the end is cut off and never drawn over what follows.
    <span
      {...props}
      // Its own name, also when a tooltip's trigger names what it wraps.
      data-slot="middle-truncate"
      className={cn('flex min-w-0 overflow-hidden whitespace-pre', className)}
      // The halves are two boxes, which a copy would join with a line break; and what
      // the selection covered may be the part that is not drawn. A selection that goes
      // on past this text is left to copy as it is.
      onCopy={(event) => {
        const selection = document.getSelection();
        const range = selection?.rangeCount ? selection.getRangeAt(0) : null;
        if (!range || !event.currentTarget.contains(range.commonAncestorContainer)) return;
        event.clipboardData.setData('text/plain', line);
        event.preventDefault();
      }}
    >
      <span className="min-w-0 overflow-hidden text-ellipsis">{line.slice(0, split)}</span>
      {split < line.length ? <span className="shrink-0">{line.slice(split)}</span> : null}
    </span>
  );
}
