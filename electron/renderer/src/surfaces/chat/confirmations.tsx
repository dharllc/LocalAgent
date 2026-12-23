import { ConfirmDialog, type Question } from '@/components/confirm-dialog';
import { useChat, useChatStore } from './store';

// The two questions the app asks in a dialog before going on: always allow in this
// folder, and run a turn that used tools again. The app holds the question and words it;
// this shows it while it is held, and Escape answers Cancel. Neither removes anything, so
// each goes ahead with the accent, not the destructive colour. The third, loading a model
// that strains memory, is a panel above the composer (`MemoryPrompt`).
export function Confirmations() {
  const store = useChatStore();
  const always = useChat((s) => s.alwaysConfirm);
  const alwaysTitle = useChat((s) => s.alwaysTitle);
  const rerun = useChat((s) => s.rerunConfirm);
  const rerunTitle = useChat((s) => s.rerunTitle);
  const asked: (Question & { kind: string; yes: string; no: string }) | null = always
    ? {
        kind: 'always',
        title: alwaysTitle ?? '',
        message: always,
        confirm: 'Always Allow',
        yes: 'confirmAlways',
        no: 'cancelAlways',
      }
    : rerun
      ? {
          kind: 'rerun',
          title: rerunTitle ?? '',
          message: rerun,
          confirm: 'Run Again',
          yes: 'confirmRerun',
          no: 'cancelRerun',
        }
      : null;
  return (
    <ConfirmDialog
      name="confirm-dialog"
      confirmTestId="confirm-accept"
      cancelTestId="confirm-cancel"
      titleTestId="confirm-title"
      data-kind={asked?.kind}
      question={asked}
      onConfirm={() => asked && void store.act(asked.yes)}
      onCancel={() => asked && void store.act(asked.no)}
    />
  );
}
