import { CalendarClockIcon, PlusIcon } from 'lucide-react';
import { useEffect, useLayoutEffect, useSyncExternalStore } from 'react';
import { EmptyState } from '@/components/empty-state';
import { FailureNotice } from '@/components/notice';
import { Button } from '@/components/ui/button';
import { TooltipProvider } from '@/components/ui/tooltip';
import { setAppearance } from '@/lib/theme';
import { FormDialog, OrganizerDialog } from './form';
import { TaskPage } from './page';
import { Problem } from './problem';
import { Sidebar } from './sidebar';
import { TasksContext, useTasks, useTasksStore, useTasksView, type TasksStore } from './store';

function Failure() {
  const store = useTasksStore();
  return (
    <div className="border-b px-5 py-3">
      <FailureNotice
        data-testid="banner-failure"
        onDismiss={store.dismissFailure}
        onRetry={() => {
          store.dismissFailure();
          store.refresh();
        }}
      />
    </div>
  );
}

// While there is no task, the whole window says what tasks are and offers somewhere to start.
function Empty() {
  const store = useTasksStore();
  const empty = useTasks((s) => s.empty);
  const whileOpen = useTasks((s) => s.whileOpen);
  const offer = useTasks((s) => s.organizerOffer);
  return (
    <div className="min-h-0 flex-1 overflow-y-auto">
      <EmptyState
        data-testid="tasks-empty"
        icon={CalendarClockIcon}
        title={empty.title}
        description={empty.detail}
        className="max-w-[640px] py-8"
        actions={
          <Button data-testid="tasks-empty-new" onClick={() => void store.act('tasks.new')}>
            <PlusIcon />
            New task
          </Button>
        }
      >
        {offer ? (
          <Button
            variant="ghost"
            size="sm"
            data-testid="tasks-empty-organizer"
            className="mt-3 text-muted-foreground"
            onClick={() => void store.act('tasks.addOrganizer')}
          >
            {offer}
          </Button>
        ) : null}
        <p data-testid="tasks-while-open" className="max-w-md pt-4 text-xs text-muted-foreground select-text">
          {whileOpen}
        </p>
      </EmptyState>
    </div>
  );
}

// A list of the tasks, and the selected one's page beside it, scrolling by itself.
function Tasks() {
  const detail = useTasks((s) => s.detail);
  return (
    <div className="flex min-h-0 flex-1">
      <Sidebar />
      <main className="flex min-w-0 flex-1 flex-col">
        <div className="px-6 pt-4 empty:hidden">
          <Problem />
        </div>
        <div className="min-h-0 flex-1 overflow-y-auto px-6 py-5 [scrollbar-gutter:stable]">
          {detail ? <TaskPage key={detail.id} detail={detail} /> : null}
        </div>
      </main>
    </div>
  );
}

function Window() {
  const appearance = useTasks((s) => s.appearance);
  const running = useTasks((s) => Boolean(s.detail?.running));
  const any = useTasks((s) => s.tasks.length > 0);
  const failed = useTasksView((view) => view.failed);
  useLayoutEffect(() => setAppearance(appearance), [appearance]);
  return (
    <div data-testid="tasks" data-running={running || undefined} className="flex h-full flex-col">
      {failed ? <Failure /> : null}
      {any ? (
        <Tasks />
      ) : (
        <>
          <div className="px-6 pt-4 empty:hidden">
            <Problem />
          </div>
          <Empty />
        </>
      )}
      <FormDialog />
      <OrganizerDialog />
    </div>
  );
}

// Before the first snapshot there is nothing to draw, unless it could not be read.
function Startup() {
  const failed = useTasksView((view) => view.failed);
  return <div className="h-full">{failed ? <Failure /> : null}</div>;
}

export function App({ store }: { store: TasksStore }) {
  const ready = useSyncExternalStore(store.subscribe, () => Boolean(store.getView().snapshot));
  useEffect(() => store.start(), [store]);
  return (
    <TasksContext value={store}>
      <TooltipProvider delayDuration={500} skipDelayDuration={300}>
        {ready ? <Window /> : <Startup />}
      </TooltipProvider>
    </TasksContext>
  );
}
