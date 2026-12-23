import { cn } from 'cn';
import { ChevronRightIcon, FolderSearchIcon, HistoryIcon, MessageSquareIcon } from 'lucide-react';
import { memo, useId } from 'react';
import { Hint } from '@/components/hint';
import { IconButton } from '@/components/icon-button';
import { MiddleTruncate } from '@/components/middle-truncate';
import { SectionHeading } from '@/components/section-heading';
import { Button } from '@/components/ui/button';
import { useTasksStore } from './store';
import { ToneMark } from './tone';
import type { Run, RunItem, TaskDetail } from './types';

// What happened each time the task ran, newest first. A run is the app's record of it:
// its title, its line of detail and what became of each screenshot are drawn as the app
// wrote them, as text. Which runs are open is the app's to say too (`expanded`), so the
// list is as it was left however often it is read again.

/** One screenshot of a run: what became of it, what it was called, and the rest on a line. */
function Item({ run, item, index }: { run: string; item: RunItem; index: number }) {
  const store = useTasksStore();
  return (
    <li data-testid="tasks-run-item" data-tone={item.tone} className="flex flex-col gap-1 py-2.5 pr-3 pl-9.5">
      <div className="flex items-start gap-2">
        <div className="flex min-w-0 flex-1 flex-col gap-0.5">
          <p data-testid="tasks-item-result" className="flex items-start gap-1.5 text-sm">
            <ToneMark tone={item.tone} className="mt-0.5 size-3.5" />
            <span className="min-w-0 wrap-anywhere select-text">{item.result}</span>
          </p>
          <MiddleTruncate
            data-testid="tasks-item-source"
            text={item.source}
            title={item.source}
            className="pl-5 text-xs text-muted-foreground select-text"
          />
        </div>
        {item.canReveal ? (
          <IconButton
            label="Show in Finder"
            size="icon-sm"
            data-testid="tasks-item-reveal"
            onClick={() => void store.act('tasks.revealItem', { run, index })}
          >
            <FolderSearchIcon />
          </IconButton>
        ) : null}
      </div>
      {item.details.length ? (
        <dl className="flex flex-wrap gap-x-4 gap-y-0.5 pl-5 text-xs">
          {item.details.map((detail) => (
            <div key={detail.label} className="flex gap-1.5">
              <dt className="text-muted-foreground">{detail.label}</dt>
              <dd className="min-w-0 wrap-anywhere select-text">{detail.value}</dd>
            </div>
          ))}
        </dl>
      ) : null}
    </li>
  );
}

// A row is drawn again only when its own run changed: a snapshot that brings a new run
// leaves the others as they are (lib/share.ts).
const RunRow = memo(function RunRow({ run }: { run: Run }) {
  const store = useTasksStore();
  const summary = (
    <>
      <ToneMark tone={run.tone} className="mt-0.5" />
      <span
        data-testid="tasks-run-title"
        // Two lines of it while the run is shut; the whole of it once open.
        className={cn('min-w-0 flex-1 text-sm wrap-anywhere', run.items.length && !run.expanded && 'line-clamp-2')}
      >
        {run.title}
      </span>
      <span
        data-testid="tasks-run-detail"
        title={run.detail}
        className="mt-0.5 max-w-1/2 shrink-0 truncate text-xs text-muted-foreground tabular-nums"
      >
        {run.detail}
      </span>
    </>
  );
  // A run that is a saved chat opens in a window of its own.
  if (run.canOpen) {
    return (
      <li>
        <button
          type="button"
          data-testid="tasks-run"
          data-id={run.id}
          data-tone={run.tone}
          onClick={() => void store.act('tasks.openRun', { id: run.id })}
          className="chrome group flex w-full items-start gap-2.5 px-3 py-2 text-left -outline-offset-2 hover:bg-accent/50"
        >
          {summary}
          <Hint text="Open its chat" side="top">
            <MessageSquareIcon
              role="img"
              aria-label="Open its chat"
              className="mt-0.5 size-3.5 shrink-0 text-muted-foreground group-hover:text-foreground"
            />
          </Hint>
        </button>
      </li>
    );
  }
  // A run with no screenshot in it (one that found nothing, or could not start) has
  // nothing to open: its title says all of it, whole.
  if (!run.items.length) {
    return (
      <li data-testid="tasks-run" data-id={run.id} data-tone={run.tone} className="flex items-start gap-2.5 px-3 py-2">
        {summary}
        {/* The room the others' sign takes, so that every line of detail ends where they do. */}
        <span className="w-3.5 shrink-0" aria-hidden />
      </li>
    );
  }
  return (
    <li>
      <button
        type="button"
        data-testid="tasks-run"
        data-id={run.id}
        data-tone={run.tone}
        aria-expanded={run.expanded}
        onClick={() => void store.act('tasks.toggleRun', { id: run.id })}
        className="chrome flex w-full items-start gap-2.5 px-3 py-2 text-left -outline-offset-2 hover:bg-accent/50"
      >
        {summary}
        <ChevronRightIcon
          className={cn(
            'mt-0.5 size-3.5 shrink-0 text-muted-foreground transition-transform',
            run.expanded && 'rotate-90'
          )}
          aria-hidden
        />
      </button>
      {run.expanded ? (
        <ul data-testid="tasks-run-items" className="divide-y border-t bg-muted/40">
          {run.items.map((item, index) => (
            <Item key={index} run={run.id} item={item} index={index} />
          ))}
        </ul>
      ) : null}
    </li>
  );
});

/** The task's history: what it did each time it ran, newest first. */
export function History({ detail }: { detail: TaskDetail }) {
  const store = useTasksStore();
  const heading = useId();
  const { runs } = detail;
  return (
    <section aria-labelledby={heading} className="flex flex-col gap-2">
      <SectionHeading
        id={heading}
        title="History"
        className="items-center"
        aside={
          runs.length ? (
            <Hint text="Remove every run from this list. What the runs made stays where it is.">
              <Button
                variant="ghost"
                data-testid="tasks-clear-runs"
                onClick={() => void store.act('tasks.clearRuns')}
              >
                Clear
              </Button>
            </Hint>
          ) : null
        }
      />
      {runs.length ? (
        <ul
          data-testid="tasks-runs"
          aria-busy={detail.running || undefined}
          className="divide-y overflow-hidden rounded-lg border bg-card text-card-foreground"
        >
          {runs.map((run) => (
            <RunRow key={run.id} run={run} />
          ))}
        </ul>
      ) : (
        <p
          data-testid="tasks-no-runs"
          className="flex items-center gap-2 rounded-lg border border-dashed px-3 py-4 text-sm text-muted-foreground select-text"
        >
          <HistoryIcon className="size-4 shrink-0" aria-hidden />
          {detail.noRuns}
        </p>
      )}
    </section>
  );
}
