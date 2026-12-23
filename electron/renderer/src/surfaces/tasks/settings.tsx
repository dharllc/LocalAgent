import { FolderOpenIcon } from 'lucide-react';
import { useId, useRef, type ReactNode } from 'react';
import { IconButton } from '@/components/icon-button';
import { InlineNote } from '@/components/inline-note';
import { Button } from '@/components/ui/button';
import { Slider } from '@/components/ui/slider';
import { Switch } from '@/components/ui/switch';
import { Textarea } from '@/components/ui/textarea';
import { Choice, Field, PathBox } from './controls';
import { useMoved, useSyncedText } from './fields';
import { useTasks, useTasksStore } from './store';
import type { OrganizerSettings } from './types';

// The screenshot organizer's settings, in their dialog. Nothing is kept here. Each
// control shows what the app holds and sends one command when it is worked; what the app
// made of it comes back in the next snapshot. The tool reads the saved settings at its
// next run, so a change needs no button to apply it.

/** A folder, as the app writes it, and the way to choose another in the app's own chooser. */
function Folder({
  label,
  path,
  note,
  choosing,
  testid,
  onChoose,
  children,
}: {
  label: string;
  path: string;
  note: string;
  choosing: boolean;
  testid: string;
  onChoose: () => void;
  children?: ReactNode;
}) {
  return (
    <Field label={label} note={note}>
      <div className="flex items-center gap-1.5">
        <PathBox path={path} testid={testid} />
        {children}
        <Button variant="outline" data-testid={testid + '-choose'} disabled={choosing} onClick={onChoose}>
          Choose…
        </Button>
      </div>
    </Field>
  );
}

function Instructions({ text }: { text: string }) {
  const store = useTasksStore();
  const field = useRef<HTMLTextAreaElement>(null);
  const id = useId();
  useSyncedText(field, text);
  return (
    <Field
      label="Instructions"
      htmlFor={id}
      note="Added to what the model is told about each screenshot: the categories you want, how to name things."
    >
      <Textarea
        ref={field}
        id={id}
        data-testid="tasks-instructions"
        placeholder="Optional"
        spellCheck={false}
        autoComplete="off"
        autoCapitalize="off"
        defaultValue={text}
        className="h-24 min-h-24 overflow-y-auto select-text [field-sizing:fixed]"
        // The whole text at every change. Only the newest still waiting is sent.
        onInput={(event) =>
          void store.act('tasks.setInstructions', { text: event.currentTarget.value }, 'instructions')
        }
        // Left alone again: show what the app holds, should it differ.
        onBlur={store.refresh}
      />
    </Field>
  );
}

export function Settings({ settings }: { settings: OrganizerSettings }) {
  const store = useTasksStore();
  const choosing = useTasks((s) => Boolean(s.choosing));
  const [confidence, moveConfidence] = useMoved(settings.minimumConfidence);
  const [anyName, moveAnyName] = useMoved(settings.acceptsAnyImageName);
  const ids = { trigger: useId(), model: useId(), uncertain: useId(), anyName: useId() };
  return (
    <section aria-label="Settings" data-testid="tasks-settings" className="flex flex-col gap-4">
      <Field label="When it runs" htmlFor={ids.trigger}>
        <Choice
          id={ids.trigger}
          testid="tasks-trigger"
          value={settings.trigger}
          options={settings.triggers}
          onChoose={(id) => void store.act('tasks.setTrigger', { id })}
        />
      </Field>
      <Folder
        label="Watched folder"
        path={settings.watchedFolder}
        note="Where your screenshots are saved. Only screenshots saved from now on are organized."
        choosing={choosing}
        testid="tasks-watched"
        onChoose={() => void store.act('tasks.chooseWatchedFolder')}
      />
      <Folder
        label="Destination"
        path={settings.destinationFolder}
        note="A folder is made here for each category."
        choosing={choosing}
        testid="tasks-destination"
        onChoose={() => void store.act('tasks.chooseDestinationFolder')}
      >
        <IconButton
          label="Show in Finder"
          variant="outline"
          data-testid="tasks-destination-reveal"
          onClick={() => void store.act('tasks.revealDestination')}
        >
          <FolderOpenIcon />
        </IconButton>
      </Folder>
      <Field label="Model" htmlFor={ids.model}>
        <Choice
          id={ids.model}
          testid="tasks-model"
          value={settings.model}
          options={settings.models}
          placeholder={settings.models.length ? 'Choose a model' : 'No model'}
          disabled={!settings.models.length}
          onChoose={(id) => void store.act('tasks.setModel', { id })}
        />
        {settings.modelNote ? (
          <InlineNote tone="warning" data-testid="tasks-model-note" role="status">
            {settings.modelNote}
          </InlineNote>
        ) : null}
      </Field>
      <Field
        label="Uncertain below"
        value={
          <span data-testid="tasks-confidence-label" className="text-sm text-muted-foreground tabular-nums">
            {settings.confidenceLabel}
          </span>
        }
        note="A screenshot the model is less sure of than this counts as uncertain."
      >
        <Slider
          thumbLabel="Uncertain below"
          data-testid="tasks-confidence"
          min={0}
          max={1}
          step={0.05}
          value={[confidence]}
          onValueChange={([value]) => {
            moveConfidence(value);
            void store.act('tasks.setMinimumConfidence', { value }, 'confidence');
          }}
        />
      </Field>
      <Field label="When uncertain" htmlFor={ids.uncertain}>
        <Choice
          id={ids.uncertain}
          testid="tasks-uncertain"
          value={settings.uncertain}
          options={settings.uncertainOptions}
          onChoose={(id) => void store.act('tasks.setUncertain', { id })}
        />
      </Field>
      <div className="flex items-start justify-between gap-4">
        <div className="flex min-w-0 flex-col gap-0.5">
          <label htmlFor={ids.anyName} className="chrome text-sm font-medium">
            Every image, not only screenshots
          </label>
          <p className="text-xs text-muted-foreground select-text">
            Takes any image saved to the watched folder, whatever it is called.
          </p>
        </div>
        <Switch
          id={ids.anyName}
          data-testid="tasks-any-name"
          checked={anyName}
          onCheckedChange={(on) => {
            moveAnyName(on);
            void store.act('tasks.setAcceptsAnyImageName', { on });
          }}
        />
      </div>
      <Instructions text={settings.instructions} />
    </section>
  );
}
