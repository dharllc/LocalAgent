import { cn } from 'cn';
import {
  CheckIcon,
  ChevronDownIcon,
  ChevronRightIcon,
  ImageIcon,
  OctagonAlertIcon,
  RefreshCwIcon,
  SearchIcon,
  SettingsIcon,
  TriangleAlertIcon,
  WrenchIcon,
} from 'lucide-react';
import { useMemo, useRef, useState } from 'react';
import { Hint } from '@/components/hint';
import { IconButton } from '@/components/icon-button';
import { InlineNote } from '@/components/inline-note';
import { MiddleTruncate } from '@/components/middle-truncate';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/popover';
import { useEnvironment } from './env';
import { modelMatches } from './state';
import { useChat, useChatStore } from './store';
import type { MemoryFit, ModelRow, NoModels } from './types';

export function NoModelsHelp({ info }: { info: NoModels }) {
  if (info.disabledNotice) return <p className="text-sm text-muted-foreground">{info.disabledNotice}</p>;
  return (
    <div className="flex flex-col gap-2 text-left text-sm">
      <p>No usable models found in:</p>
      <ul className="flex flex-col gap-1">
        {info.folders.map((folder) => (
          <li key={folder} className="font-mono text-mono break-all text-muted-foreground select-text">
            {folder}
          </li>
        ))}
      </ul>
      <pre className="overflow-x-auto rounded-md border bg-code px-3 py-2 font-mono text-mono text-code-foreground select-text">
        {info.exampleCommand}
      </pre>
    </div>
  );
}

/** Beside a memory warning: amber for a tight fit, red for a model that is too large. */
export function MemoryFitIcon({ fit, className }: { fit: MemoryFit; className?: string }) {
  const Icon = fit === 'tooLarge' ? OctagonAlertIcon : TriangleAlertIcon;
  return (
    <Icon
      aria-hidden
      data-fit={fit}
      className={cn('shrink-0', fit === 'tooLarge' ? 'text-destructive' : 'text-warning', className)}
    />
  );
}

const fitIcons: Record<MemoryFit, (props: { className?: string }) => React.ReactNode> = {
  tight: (props) => <MemoryFitIcon fit="tight" {...props} />,
  tooLarge: (props) => <MemoryFitIcon fit="tooLarge" {...props} />,
};

function Item({ model, selected, onChoose }: { model: ModelRow; selected: boolean; onChoose: () => void }) {
  return (
    <Button
      variant="ghost"
      role="option"
      aria-selected={selected}
      data-testid="model-item"
      data-id={model.id}
      data-image-model={model.imageModel || undefined}
      data-video-model={model.videoModel || undefined}
      disabled={!model.available}
      onClick={onChoose}
      // A model that cannot be chosen is dimmed by colour, not by transparency: its reason
      // is what the row is for, and stays readable.
      className="h-auto w-full items-start justify-start gap-2 px-2 py-1.5 text-left font-normal whitespace-normal text-foreground focus-visible:bg-accent disabled:text-muted-foreground disabled:opacity-100 has-[>svg]:px-2"
    >
      <CheckIcon className={cn('mt-px size-4 shrink-0 text-primary', !selected && 'invisible')} aria-hidden />
      <span className="flex min-w-0 flex-1 flex-col gap-0.5">
        <span className="flex items-center gap-2">
          <MiddleTruncate text={model.name} className={cn(selected && 'font-medium')} />
          {model.badges.map((badge) => (
            // Outlined, so the capsule still reads on a row that is pointed at.
            <Badge key={badge} variant="outline" size="sm" data-testid="model-badge" className="shrink-0 font-normal">
              {badge === 'Images' ? <ImageIcon aria-hidden /> : null}
              {badge}
            </Badge>
          ))}
          <span className="ml-auto shrink-0 pl-2 text-xs text-muted-foreground tabular-nums">{model.detail}</span>
        </span>
        {model.name !== model.repoID ? (
          <MiddleTruncate text={model.repoID} title={model.repoID} className="text-xs text-muted-foreground" />
        ) : null}
        {model.sessionNotice ? (
          // Why this model cannot run the chat the picker belongs to.
          <InlineNote tone="warning" icon={WrenchIcon} data-testid="model-session-notice">
            {model.sessionNotice}
          </InlineNote>
        ) : null}
        {model.unavailableReason ? (
          <span data-testid="model-reason" className="text-xs text-muted-foreground">
            {model.unavailableReason}
          </span>
        ) : null}
        {model.memoryWarning ? (
          // The words in the secondary colour; the sign says how tight the fit is.
          <InlineNote
            icon={fitIcons[model.memoryWarning.fit]}
            data-testid="model-memory-warning"
            data-fit={model.memoryWarning.fit}
          >
            {model.memoryWarning.summary}
          </InlineNote>
        ) : null}
      </span>
    </Button>
  );
}

function Picker({ onChoose, onManage }: { onChoose: (id: string) => void; onManage: () => void }) {
  const store = useChatStore();
  const models = useChat((s) => s.models);
  const selected = useChat((s) => s.selectedModel);
  const noModels = useChat((s) => s.noModels);
  const refreshing = useChat((s) => s.refreshingModels);
  const [filter, setFilter] = useState('');
  const [showsUnavailable, setShowsUnavailable] = useState(false);
  const list = useRef<HTMLDivElement>(null);
  const matching = useMemo(() => models.filter((model) => modelMatches(model, filter)), [models, filter]);
  // The ones that can be chosen, then the ones that cannot, dimmed, each with its reason:
  // a model this app cannot run, one still downloading, and the image model.
  const available = matching.filter((model) => model.available);
  const unavailable = matching.filter((model) => !model.available);
  const filtering = Boolean(filter.trim());
  const items = () => [...(list.current?.querySelectorAll<HTMLButtonElement>('button:enabled') ?? [])];
  return (
    <>
      <div className="relative shrink-0 border-b p-2">
        <SearchIcon
          className="pointer-events-none absolute top-1/2 left-4 size-3.5 -translate-y-1/2 text-muted-foreground"
          aria-hidden
        />
        <Input
          type="search"
          data-testid="model-search"
          aria-label="Search models"
          placeholder="Search models"
          spellCheck={false}
          className="pl-7"
          onInput={(event) => setFilter(event.currentTarget.value)}
          onKeyDown={(event) => {
            // Return chooses the first match.
            if (event.key === 'Enter' && !event.nativeEvent.isComposing) items()[0]?.click();
            if (event.key === 'ArrowDown') {
              event.preventDefault();
              items()[0]?.focus();
            }
          }}
        />
      </div>
      <div
        ref={list}
        data-testid="model-list"
        className="flex max-h-[420px] min-h-0 flex-1 flex-col overflow-y-auto p-1"
        onKeyDown={(event) => {
          if (event.key !== 'ArrowDown' && event.key !== 'ArrowUp') return;
          event.preventDefault();
          const all = items();
          const next = all.indexOf(document.activeElement as HTMLButtonElement) + (event.key === 'ArrowDown' ? 1 : -1);
          if (next < 0) list.current?.parentElement?.querySelector('input')?.focus();
          else all[Math.min(next, all.length - 1)]?.focus();
        }}
      >
        {!filtering && noModels ? (
          <div className="p-2">
            <NoModelsHelp info={noModels} />
          </div>
        ) : !matching.length ? (
          <p className="px-2 py-3 text-sm text-muted-foreground">No matching models.</p>
        ) : null}
        <div role="listbox" aria-label="Models" className="flex shrink-0 flex-col gap-px">
          {available.map((model) => (
            <Item key={model.id} model={model} selected={model.id === selected} onChoose={() => onChoose(model.id)} />
          ))}
        </div>
        {/* One line until asked for. A search looks through these too, and shows what it finds:
            the line is then only their heading. */}
        {unavailable.length ? (
          <>
            {filtering ? (
              <h3 data-testid="model-unavailable" className="mt-1 px-2 py-1.5 text-xs text-muted-foreground">
                {unavailable.length} unavailable
              </h3>
            ) : (
              <Button
                variant="ghost"
                data-testid="model-unavailable"
                aria-expanded={showsUnavailable}
                onClick={() => setShowsUnavailable(!showsUnavailable)}
                className="mt-1 justify-start gap-2 px-2 text-xs font-normal has-[>svg]:px-2"
              >
                <ChevronRightIcon className={cn('transition-transform', showsUnavailable && 'rotate-90')} aria-hidden />
                {unavailable.length} unavailable
              </Button>
            )}
            {filtering || showsUnavailable ? (
              <div role="listbox" aria-label="Unavailable models" className="flex shrink-0 flex-col gap-px">
                {unavailable.map((model) => (
                  <Item key={model.id} model={model} selected={false} onChoose={() => {}} />
                ))}
              </div>
            ) : null}
          </>
        ) : null}
      </div>
      <div className="flex shrink-0 items-center justify-between gap-2 border-t p-1">
        <Button variant="ghost" size="sm" data-testid="model-settings" onClick={onManage}>
          <SettingsIcon />
          Model Settings…
        </Button>
        <IconButton
          label="Refresh"
          size="icon-sm"
          data-testid="model-refresh"
          disabled={refreshing}
          onClick={() => void store.act('refreshModels')}
        >
          <RefreshCwIcon className={cn(refreshing && 'animate-spin')} />
        </IconButton>
      </div>
    </>
  );
}

export function ModelPicker({
  open,
  onOpenChange,
}: {
  open: boolean;
  /** `remember` is false when the picker closes because a model was chosen. */
  onOpenChange: (open: boolean, remember?: boolean) => void;
}) {
  const store = useChatStore();
  const env = useEnvironment();
  const title = useChat((s) => s.modelTitle);
  const progress = useChat((s) => s.loadingProgress);
  return (
    <Popover open={open} onOpenChange={(next) => onOpenChange(next)}>
      {/* The popover's trigger outside the hint, so the button looks pressed while the list is open. */}
      <PopoverTrigger asChild>
        <Hint text="Choose a model" keys="⌘K" side="top" suppressed={open}>
          <Button
            variant="ghost"
            data-testid="model-trigger"
            // As wide as its name where there is room for it. What it needs, which is what decides
            // whether the line breaks, is only enough to tell one model from another.
            className="relative w-0 max-w-max min-w-24 flex-1 overflow-hidden font-normal text-foreground has-[>svg]:px-2 @max-[340px]/composer:min-w-18 @max-[340px]/composer:has-[>svg]:px-1"
          >
            {/* Cut in the middle, as in the list: names that differ only at the end stay apart. */}
            <MiddleTruncate text={title} tail={8} className="max-w-60" />
            {progress != null ? (
              <span className="shrink-0 text-muted-foreground tabular-nums">{Math.round(100 * progress)}%</span>
            ) : null}
            <ChevronDownIcon className="size-3.5 text-muted-foreground @max-[340px]/composer:hidden" aria-hidden />
            {progress != null ? (
              <span
                aria-hidden
                className="absolute bottom-0 left-0 h-0.5 bg-primary transition-[width]"
                style={{ width: Math.round(100 * progress) + '%' }}
              />
            ) : null}
          </Button>
        </Hint>
      </PopoverTrigger>
      <PopoverContent
        side="top"
        align="end"
        aria-label="Choose Model"
        data-testid="model-picker"
        // The list scrolls between the search field and what is under it, which stay in reach.
        className="flex w-[min(420px,calc(100vw-1rem))] flex-col overflow-hidden p-0"
        onCloseAutoFocus={(event) => {
          event.preventDefault();
          env.focusDraft();
        }}
      >
        <Picker
          onChoose={(id) => {
            onOpenChange(false, false);
            void store.act('selectModel', { id });
          }}
          onManage={() => {
            onOpenChange(false);
            env.openSettings('models');
          }}
        />
      </PopoverContent>
    </Popover>
  );
}
