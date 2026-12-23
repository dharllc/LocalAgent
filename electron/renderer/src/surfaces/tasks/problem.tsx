import { XIcon } from 'lucide-react';
import { IconButton } from '@/components/icon-button';
import { Notice } from '@/components/notice';
import { useTasks, useTasksStore } from './store';

/**
 * Why the last change or run could not be made, until it is dismissed. A dialog covers
 * the page, so while one is open the problem is said in it (`inDialog`) and not behind it.
 */
export function Problem({ inDialog = false }: { inDialog?: boolean }) {
  const store = useTasksStore();
  const problem = useTasks((s) => s.problem);
  const dialogOpen = useTasks((s) => Boolean(s.form || s.organizer));
  if (!problem || dialogOpen !== inDialog) return null;
  return (
    <Notice
      tone="warning"
      role="status"
      data-testid="tasks-problem"
      actions={
        <IconButton
          label="Dismiss"
          size="icon-sm"
          data-testid="tasks-problem-dismiss"
          onClick={() => void store.act('tasks.dismissProblem')}
        >
          <XIcon />
        </IconButton>
      }
    >
      {problem}
    </Notice>
  );
}
