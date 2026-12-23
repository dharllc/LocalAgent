import { ConfirmDialog, type Question } from '@/components/confirm-dialog';
import { useSettingsStore } from './store';

export type { Question };

// What the app asks before it removes something. The app holds the question; this
// shows it for as long as it is held. Escape, and any other way out, answers Cancel.
export function Confirmation({
  name,
  question,
  confirm,
  cancel,
  busy,
}: {
  /** The dialog's test id; its buttons are `<name>-confirm` and `<name>-cancel`. */
  name: string;
  question: Question | undefined;
  /** The command that goes ahead, and the one that does not. */
  confirm: string;
  cancel: string;
  busy?: boolean;
}) {
  const store = useSettingsStore();
  return (
    <ConfirmDialog
      name={name}
      question={question}
      destructive
      busy={busy}
      onConfirm={() => void store.act(confirm)}
      onCancel={() => void store.act(cancel)}
    />
  );
}
