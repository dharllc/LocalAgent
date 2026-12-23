import { cn } from 'cn';
import { FolderIcon, SlidersHorizontalIcon, XIcon } from 'lucide-react';
import { useEffect, useState, type ReactNode } from 'react';
import { Hint } from '@/components/hint';
import { IconButton } from '@/components/icon-button';
import { InlineNote } from '@/components/inline-note';
import { MiddleTruncate } from '@/components/middle-truncate';
import { Spinner } from '@/components/spinner';
import { Button } from '@/components/ui/button';
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/components/ui/select';
import { Switch } from '@/components/ui/switch';
import { TextField, useMoved } from './fields';
import { Cell, Fold, Line, Pane, Quiet, Row, Section } from './form';
import { GenerationForm } from './generation';
import { useSettings, useSettingsStore } from './store';
import type { Generation, InstalledModel } from './types';

// The models on this Mac, a line each: its name, its size, and whether it is offered. A
// line opens on the model's alias and, for one that chats, on what is set for it. What
// every model starts from is the line above them.

/** The row that is open: a model's key, or this for the defaults. */
const defaults = 'defaults';

function AliasField({ model }: { model: InstalledModel }) {
  const store = useSettingsStore();
  const id = 'models-alias-' + model.key;
  return (
    <Line label="Alias" htmlFor={id}>
      <TextField
        id={id}
        placeholder="A shorter name, for the model picker"
        data-testid="models-alias"
        data-id={model.key}
        value={model.alias}
        onText={(text) => void store.act('settings.models.setAlias', { key: model.key, text }, 'alias-' + model.key)}
      />
    </Line>
  );
}

function ModelRow({
  model,
  open,
  customized,
  onToggle,
  children,
}: {
  model: InstalledModel;
  open: boolean;
  /** Something is set for this model alone. */
  customized?: boolean;
  onToggle: () => void;
  children?: ReactNode;
}) {
  const store = useSettingsStore();
  const [enabled, setEnabled] = useMoved(model.enabled);
  return (
    <Fold
      data-testid="models-row"
      data-id={model.key}
      open={open}
      onToggle={onToggle}
      name={
        <MiddleTruncate
          text={model.alias || model.name}
          title={model.name}
          className={cn(!enabled && 'text-muted-foreground')}
        />
      }
      // Its own name follows an alias, so that two of the same alias are told apart.
      detail={model.alias ? <MiddleTruncate text={model.name} title={model.name} /> : null}
      aside={
        <>
          {customized ? (
            <Hint text="This model has settings of its own">
              <SlidersHorizontalIcon
                role="img"
                aria-label="Has settings of its own"
                data-testid="models-customized"
                className="size-3.5 shrink-0"
              />
            </Hint>
          ) : null}
          {/* Its size, and its folder when there are two of it. */}
          <MiddleTruncate data-testid="models-detail" text={model.detail} title={model.detail} />
        </>
      }
      controls={
        <Hint around text="Offer this model">
          <Switch
            size="sm"
            checked={enabled}
            aria-label={`Offer ${model.name}`}
            data-testid="models-enabled"
            data-id={model.key}
            onCheckedChange={(on) => {
              setEnabled(on);
              void store.act('settings.models.setEnabled', { key: model.key, on });
            }}
          />
        </Hint>
      }
    >
      <AliasField model={model} />
      {children}
    </Fold>
  );
}

/** What a list says while there is nothing in it. */
function Nothing({ loaded, children }: { loaded: boolean; children: ReactNode }) {
  return (
    <Cell>
      <Quiet role="status" className="flex items-center gap-2">
        {loaded ? (
          children
        ) : (
          <>
            <Spinner />
            Finding models…
          </>
        )}
      </Quiet>
    </Cell>
  );
}

/** The one a picture or a video is made with, when there are several to choose from. */
function DefaultModel({
  kind,
  options,
  value,
  onChoose,
}: {
  kind: 'image' | 'video';
  options: { key: string; label: string }[];
  value: string | undefined;
  onChoose: (key: string) => void;
}) {
  if (options.length < 2) return null;
  const id = 'models-default-' + kind;
  return (
    <span className="flex items-center gap-2">
      <label htmlFor={id} className="text-xs text-muted-foreground">
        Default
      </label>
      <Select value={value} onValueChange={onChoose}>
        <SelectTrigger id={id} data-testid={id} size="sm" aria-label={`Default ${kind} model`} className="max-w-52">
          <SelectValue />
        </SelectTrigger>
        <SelectContent align="end" className="max-w-96">
          {options.map((option) => (
            <SelectItem key={option.key} value={option.key} data-testid={`models-${kind}-option`} data-id={option.key}>
              <MiddleTruncate text={option.label} title={option.label} />
            </SelectItem>
          ))}
        </SelectContent>
      </Select>
    </span>
  );
}

function Folders() {
  const store = useSettingsStore();
  const models = useSettings((s) => s.models);
  const choosing = useSettings((s) => Boolean(s.choosing));
  return (
    <Section
      title="Model folders"
      aside={
        <span className="flex gap-1">
          {models.loaded && !models.usesDefaultFolders ? (
            <Button
              variant="ghost"
              size="sm"
              data-testid="models-reset-folders"
              onClick={() => void store.act('settings.models.resetFolders')}
            >
              Reset to Default
            </Button>
          ) : null}
          <Button
            variant="outline"
            size="sm"
            data-testid="models-add-folder"
            disabled={!models.loaded || choosing}
            onClick={() => void store.act('settings.models.addFolder')}
          >
            Add Folder…
          </Button>
        </span>
      }
      footer="LocalAgent lists the MLX models it finds in these folders. It only reads them."
    >
      {models.folders.map((folder) => (
        <div
          key={folder.path}
          data-testid="models-folder"
          data-id={folder.path}
          className="flex h-10 items-center gap-2 pr-3 pl-4"
        >
          <FolderIcon className="size-4 shrink-0 text-muted-foreground" aria-hidden />
          <Hint text={folder.path} side="top" align="start">
            <MiddleTruncate text={folder.display} tail={24} className="flex-1 text-sm select-text" />
          </Hint>
          <IconButton
            label="Remove"
            tip="Stop looking in this folder"
            size="icon-sm"
            data-testid="models-folder-remove"
            disabled={!models.loaded}
            onClick={() => void store.act('settings.models.removeFolder', { path: folder.path })}
          >
            <XIcon />
          </IconButton>
        </div>
      ))}
    </Section>
  );
}

function Memory() {
  const store = useSettingsStore();
  const models = useSettings((s) => s.models);
  return (
    <Section title="Memory">
      <Row label="Unload models when idle for" htmlFor="models-idle-unload">
        <Select
          value={String(models.idleUnload)}
          onValueChange={(value) => void store.act('settings.models.setIdleUnload', { minutes: Number(value) })}
        >
          <SelectTrigger id="models-idle-unload" data-testid="models-idle-unload" className="min-w-28">
            <SelectValue />
          </SelectTrigger>
          <SelectContent align="end" data-testid="models-idle-unload-options">
            {models.idleUnloadOptions.map((option) => (
              <SelectItem
                key={option.minutes}
                value={String(option.minutes)}
                data-testid="models-idle-unload-option"
                data-id={option.minutes}
              >
                {option.label}
              </SelectItem>
            ))}
          </SelectContent>
        </Select>
      </Row>
      <Row
        label="Chats that answer at once"
        description="They share this Mac’s speed and memory. More chats wait their turn."
        htmlFor="models-responses-at-once"
      >
        <Select
          value={String(models.responsesAtOnce)}
          onValueChange={(value) => void store.act('settings.models.setResponsesAtOnce', { count: Number(value) })}
        >
          <SelectTrigger id="models-responses-at-once" data-testid="models-responses-at-once" className="min-w-28">
            <SelectValue />
          </SelectTrigger>
          <SelectContent align="end" data-testid="models-responses-at-once-options">
            {models.responsesAtOnceOptions.map((option) => (
              <SelectItem
                key={option.count}
                value={String(option.count)}
                data-testid="models-responses-at-once-option"
                data-id={option.count}
              >
                {option.label}
              </SelectItem>
            ))}
          </SelectContent>
        </Select>
      </Row>
    </Section>
  );
}

export function ModelsTab({ title }: { title: string }) {
  const store = useSettingsStore();
  const models = useSettings((s) => s.models);
  const generation = useSettings((s) => s.generation);
  const [opened, setOpened] = useState<string>();
  const toggle = (key: string) => setOpened(key === opened ? undefined : key);
  const choice = (key: string) => generation.choices.find((model) => model.key === key);
  // The app holds one model's settings at a time: the one that is open. A model can be listed,
  // and opened, a moment before the app has its settings; they are asked for once it does.
  const scope = opened === defaults || (opened && choice(opened)) ? opened : undefined;
  useEffect(() => {
    if (scope) void store.act('settings.generation.setScope', scope === defaults ? {} : { model: scope });
  }, [store, scope]);
  /** The settings of an open row, once they are the ones the app holds. */
  const settingsOf = (key: string) => (scope === key && (generation.model ?? defaults) === key ? <GenerationForm /> : null);
  // Settings saved for a model that is no longer here can still be read and removed.
  const missing = generation.choices.filter((model: Generation['choices'][number]) => !model.onDisk);
  // What went wrong is said in the open row, which goes when its model does: then it is said here.
  const listed = [defaults, ...models.chatModels.map((model) => model.key), ...missing.map((model) => model.key)];
  const saidInRow = opened !== undefined && listed.includes(opened) && settingsOf(opened) !== null;
  return (
    <Pane title={title} data-testid="models">
      <Section title="Chat models">
        {generation.error && !saidInRow ? (
          <Cell>
            <InlineNote tone="error" data-testid="models-error" role="alert">
              {generation.error}
            </InlineNote>
          </Cell>
        ) : null}
        <Fold
          data-testid="models-defaults"
          open={opened === defaults}
          onToggle={() => toggle(defaults)}
          name="Defaults for every model"
          detail={<span className="truncate">System prompt, response length, sampling</span>}
        >
          {settingsOf(defaults)}
        </Fold>
        {!models.catalogLoaded || !models.chatModels.length ? (
          <Nothing loaded={models.catalogLoaded}>No chat models found in your model folders.</Nothing>
        ) : (
          models.chatModels.map((model) => (
            <ModelRow
              key={model.key}
              model={model}
              open={opened === model.key}
              customized={choice(model.key)?.customized}
              onToggle={() => toggle(model.key)}
            >
              {settingsOf(model.key)}
            </ModelRow>
          ))
        )}
        {missing.map((model) => (
          <Fold
            key={model.key}
            data-testid="models-missing"
            data-id={model.key}
            open={opened === model.key}
            onToggle={() => toggle(model.key)}
            name={<MiddleTruncate text={model.name} title={model.name} className="text-muted-foreground" />}
          >
            {settingsOf(model.key)}
          </Fold>
        ))}
      </Section>
      {models.imageModels ? (
        <Section
          title="Image models"
          aside={
            <DefaultModel
              kind="image"
              options={models.imageOptions ?? []}
              value={models.defaultImageKey}
              onChoose={(key) => void store.act('settings.models.setImageModel', { key })}
            />
          }
        >
          {!models.catalogLoaded || !models.imageModels.length ? (
            <Nothing loaded={models.catalogLoaded}>No image models found in your model folders.</Nothing>
          ) : (
            models.imageModels.map((model) => (
              <ModelRow key={model.key} model={model} open={opened === model.key} onToggle={() => toggle(model.key)} />
            ))
          )}
        </Section>
      ) : null}
      {models.videoModels ? (
        <Section
          title="Video models"
          aside={
            <DefaultModel
              kind="video"
              options={models.videoOptions ?? []}
              value={models.defaultVideoKey}
              onChoose={(key) => void store.act('settings.models.setVideoModel', { key })}
            />
          }
        >
          {!models.catalogLoaded || !models.videoModels.length ? (
            <Nothing loaded={models.catalogLoaded}>No video models found in your model folders.</Nothing>
          ) : (
            models.videoModels.map((model) => (
              <ModelRow key={model.key} model={model} open={opened === model.key} onToggle={() => toggle(model.key)} />
            ))
          )}
        </Section>
      ) : null}
      <Folders />
      <Memory />
    </Pane>
  );
}
