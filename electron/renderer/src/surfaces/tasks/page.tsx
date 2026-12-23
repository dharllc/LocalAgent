import { cn } from 'cn';
import { PencilIcon, PlayIcon, Trash2Icon } from 'lucide-react';
import { useState } from 'react';
import { ConfirmDialog } from '@/components/confirm-dialog';
import { Hint } from '@/components/hint';
import { IconButton } from '@/components/icon-button';
import { LabelledRows } from '@/components/labelled-rows';
import { Spinner } from '@/components/spinner';
import { Button } from '@/components/ui/button';
import { Switch } from '@/components/ui/switch';
import { useMoved } from './fields';
import { History } from './runs';
import { useTasksStore } from './store';
import { ToneMark } from './tone';
import type { TaskDetail } from './types';

/**
 * What the task is, in one card: what the model is told, as written (plain text, however
 * long, which scrolls), and under it how the task is set up, in two columns of small rows.
 */
function Setup({ instructions, facts }: { instructions: string | undefined; facts: TaskDetail['facts'] }) {
  if (!instructions && !facts.length) return null;
  return (
    <div className="overflow-hidden rounded-lg border bg-card">
      {instructions ? (
        <div
          role="region"
          aria-label="Instructions"
          tabIndex={0}
          data-testid="tasks-detail-instructions"
          className="max-h-44 overflow-y-auto px-3 py-2.5 text-sm whitespace-pre-wrap wrap-anywhere -outline-offset-2 select-text"
        >
          {instructions}
        </div>
      ) : null}
      {facts.length ? (
        <div data-testid="tasks-facts" className={cn('px-3 py-2.5', instructions && 'border-t bg-muted/40')}>
          <LabelledRows
            rows={facts}
            align="start"
            className="gap-x-4 text-xs min-[900px]:grid-cols-[auto_minmax(0,1fr)_auto_minmax(0,1fr)]"
          />
        </div>
      ) : null}
    </div>
  );
}

/** The task's name, its state, and what can be done with it. */
function Header({ detail }: { detail: TaskDetail }) {
  const store = useTasksStore();
  const [active, moveActive] = useMoved(detail.active);
  const [asking, setAsking] = useState(false);
  const screenshots = detail.kind === 'screenshots';
  return (
    <header className="flex flex-wrap items-start justify-between gap-x-4 gap-y-1.5">
      <h1 data-testid="tasks-title" className="chrome min-w-72 flex-1 text-xl font-semibold tracking-tight wrap-anywhere">
        {detail.name}
      </h1>
      <div className="chrome flex flex-wrap items-center justify-end gap-2">
        <Hint text="Run this task by itself. Turn it off to pause it." around>
          <Switch
            aria-label="Active"
            data-testid="tasks-active"
            checked={active}
            disabled={!detail.canToggle}
            onCheckedChange={(on) => {
              moveActive(on);
              void store.act('tasks.setActive', { on });
            }}
          />
        </Hint>
        {screenshots ? (
          <Hint text="Organize every screenshot already in the watched folder" around>
            <Button
              variant="outline"
              data-testid="tasks-organize-existing"
              disabled={!detail.canRun}
              onClick={() => void store.act('tasks.organizeExisting')}
            >
              Organize Existing
            </Button>
          </Hint>
        ) : null}
        <Button data-testid="tasks-run-now" disabled={!detail.canRun} onClick={() => void store.act('tasks.runNow')}>
          {detail.running ? <Spinner className="text-current" /> : <PlayIcon />}
          Run now
        </Button>
        <span className="flex">
          <IconButton
            label="Edit"
            data-testid="tasks-edit"
            disabled={!detail.canEdit}
            onClick={() => void store.act('tasks.edit')}
          >
            <PencilIcon />
          </IconButton>
          <IconButton label="Delete" data-testid="tasks-delete" onClick={() => setAsking(true)}>
            <Trash2Icon />
          </IconButton>
        </span>
      </div>
      <p
        data-testid="tasks-status"
        data-tone={detail.status.tone}
        role="status"
        className="flex w-full items-start gap-2 text-sm"
      >
        <ToneMark tone={detail.status.tone} className="mt-0.5" />
        <span className="min-w-0 wrap-anywhere select-text">{detail.status.text}</span>
      </p>
      <ConfirmDialog
        name="tasks-delete-dialog"
        confirmTestId="tasks-delete-confirm"
        cancelTestId="tasks-delete-cancel"
        destructive
        question={
          asking ? { title: 'Delete this task?', message: detail.deleteMessage, confirm: 'Delete' } : null
        }
        onCancel={() => setAsking(false)}
        onConfirm={() => {
          setAsking(false);
          void store.act('tasks.delete');
        }}
      />
    </header>
  );
}

/** The selected task: what it is and how it is set up, then what it did. */
export function TaskPage({ detail }: { detail: TaskDetail }) {
  return (
    <div data-testid="tasks-page" data-id={detail.id} data-kind={detail.kind} className="flex flex-col gap-5">
      <Header detail={detail} />
      {detail.summary ? (
        <p data-testid="tasks-summary" className="text-sm text-muted-foreground select-text">
          {detail.summary}
        </p>
      ) : null}
      <Setup
        instructions={detail.kind === 'instructions' ? detail.instructions : undefined}
        facts={detail.facts}
      />
      <History detail={detail} />
    </div>
  );
}
