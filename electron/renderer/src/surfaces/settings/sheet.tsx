import { cn } from 'cn';
import type { ComponentProps, ReactNode } from 'react';
import { Dialog, DialogContent, DialogDescription, DialogTitle } from '@/components/ui/dialog';

// An editor over the window: a title, a body that scrolls when the window is short, and
// its buttons along the bottom. It holds something half-written, so a click outside it
// does nothing; Escape and Cancel are the ways out, and both tell the app.
export function Sheet({
  open,
  onClose,
  title,
  description,
  footer,
  children,
  className,
  ...props
}: {
  open: boolean;
  /** Escape was pressed. */
  onClose: () => void;
  title: ReactNode;
  description?: ReactNode;
  footer: ReactNode;
  children: ReactNode;
} & Omit<ComponentProps<typeof DialogContent>, 'title'>) {
  return (
    <Dialog open={open} onOpenChange={(next) => !next && onClose()}>
      <DialogContent
        showCloseButton={false}
        // With no description, say so: the dialog is not described by an element that is not there.
        {...(description ? {} : { 'aria-describedby': undefined })}
        onInteractOutside={(event) => event.preventDefault()}
        className={cn(
          'flex max-h-[calc(100%-2rem)] w-[560px] flex-col gap-0 overflow-hidden p-0',
          className
        )}
        {...props}
      >
        <header className="chrome flex flex-col gap-1.5 px-5 pt-5 pb-3">
          <DialogTitle className="leading-snug">{title}</DialogTitle>
          {description ? <DialogDescription className="text-xs">{description}</DialogDescription> : null}
        </header>
        <div className="flex min-h-0 flex-1 flex-col gap-4 overflow-y-auto px-5 pt-1 pb-4">{children}</div>
        <footer className="chrome flex items-center justify-end gap-2 border-t px-5 py-3">{footer}</footer>
      </DialogContent>
    </Dialog>
  );
}

/** A titled group of fields inside a sheet, with a note under it. */
export function Fieldset({
  title,
  note,
  children,
  className,
}: {
  title?: ReactNode;
  note?: ReactNode;
  children: ReactNode;
  className?: string;
}) {
  return (
    <fieldset className={cn('flex min-w-0 flex-col gap-2', className)}>
      {title ? <legend className="chrome mb-2 text-sm font-semibold">{title}</legend> : null}
      {children}
      {note ? <p className="text-xs text-muted-foreground select-text">{note}</p> : null}
    </fieldset>
  );
}
