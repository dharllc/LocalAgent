import { cn } from 'cn';
import {
  ArrowUpIcon,
  EllipsisIcon,
  GripVerticalIcon,
  InboxIcon,
  InfoIcon,
  ListPlusIcon,
  PaperclipIcon,
  SquareIcon,
  XIcon,
} from 'lucide-react';
import { useEffect, useState, type MouseEvent } from 'react';
import { Hint } from '@/components/hint';
import { IconButton } from '@/components/icon-button';
import { LabelledRows } from '@/components/labelled-rows';
import { FailureNotice, Notice } from '@/components/notice';
import { Button } from '@/components/ui/button';
import {
  ContextMenu,
  ContextMenuContent,
  ContextMenuItem,
  ContextMenuSeparator,
  ContextMenuTrigger,
} from '@/components/ui/context-menu';
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu';
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/popover';
import { Chips } from './attachments';
import { useEnvironment, useSyncedField } from './env';
import { MemoryFitIcon, ModelPicker } from './model-picker';
import { FolderMenu, PermissionMenu, ToolsMenu } from './session-controls';
import { useChat, useChatStore, useChatView } from './store';
import type { ContextMeter as Meter, QueuedMessage } from './types';

// One queued message: its place in line, its first line, how many files go with it. The
// whole row is the handle for dragging; its menu (a right-click, the button at its end,
// or Return on the row) does the same without dragging.
function QueueRow({ item, index, last }: { item: QueuedMessage; index: number; last: boolean }) {
  const store = useChatStore();
  const [menu, setMenu] = useState(false);
  const [over, setOver] = useState(false);
  const move = (to: number) => void store.act('moveQueued', { id: item.id, index: to });
  const remove = () => void store.act('removeQueued', { id: item.id });
  const moves = [
    { id: 'next', label: 'Send Next', disabled: index === 0, run: () => move(0) },
    { id: 'up', label: 'Move Up', disabled: index === 0, run: () => move(index - 1) },
    { id: 'down', label: 'Move Down', disabled: last, run: () => move(index + 1) },
  ];
  return (
    <ContextMenu>
      <ContextMenuTrigger asChild>
        <div
          data-testid="queue-row"
          data-id={item.id}
          title={item.text}
          tabIndex={0}
          draggable
          className={cn(
            'group/row flex h-8 shrink-0 cursor-grab items-center gap-2 rounded-md pr-1 pl-1 text-sm hover:bg-accent active:cursor-grabbing',
            over && 'bg-accent ring-1 ring-ring'
          )}
          onDragStart={(event) => {
            dragged = item.id;
            event.dataTransfer.setData('text/plain', '');
            event.dataTransfer.effectAllowed = 'move';
          }}
          onDragEnd={() => {
            dragged = null;
            setOver(false);
          }}
          onDragOver={(event) => {
            if (!dragged) return;
            event.preventDefault();
            setOver(true);
          }}
          onDragLeave={() => setOver(false)}
          onDrop={(event) => {
            if (!dragged) return;
            event.preventDefault();
            event.stopPropagation();
            setOver(false);
            void store.act('moveQueued', { id: dragged, index });
            dragged = null;
          }}
          onKeyDown={(event) => {
            if (event.target === event.currentTarget && (event.key === 'Enter' || event.key === 'ContextMenu'))
              setMenu(true);
          }}
        >
          <GripVerticalIcon className="size-3.5 shrink-0 text-muted-foreground" aria-hidden />
          <span className="w-4 shrink-0 text-center text-xs text-muted-foreground tabular-nums">{index + 1}</span>
          <span className="min-w-0 flex-1 truncate">{item.text}</span>
          {item.note ? (
            <span className="flex shrink-0 items-center gap-1 text-xs text-muted-foreground">
              <PaperclipIcon className="size-3" aria-hidden />
              {item.note}
            </span>
          ) : null}
          <DropdownMenu open={menu} onOpenChange={setMenu}>
            <DropdownMenuTrigger asChild>
              <IconButton label="Queued message" size="icon-sm" data-testid="queue-menu">
                <EllipsisIcon />
              </IconButton>
            </DropdownMenuTrigger>
            <DropdownMenuContent align="end">
              {moves.map((action) => (
                <DropdownMenuItem key={action.id} disabled={action.disabled} onSelect={action.run}>
                  {action.label}
                </DropdownMenuItem>
              ))}
              <DropdownMenuSeparator />
              <DropdownMenuItem variant="destructive" onSelect={remove}>
                Remove from Queue
              </DropdownMenuItem>
            </DropdownMenuContent>
          </DropdownMenu>
          <IconButton label="Remove from the queue" size="icon-sm" data-testid="queue-remove" onClick={remove}>
            <XIcon />
          </IconButton>
        </div>
      </ContextMenuTrigger>
      <ContextMenuContent data-testid="queue-context-menu">
        {moves.map((action) => (
          <ContextMenuItem
            key={action.id}
            data-testid={'queue-move-' + action.id}
            disabled={action.disabled}
            onSelect={action.run}
          >
            {action.label}
          </ContextMenuItem>
        ))}
        <ContextMenuSeparator />
        <ContextMenuItem variant="destructive" data-testid="queue-context-remove" onSelect={remove}>
          Remove from Queue
        </ContextMenuItem>
      </ContextMenuContent>
    </ContextMenu>
  );
}

// The row being dragged. A drag never leaves the list, so one variable is enough.
let dragged: string | null = null;

function Queue() {
  const store = useChatStore();
  const queue = useChat((s) => s.queue);
  const paused = useChat((s) => s.queuePaused);
  const title = useChat((s) => s.queueTitle);
  if (!queue.length) return null;
  return (
    <section data-testid="queue" aria-label="Queued messages" className="chrome rounded-lg border bg-card">
      <div className="flex h-8 items-center gap-2 border-b pr-1 pl-3 text-xs font-medium text-muted-foreground">
        <InboxIcon className={cn('size-3.5 shrink-0', paused && 'text-warning')} aria-hidden />
        <span data-testid="queue-title" className={cn('flex-1', paused && 'text-warning')}>
          {title}
        </span>
        {paused ? (
          <Hint text="Send the first queued message. The rest follow as each is answered.">
            <Button variant="outline" size="sm" data-testid="queue-resume" onClick={() => void store.act('resumeQueue')}>
              Resume
            </Button>
          </Hint>
        ) : null}
      </div>
      {/* Five rows, then the list scrolls: the queue never pushes a prompt out of the window. */}
      <div className="flex max-h-[168px] flex-col overflow-y-auto p-1">
        {queue.map((item, index) => (
          <QueueRow key={item.id} item={item} index={index} last={index === queue.length - 1} />
        ))}
      </div>
    </section>
  );
}

const meterTone = { normal: 'text-muted-foreground', warning: 'text-warning', critical: 'text-destructive' };

/** How full the context window is, as a ring that closes. */
function Ring({ fraction }: { fraction: number }) {
  const share = Math.min(1, Math.max(0, fraction));
  return (
    <svg
      viewBox="0 0 16 16"
      role="progressbar"
      aria-label="Context window in use"
      aria-valuemin={0}
      aria-valuemax={100}
      aria-valuenow={Math.round(100 * share)}
      className="size-4 -rotate-90 fill-none stroke-2"
    >
      <circle cx="8" cy="8" r="6" className="stroke-current opacity-25" />
      {/* As long as the circle is round (2πr), so the dash is the share of it. */}
      <circle cx="8" cy="8" r="6" pathLength={100} strokeDasharray={`${100 * share} 100`} className="stroke-current" />
    </svg>
  );
}

// The ring alone while there is room. From three quarters of the window, where the oldest
// messages may soon be left out, it says how full it is as well, in the app's colour for it.
function ContextMeter({ meter }: { meter: Meter }) {
  const [open, setOpen] = useState(false);
  const store = useChatStore();
  useEffect(() => store.onChatChange(() => setOpen(false)), [store]);
  const calm = meter.level === 'normal' && meter.fraction != null;
  return (
    <Popover open={open} onOpenChange={setOpen}>
      {/* The popover's trigger outside the hint, so the button shows that it is open. */}
      <PopoverTrigger asChild>
        <Hint
          side="top"
          align="end"
          suppressed={open}
          text={
            <span className="flex flex-col gap-0.5 whitespace-pre-wrap">
              {meter.detail.map((row, index) => (
                <span key={index} className="flex justify-between gap-4">
                  <span>{row.label}</span>
                  <span className="tabular-nums">{row.value}</span>
                </span>
              ))}
            </span>
          }
        >
          <Button
            variant="ghost"
            data-testid="context-meter"
            data-level={meter.level}
            className={cn(
              // Words that do not fit are cut before the buttons beside them are.
              'min-w-0 shrink px-1.5 text-xs font-normal tabular-nums has-[>svg]:px-1.5',
              // In the narrowest window its room is the model's name's, until it has something to say.
              calm && '@max-[340px]/composer:hidden',
              meterTone[meter.level] ?? meterTone.normal
            )}
          >
            {/* What it holds in full, for assistive technology; on screen the ring says it. */}
            <span className="sr-only">{meter.label}</span>
            {calm ? null : (
              <span aria-hidden className="truncate">
                {meter.fraction != null ? Math.round(100 * meter.fraction) + '%' : meter.label}
              </span>
            )}
            {meter.fraction != null ? <Ring fraction={meter.fraction} /> : null}
          </Button>
        </Hint>
      </PopoverTrigger>
      {/* Wide enough for "From the prompt cache" beside "about 201,400 tokens" on one line. */}
      <PopoverContent side="top" align="end" data-testid="context-detail" className="w-96 p-3">
        <h3 className="mb-2 text-sm font-semibold">Context window</h3>
        <LabelledRows rows={meter.detail} />
        {meter.notes.map((note, index) => (
          <p key={index} className="mt-2 text-xs text-muted-foreground">
            {note}
          </p>
        ))}
      </PopoverContent>
    </Popover>
  );
}

/**
 * Asked above the composer before a model that strains this Mac's memory is first loaded:
 * Load or Cancel for a tight fit, Load Anyway or Cancel for one that is too large. The rest
 * of the window stays usable while it waits, and Escape answers Cancel. The app holds the
 * question and words it.
 */
export function MemoryPrompt() {
  const store = useChatStore();
  const memory = useChat((s) => s.memory);
  if (!memory) return null;
  return (
    <section
      data-testid="memory-prompt"
      data-fit={memory.fit}
      aria-label={memory.title}
      className="chrome flex items-start gap-3 rounded-xl border bg-card p-3 text-card-foreground shadow-sm"
    >
      <MemoryFitIcon fit={memory.fit} className="mt-0.5 size-5" />
      <div className="flex min-w-0 flex-1 flex-col gap-1">
        <h2 data-testid="memory-title" className="text-sm font-semibold">
          {memory.title}
        </h2>
        <p className="text-sm text-muted-foreground select-text">{memory.message}</p>
        <div className="flex gap-2 pt-1">
          <Button variant="outline" size="sm" data-testid="memory-cancel" onClick={() => void store.act('cancelMemory')}>
            {memory.cancel}
          </Button>
          <Button size="sm" data-testid="memory-confirm" onClick={() => void store.act('confirmMemory')}>
            {memory.confirm}
          </Button>
        </div>
      </div>
    </section>
  );
}

export function Banners() {
  const store = useChatStore();
  const env = useEnvironment();
  const failed = useChatView((view) => view.failed);
  const problems = useChat((s) => s.serverProblems);
  const waiting = useChat((s) => s.notice);
  const attachment = useChat((s) => s.attachmentNotice);
  const toolError = useChat((s) => s.toolError);
  const offersFolder = useChat((s) => s.offersFolderChoice);
  const folder = useChat((s) => s.folder);
  // Files that were not attached: the app says it as what the chat waits for too, unless
  // something comes before it. It is the one of these that can be put away.
  const refusal = attachment && (!waiting || waiting === attachment) ? attachment : undefined;
  const problem = refusal ?? toolError;
  return (
    <>
      {failed ? <Failure /> : null}
      {problems.map((problem) => (
        <Notice
          key={problem.id}
          tone="warning"
          data-testid="banner-server-problem"
          actions={
            <Button variant="outline" size="sm" onClick={() => env.openServerSettings(problem.id)}>
              Open in Settings…
            </Button>
          }
        >
          {problem.text}
        </Notice>
      ))}
      {waiting && !refusal ? (
        // What the chat waits for, said beside where it is answered: a line, with no box of its own.
        <div
          data-testid="composer-notice"
          data-tone="info"
          className="flex min-h-6 items-center gap-2 px-2 text-sm text-muted-foreground"
        >
          <InfoIcon className="size-3.5 shrink-0" aria-hidden />
          <span className="min-w-0 flex-1 select-text">{waiting}</span>
          {/* With no folder at all, the composer's own button asks for one. */}
          {offersFolder && folder ? (
            <Button variant="outline" size="sm" onClick={() => void store.act('chooseFolder')}>
              Choose Folder…
            </Button>
          ) : null}
        </div>
      ) : problem ? (
        <Notice
          tone={refusal ? 'warning' : 'error'}
          data-testid="composer-notice"
          actions={
            refusal ? (
              <IconButton
                label="Dismiss attachment notice"
                size="icon-sm"
                data-testid="attachment-notice-dismiss"
                onClick={() => void store.act('dismissAttachment')}
              >
                <XIcon />
              </IconButton>
            ) : undefined
          }
        >
          {problem}
        </Notice>
      ) : null}
    </>
  );
}

/** An action did not reach the app, or the window could not read its state. */
export function Failure() {
  const store = useChatStore();
  return (
    <FailureNotice
      data-testid="banner-failure"
      onDismiss={store.dismissFailure}
      onRetry={() => {
        store.dismissFailure();
        store.refresh();
      }}
    />
  );
}

export function Composer({
  pickerOpen,
  onPickerOpenChange,
}: {
  pickerOpen: boolean;
  onPickerOpenChange: (open: boolean, remember?: boolean) => void;
}) {
  const store = useChatStore();
  const env = useEnvironment();
  const draft = useChat((s) => s.draft);
  const placeholder = useChat((s) => s.composerPrompt);
  const canAttach = useChat((s) => s.canAttach);
  const busy = useChat((s) => s.busy);
  const canSend = useChat((s) => s.canSend);
  const canQueue = useChat((s) => s.canQueue);
  const attachments = useChat((s) => s.attachments);
  const reading = useChat((s) => s.attachmentReading);
  const meter = useChat((s) => s.context);
  const submitting = useChatView((view) => view.submitting);
  const field = env.draft;
  useSyncedField(field, draft);
  useEffect(() => field.current?.focus(), [field]);
  const send = () => {
    env.pin();
    void store.send(field.current?.value ?? '');
  };
  const showSend = !busy || canQueue;
  // Anywhere on the composer that is not a control of its own is the field's.
  const focusField = (event: MouseEvent) => {
    if (event.target === event.currentTarget) field.current?.focus();
  };
  return (
    <section
      data-testid="composer"
      aria-label="Message composer"
      className="mx-auto flex w-full max-w-[800px] flex-col gap-2 px-6 pb-4"
    >
      <MemoryPrompt />
      <Banners />
      <Queue />
      <div
        className="@container/composer flex flex-col gap-1.5 rounded-xl border border-input bg-card p-2 shadow-sm transition-colors focus-within:border-ring"
        onClick={focusField}
      >
        <Chips
          files={attachments}
          reading={reading}
          owner="composer"
          data-testid="composer-chips"
          className="px-1 pt-1"
        />
        <textarea
          ref={field}
          rows={1}
          data-testid="composer-draft"
          aria-label="Message"
          placeholder={placeholder}
          spellCheck={false}
          autoComplete="off"
          defaultValue=""
          className="field-sizing-content max-h-[35vh] min-h-8 w-full resize-none bg-transparent px-2 pt-1.5 text-base outline-none"
          onInput={(event) => void store.act('draft', { text: event.currentTarget.value })}
          onKeyDown={(event) => {
            if (
              event.key === 'Enter' &&
              !event.shiftKey &&
              !event.altKey &&
              !event.metaKey &&
              !event.nativeEvent.isComposing
            ) {
              event.preventDefault();
              send();
            }
          }}
        />
        {/* One line while it fits. When it does not, what sends the message goes to a second
            line whole, and no control is cut off. */}
        <div
          data-testid="composer-controls"
          className="chrome flex flex-wrap items-center gap-x-0.5 gap-y-1"
          onClick={focusField}
        >
          <IconButton
            label="Attach files"
            side="top"
            data-testid="composer-attach"
            disabled={!canAttach}
            onClick={() => void store.act('chooseAttachments')}
          >
            <PaperclipIcon />
          </IconButton>
          <FolderMenu />
          <PermissionMenu />
          <ToolsMenu />
          <div className="flex max-w-full flex-1 items-center justify-end gap-0.5" onClick={focusField}>
            {meter ? <ContextMeter meter={meter} /> : null}
            <ModelPicker open={pickerOpen} onOpenChange={onPickerOpenChange} />
            {showSend ? (
              <IconButton
                label={busy ? 'Add to queue' : 'Send'}
                variant={busy ? 'secondary' : 'default'}
                className="ml-1 rounded-full"
                data-testid="composer-send"
                disabled={submitting || (!canSend && !canQueue)}
                onClick={send}
              >
                {busy ? <ListPlusIcon /> : <ArrowUpIcon />}
              </IconButton>
            ) : null}
            {busy ? (
              <IconButton
                label="Stop generating"
                hint="⌘."
                variant="default"
                className="ml-1 rounded-full"
                data-testid="composer-stop"
                onClick={() => void store.act('stop')}
              >
                <SquareIcon className="size-3 fill-current" />
              </IconButton>
            ) : null}
          </div>
        </div>
      </div>
    </section>
  );
}
