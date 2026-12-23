import { cn } from 'cn';
import { PlusIcon } from 'lucide-react';
import { Hint } from '@/components/hint';
import { Button } from '@/components/ui/button';
import { useTasks, useTasksStore } from './store';
import { ToneMark } from './tone';
import type { TaskRow } from './types';

function Row({ row, selected }: { row: TaskRow; selected: boolean }) {
  const store = useTasksStore();
  return (
    <button
      type="button"
      data-testid="tasks-row"
      data-id={row.id}
      data-tone={row.tone}
      aria-current={selected ? 'true' : undefined}
      onClick={() => void store.act('tasks.select', { id: row.id })}
      className={cn(
        'flex w-full items-start gap-2 rounded-md px-2 py-1.5 text-left hover:bg-sidebar-accent/60',
        selected && 'bg-sidebar-accent text-sidebar-accent-foreground'
      )}
    >
      <Hint text={row.status} side="right">
        <span role="img" aria-label={row.status} className="mt-0.5 flex">
          <ToneMark tone={row.tone} />
        </span>
      </Hint>
      <span className="flex min-w-0 flex-1 flex-col">
        <span title={row.name} className={cn('truncate text-sm', selected && 'font-medium')}>
          {row.name}
        </span>
        <span className="truncate text-xs text-muted-foreground">{row.schedule}</span>
      </span>
    </button>
  );
}

/** Every task, and how to make another. */
export function Sidebar() {
  const heading = useTasks((s) => s.heading);
  const tasks = useTasks((s) => s.tasks);
  const selected = useTasks((s) => s.selected);
  const whileOpen = useTasks((s) => s.whileOpen);
  const offer = useTasks((s) => s.organizerOffer);
  const store = useTasksStore();
  return (
    <aside className="chrome flex w-60 shrink-0 flex-col border-r border-sidebar-border bg-sidebar text-sidebar-foreground">
      <div className="flex items-center justify-between gap-2 px-4 pt-3 pb-2">
        <h2 className="min-w-0 truncate text-sm font-semibold">{heading}</h2>
        <Button variant="outline" size="sm" data-testid="tasks-new" onClick={() => void store.act('tasks.new')}>
          <PlusIcon />
          New
        </Button>
      </div>
      <nav aria-label={heading} data-testid="tasks-list" className="flex min-h-0 flex-1 flex-col gap-px overflow-y-auto px-2 pb-2">
        {tasks.map((row) => (
          <Row key={row.id} row={row} selected={row.id === selected} />
        ))}
      </nav>
      {offer ? (
        <div className="px-2 pb-2">
          <Button
            variant="ghost"
            size="sm"
            data-testid="tasks-add-organizer"
            className="w-full justify-start text-xs text-muted-foreground"
            onClick={() => void store.act('tasks.addOrganizer')}
          >
            {offer}
          </Button>
        </div>
      ) : null}
      <p data-testid="tasks-while-open" className="border-t border-sidebar-border px-4 py-3 text-xs text-muted-foreground select-text">
        {whileOpen}
      </p>
    </aside>
  );
}
