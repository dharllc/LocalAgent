import { useRef, type ComponentProps, type ReactNode } from 'react';
import {
  AlertDialog,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
} from '@/components/ui/alert-dialog';
import { Button } from '@/components/ui/button';

export interface Question {
  title: string;
  message: string;
  /** The button that goes ahead. */
  confirm: string;
  /** The button that does not, when the app names it. */
  cancel?: string;
  /** Beside the title, when the question has a severity of its own. */
  icon?: ReactNode;
}

/**
 * What a window asks before it goes on: the same alert in every window. It shows the
 * question while there is one; Escape, Cancel and any other way out answer Cancel. A
 * question about removing something has a destructive button; any other, the accent.
 *
 * Test ids: the dialog is `name`, its buttons `name-confirm` and `name-cancel`, its title
 * `name-title`, unless they are named otherwise.
 */
export function ConfirmDialog({
  name,
  question,
  destructive = false,
  busy = false,
  onConfirm,
  onCancel,
  confirmTestId,
  cancelTestId,
  titleTestId,
  ...props
}: {
  name: string;
  question: Question | null | undefined;
  destructive?: boolean;
  /** The answer is being carried out: the button that goes ahead waits. */
  busy?: boolean;
  onConfirm: () => void;
  onCancel: () => void;
  confirmTestId?: string;
  cancelTestId?: string;
  titleTestId?: string;
} & Omit<ComponentProps<typeof AlertDialogContent>, 'children'>) {
  // What was asked stays readable while the dialog closes.
  const shown = useRef<Question | null>(null);
  if (question) shown.current = question;
  const last = shown.current;
  return (
    <AlertDialog
      open={Boolean(question)}
      onOpenChange={(open) => {
        if (!open && question) onCancel();
      }}
    >
      <AlertDialogContent data-testid={name} {...props}>
        <AlertDialogHeader>
          <AlertDialogTitle className="flex items-start gap-2">
            {last?.icon}
            <span data-testid={titleTestId ?? name + '-title'}>{last?.title}</span>
          </AlertDialogTitle>
          <AlertDialogDescription className="whitespace-pre-wrap select-text">{last?.message}</AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogCancel data-testid={cancelTestId ?? name + '-cancel'}>{last?.cancel ?? 'Cancel'}</AlertDialogCancel>
          <Button
            variant={destructive ? 'destructive' : 'default'}
            data-testid={confirmTestId ?? name + '-confirm'}
            disabled={busy}
            onClick={() => question && onConfirm()}
          >
            {last?.confirm}
          </Button>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
  );
}
