import { ClockIcon, XIcon } from 'lucide-react';
import { useId, useRef } from 'react';
import { Hint } from '@/components/hint';
import { IconButton } from '@/components/icon-button';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Segmented } from '@/components/segmented';
import { Input } from '@/components/ui/input';
import { Textarea } from '@/components/ui/textarea';
import { Choice, Field, PathBox } from './controls';
import { useSyncedText } from './fields';
import { Problem } from './problem';
import { Settings } from './settings';
import { useLast, useTasks, useTasksStore } from './store';
import type { TaskForm } from './types';

// The two dialogs of the window. Each is open while the snapshot holds what it shows, and
// is closed by asking the app to cancel: Escape, the close button, Cancel and a click
// outside all do. Nothing is kept here: every field shows what the app holds for the
// draft and sends its whole text at every change.

/** A single-line or multi-line field that sends its text at every change. */
function TextField({
  multiline,
  value,
  command,
  argument = 'text',
  ...props
}: {
  multiline?: boolean;
  value: string;
  command: string;
  argument?: string;
  id: string;
  'data-testid': string;
  placeholder?: string;
  type?: string;
  className?: string;
  autoFocus?: boolean;
  'aria-label'?: string;
  'aria-invalid'?: boolean;
}) {
  const store = useTasksStore();
  const field = useRef<HTMLInputElement & HTMLTextAreaElement>(null);
  useSyncedText(field, value);
  const common = {
    ref: field,
    spellCheck: false,
    autoComplete: 'off',
    defaultValue: value,
    onInput: (event: { currentTarget: { value: string } }) => {
      const text = event.currentTarget.value;
      // A time that is half typed is empty: nothing to send yet.
      if (props.type === 'time' && !text) return;
      void store.act(command, { [argument]: text }, command);
    },
    onBlur: store.refresh,
    ...props,
  };
  return multiline ? (
    <Textarea {...common} className={'select-text [field-sizing:fixed] ' + (props.className ?? '')} />
  ) : (
    <Input {...common} className={'select-text ' + (props.className ?? '')} />
  );
}

/**
 * A whole number in a range, which sends itself at every change that is one. What is
 * typed that is not one is left alone and sends nothing; leaving the field shows what the
 * app holds again.
 */
function NumberField({
  value,
  min,
  max,
  command,
  argument,
  ...props
}: {
  value: number;
  min: number;
  max: number;
  command: string;
  argument: string;
  id: string;
  'data-testid': string;
  'aria-label': string;
  className?: string;
}) {
  const store = useTasksStore();
  const field = useRef<HTMLInputElement>(null);
  useSyncedText(field, String(value));
  return (
    <Input
      ref={field}
      type="text"
      inputMode="numeric"
      autoComplete="off"
      spellCheck={false}
      defaultValue={String(value)}
      onInput={(event) => {
        const text = event.currentTarget.value.trim();
        if (!/^\d{1,6}$/.test(text)) return;
        const number = Number(text);
        if (number < min || number > max) return;
        void store.act(command, { [argument]: number }, command);
      }}
      onBlur={store.refresh}
      {...props}
      className={'select-text text-center tabular-nums ' + (props.className ?? '')}
    />
  );
}

function FormBody({ form }: { form: TaskForm }) {
  const store = useTasksStore();
  const choosing = useTasks((s) => s.choosing === 'taskFolder');
  const ids = {
    name: useId(),
    instructions: useId(),
    model: useId(),
    cadence: useId(),
    interval: useId(),
    minute: useId(),
    cron: useId(),
    mode: useId(),
    time: useId(),
    day: useId(),
    folder: useId(),
  };
  return (
    <>
      <Field label="Name" htmlFor={ids.name}>
        <TextField
          id={ids.name}
          data-testid="tasks-form-name"
          placeholder={form.namePlaceholder}
          value={form.name}
          command="tasks.setDraftName"
          autoFocus
        />
      </Field>
      <div className="flex flex-col gap-1.5">
        <Field label="Instructions" htmlFor={ids.instructions}>
          <TextField
            multiline
            id={ids.instructions}
            data-testid="tasks-form-instructions"
            placeholder={form.instructionsPlaceholder}
            value={form.instructions}
            command="tasks.setDraftInstructions"
            className="h-36 min-h-36 overflow-y-auto"
          />
        </Field>
        <div className="flex flex-col items-end gap-1">
          <label htmlFor={ids.model} className="sr-only">
            Model
          </label>
          <Choice
            id={ids.model}
            testid="tasks-form-model"
            value={form.model}
            options={form.models}
            className="w-auto max-w-80"
            onChoose={(id) => void store.act('tasks.setDraftModel', { id })}
          />
          {form.modelNote ? (
            <p data-testid="tasks-form-model-note" className="text-right text-xs text-muted-foreground select-text">
              {form.modelNote}
            </p>
          ) : null}
        </div>
      </div>
      <div className="flex flex-col gap-1.5">
        <div role="group" aria-labelledby={ids.cadence + '-label'} className="flex flex-wrap items-center gap-2">
          <span id={ids.cadence + '-label'} className="chrome w-16 shrink-0 text-sm font-medium">
            Trigger
          </span>
          <span className="chrome inline-flex h-7 items-center gap-1.5 rounded-md bg-secondary px-2.5 text-sm font-medium text-secondary-foreground">
            <ClockIcon className="size-4 text-muted-foreground" aria-hidden />
            Schedule
          </span>
          <Choice
            id={ids.cadence}
            testid="tasks-form-cadence"
            value={form.cadence}
            options={form.cadences}
            className="w-auto"
            onChoose={(id) => void store.act('tasks.setDraftCadence', { id })}
          />
          {form.interval !== undefined ? (
            <span className="inline-flex items-center gap-2 text-sm">
              <label htmlFor={ids.interval}>every</label>
              <NumberField
                id={ids.interval}
                data-testid="tasks-form-interval"
                aria-label="Minutes between runs"
                value={form.interval}
                min={1}
                max={1440}
                command="tasks.setDraftInterval"
                argument="minutes"
                className="w-16"
              />
              <span aria-hidden>minutes</span>
            </span>
          ) : null}
          {form.minute !== undefined ? (
            <span className="inline-flex items-center gap-2 text-sm">
              <label htmlFor={ids.minute}>at minute</label>
              <NumberField
                id={ids.minute}
                data-testid="tasks-form-minute"
                aria-label="Minute of the hour"
                value={form.minute}
                min={0}
                max={59}
                command="tasks.setDraftMinute"
                argument="minute"
                className="w-16"
              />
            </span>
          ) : null}
          {form.day !== undefined ? (
            <Choice
              id={ids.day}
              testid="tasks-form-day"
              value={form.day}
              options={form.days}
              className="w-auto"
              onChoose={(id) => void store.act('tasks.setDraftDay', { id })}
            />
          ) : null}
          {form.time !== undefined ? (
            <TextField
              id={ids.time}
              type="time"
              data-testid="tasks-form-time"
              aria-label="Time"
              value={form.time}
              command="tasks.setDraftTime"
              argument="time"
              className="w-28"
            />
          ) : null}
          {form.cron !== undefined ? (
            <TextField
              id={ids.cron}
              data-testid="tasks-form-cron"
              aria-label="Schedule, five fields"
              aria-invalid={form.scheduleProblem ? true : undefined}
              placeholder={form.cronPlaceholder}
              value={form.cron}
              command="tasks.setDraftCron"
              className="min-w-48 flex-1 font-mono"
            />
          ) : null}
        </div>
        {form.scheduleProblem ? (
          <p data-testid="tasks-form-schedule-problem" className="text-xs text-destructive select-text">
            {form.scheduleProblem}
          </p>
        ) : (
          <p data-testid="tasks-form-schedule-note" className="text-xs text-muted-foreground select-text">
            {form.scheduleNote}
          </p>
        )}
      </div>
      <div className="flex flex-col gap-1.5">
        <div role="group" aria-labelledby={ids.mode} className="flex items-center gap-2">
          <span id={ids.mode} className="chrome w-16 shrink-0 text-sm font-medium">
            Runs as
          </span>
          <Segmented
            label="Runs as"
            data-testid="tasks-form-mode"
            value={form.mode}
            options={form.modes.map((option) => ({ ...option, testid: 'tasks-form-mode-option' }))}
            onChange={(id) => void store.act('tasks.setDraftMode', { id })}
          />
        </div>
        {form.folder !== undefined ? (
          <div role="group" aria-labelledby={ids.folder} className="flex items-center gap-2">
            <span id={ids.folder} className="chrome w-16 shrink-0 text-sm font-medium">
              Folder
            </span>
            <PathBox path={form.folder} testid="tasks-form-folder" />
            <Button
              variant="outline"
              data-testid="tasks-form-choose-folder"
              disabled={choosing}
              onClick={() => void store.act('tasks.chooseDraftFolder')}
            >
              Choose…
            </Button>
            {form.canClearFolder ? (
              <IconButton
                label="Use a folder of its own"
                variant="outline"
                data-testid="tasks-form-clear-folder"
                onClick={() => void store.act('tasks.clearDraftFolder')}
              >
                <XIcon />
              </IconButton>
            ) : null}
          </div>
        ) : null}
        <p data-testid="tasks-form-folder-note" className="text-xs text-muted-foreground select-text">
          {form.folderNote}
        </p>
      </div>
    </>
  );
}

/** Where a scheduled task is made and edited. */
export function FormDialog() {
  const store = useTasksStore();
  const current = useTasks((s) => s.form);
  const form = useLast(current);
  return (
    <Dialog
      open={Boolean(current)}
      onOpenChange={(open) => {
        if (!open) void store.act('tasks.cancelEdit');
      }}
    >
      <DialogContent
        data-testid="tasks-form"
        aria-describedby={undefined}
        className="max-h-[calc(100%-2rem)] w-[560px] grid-rows-[auto_minmax(0,1fr)_auto] gap-4"
      >
        {form ? (
          <>
            <DialogHeader>
              <DialogTitle data-testid="tasks-form-title">{form.title}</DialogTitle>
            </DialogHeader>
            <div className="-mx-1 flex min-h-0 flex-col gap-4 overflow-y-auto px-1 py-0.5">
              <Problem inDialog />
              <FormBody form={form} />
            </div>
            <DialogFooter className="items-center border-t border-border pt-4">
              {!form.canSubmit && form.hint ? (
                <p data-testid="tasks-form-hint" className="mr-auto min-w-0 text-xs text-muted-foreground select-text">
                  {form.hint}
                </p>
              ) : null}
              <Button variant="outline" data-testid="tasks-form-cancel" onClick={() => void store.act('tasks.cancelEdit')}>
                Cancel
              </Button>
              <Hint text={form.hint} around>
                <Button data-testid="tasks-form-submit" disabled={!form.canSubmit} onClick={() => void store.act('tasks.submit')}>
                  {form.submitTitle}
                </Button>
              </Hint>
            </DialogFooter>
          </>
        ) : null}
      </DialogContent>
    </Dialog>
  );
}

/** The screenshot organizer's settings. */
export function OrganizerDialog() {
  const store = useTasksStore();
  const current = useTasks((s) => s.organizer);
  const settings = useLast(current);
  return (
    <Dialog
      open={Boolean(current)}
      onOpenChange={(open) => {
        if (!open) void store.act('tasks.cancelEdit');
      }}
    >
      <DialogContent
        data-testid="tasks-organizer"
        aria-describedby={undefined}
        className="max-h-[calc(100%-2rem)] w-[520px] grid-rows-[auto_minmax(0,1fr)_auto] gap-4"
      >
        {settings ? (
          <>
            <DialogHeader>
              <DialogTitle data-testid="tasks-organizer-title">{settings.title}</DialogTitle>
            </DialogHeader>
            <div className="-mx-1 flex min-h-0 flex-col gap-4 overflow-y-auto px-1 py-0.5">
              <Problem inDialog />
              <Settings settings={settings} />
            </div>
            <DialogFooter className="border-t border-border pt-4">
              <Button data-testid="tasks-organizer-done" onClick={() => void store.act('tasks.cancelEdit')}>
                Done
              </Button>
            </DialogFooter>
          </>
        ) : null}
      </DialogContent>
    </Dialog>
  );
}
