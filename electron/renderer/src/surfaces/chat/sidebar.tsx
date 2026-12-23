import { cn } from 'cn';
import {
  CalendarClockIcon,
  ChartColumnIcon,
  ClipboardCopyIcon,
  EllipsisIcon,
  HandIcon,
  SearchIcon,
  SettingsIcon,
  SquarePenIcon,
  Trash2Icon,
} from 'lucide-react';
import { useRef, useState, type KeyboardEvent, type RefObject } from 'react';
import { ConfirmDialog } from '@/components/confirm-dialog';
import { Hint } from '@/components/hint';
import { IconButton } from '@/components/icon-button';
import { Spinner } from '@/components/spinner';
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
import { Input } from '@/components/ui/input';
import { useEnvironment } from './env';
import { useChat, useChatStore } from './store';
import type { ChatRow } from './types';

// Working, waiting for permission, or answered while nobody was looking. The app says
// which; its words for it are the mark's tooltip and what assistive technology reads.
function Mark({ kind, label }: { kind: NonNullable<ChatRow['markKind']>; label: string | undefined }) {
  const icon =
    kind === 'needsPermission' ? (
      <HandIcon className="text-warning" />
    ) : kind === 'unread' ? (
      <span className="size-2 rounded-full bg-info" />
    ) : (
      <Spinner />
    );
  return (
    <span
      role="img"
      data-testid="chat-row-mark"
      data-kind={kind}
      title={label}
      aria-label={label}
      className="grid size-4 shrink-0 place-items-center [&_svg]:size-3.5"
    >
      {icon}
    </span>
  );
}

function Row({ chat, current, onDelete }: { chat: ChatRow; current: boolean; onDelete: () => void }) {
  const store = useChatStore();
  // One trace at a time in a window: its items are off while one is made.
  const tracing = useChat((s) => Boolean(s.trace?.busy));
  // Copy Trace copies at once, with no question: the chat this row names, whichever chat
  // the window shows (docs/spec/trace-export.md).
  const copyTrace = () => void store.act('copyTrace', { id: chat.id });
  return (
    <ContextMenu>
      <ContextMenuTrigger asChild>
        <div
          data-testid="chat-row"
          data-id={chat.id}
          aria-current={current}
          className={cn(
            'group/row relative flex h-7 items-center rounded-md text-sm',
            current ? 'bg-sidebar-accent text-sidebar-accent-foreground' : 'hover:bg-sidebar-accent/60'
          )}
        >
          <button
            type="button"
            data-testid="chat-row-open"
            title={chat.title}
            onClick={() => void store.act('selectChat', { id: chat.id })}
            className="flex h-full min-w-0 flex-1 items-center gap-1.5 rounded-md pr-1 pl-2 text-left"
          >
            <span
              data-testid="chat-row-title"
              className={cn('min-w-0 flex-1 truncate', chat.markKind === 'unread' && 'font-semibold')}
            >
              {chat.title}
            </span>
            {/* Most chats are an agent's: the kind is said to assistive technology, and drawn nowhere. */}
            {chat.type === 'agent' ? <span className="sr-only">, agent chat</span> : null}
            {chat.markKind ? <Mark kind={chat.markKind} label={chat.mark} /> : null}
          </button>
          <DropdownMenu>
            <DropdownMenuTrigger asChild>
              <IconButton
                label={'Actions for ' + chat.title}
                tip="More"
                size="icon-sm"
                data-testid="chat-row-menu"
                className="mr-0.5 hidden group-focus-within/row:inline-flex group-hover/row:inline-flex data-[state=open]:inline-flex"
              >
                <EllipsisIcon />
              </IconButton>
            </DropdownMenuTrigger>
            <DropdownMenuContent align="start">
              <DropdownMenuItem data-testid="chat-trace-copy" disabled={tracing} onSelect={copyTrace}>
                <ClipboardCopyIcon />
                Copy Trace (Unredacted)
              </DropdownMenuItem>
              <DropdownMenuSeparator />
              <DropdownMenuItem variant="destructive" data-testid="chat-delete" onSelect={onDelete}>
                <Trash2Icon />
                Delete Chat…
              </DropdownMenuItem>
            </DropdownMenuContent>
          </DropdownMenu>
        </div>
      </ContextMenuTrigger>
      <ContextMenuContent>
        <ContextMenuItem data-testid="chat-context-trace-copy" disabled={tracing} onSelect={copyTrace}>
          <ClipboardCopyIcon />
          Copy Trace (Unredacted)
        </ContextMenuItem>
        <ContextMenuSeparator />
        <ContextMenuItem variant="destructive" onSelect={onDelete}>
          <Trash2Icon />
          Delete Chat…
        </ContextMenuItem>
      </ContextMenuContent>
    </ContextMenu>
  );
}

// Everything the sidebar leads to looks the same: an icon and its name, the width of the list.
const destination = 'w-full justify-start gap-2 px-2 font-normal text-sidebar-foreground has-[>svg]:px-2 [&_svg]:text-muted-foreground';

/** The sidebar's width, in points. */
export const sidebarWidth = { ideal: 240, min: 200, max: 360 };

/** The sidebar's right edge: drag it, or use the arrow keys, to make it wider or narrower. */
function SidebarResizer({ width, onResize }: { width: number; onResize: (width: number) => void }) {
  const drag = useRef<{ x: number; width: number } | null>(null);
  const clamp = (value: number) => Math.round(Math.min(sidebarWidth.max, Math.max(sidebarWidth.min, value)));
  return (
    <div
      role="separator"
      aria-orientation="vertical"
      aria-label="Resize sidebar"
      aria-valuemin={sidebarWidth.min}
      aria-valuemax={sidebarWidth.max}
      aria-valuenow={width}
      tabIndex={0}
      data-testid="sidebar-resizer"
      className="absolute inset-y-0 -right-1 z-10 w-2 cursor-col-resize -outline-offset-2 hover:bg-primary/20 active:bg-primary/30 max-[740px]:hidden"
      onPointerDown={(event) => {
        if (event.button !== 0) return;
        event.preventDefault();
        event.currentTarget.setPointerCapture(event.pointerId);
        drag.current = { x: event.clientX, width };
      }}
      onPointerMove={(event) => {
        if (drag.current) onResize(clamp(drag.current.width + event.clientX - drag.current.x));
      }}
      onPointerUp={() => {
        drag.current = null;
      }}
      onPointerCancel={() => {
        drag.current = null;
      }}
      onDoubleClick={() => onResize(sidebarWidth.ideal)}
      onKeyDown={(event) => {
        if (event.key === 'ArrowRight') onResize(clamp(width + 16));
        else if (event.key === 'ArrowLeft') onResize(clamp(width - 16));
        else return;
        event.preventDefault();
      }}
    />
  );
}

/**
 * The arrow keys go from chat to chat in the list, and open each; Home and End go to the
 * first and the last.
 */
function moveBetweenChats(event: KeyboardEvent<HTMLElement>, select: (id: string) => void) {
  // A row's menu button takes ArrowDown to open its menu: that key is not for the list.
  if (event.defaultPrevented) return;
  const step = { ArrowDown: 1, ArrowUp: -1 }[event.key];
  if (step === undefined && event.key !== 'Home' && event.key !== 'End') return;
  const rows = [...event.currentTarget.querySelectorAll<HTMLElement>('[data-testid="chat-row"]')];
  if (!rows.length) return;
  const at = rows.findIndex((row) => row.contains(document.activeElement));
  const next =
    event.key === 'Home'
      ? 0
      : event.key === 'End'
        ? rows.length - 1
        : at < 0
          ? 0
          : Math.min(rows.length - 1, Math.max(0, at + (step ?? 0)));
  event.preventDefault();
  rows[next].querySelector<HTMLElement>('[data-testid="chat-row-open"]')?.focus();
  const id = rows[next].dataset.id;
  if (id && next !== at) select(id);
}

export function Sidebar({
  hidden,
  search,
  width = sidebarWidth.ideal,
  onResize = () => {},
}: {
  hidden: boolean;
  search: RefObject<HTMLInputElement | null>;
  width?: number;
  onResize?: (width: number) => void;
}) {
  const store = useChatStore();
  const env = useEnvironment();
  const groups = useChat((s) => s.groups);
  const chatID = useChat((s) => s.chatID);
  const empty = useChat((s) => s.sidebarEmpty);
  const error = useChat((s) => s.sidebarError);
  const version = useChat((s) => s.version);
  const [deleting, setDeleting] = useState<ChatRow | null>(null);
  return (
    <aside
      data-testid="sidebar"
      aria-label="Saved chats"
      hidden={hidden}
      style={{ width }}
      className="chrome relative flex shrink-0 flex-col border-r border-sidebar-border bg-sidebar text-sidebar-foreground max-[740px]:w-48!"
    >
      <SidebarResizer width={width} onResize={onResize} />
      <div className="flex flex-col gap-0.5 p-2">
        <Button
          variant="ghost"
          className={destination}
          data-testid="sidebar-new-chat"
          onClick={() => {
            void store.act('newChat');
            env.focusDraft();
          }}
        >
          <SquarePenIcon />
          New Chat
        </Button>
        {/* The tasks the app runs by itself are in a window of their own. */}
        <Button
          variant="ghost"
          className={destination}
          data-testid="sidebar-scheduled"
          onClick={() => void store.openWindow('aux.tasks')}
        >
          <CalendarClockIcon />
          Scheduled
        </Button>
        <div className="relative">
          <SearchIcon
            className="pointer-events-none absolute top-1/2 left-2 size-4 -translate-y-1/2 text-muted-foreground"
            aria-hidden
          />
          {/* In line with the two above it: a field that is found by its words, not by a box. */}
          <Input
            ref={search}
            type="search"
            data-testid="sidebar-search"
            placeholder="Search chats"
            aria-label="Search chats"
            autoComplete="off"
            spellCheck={false}
            className="border-0 bg-transparent pl-8 shadow-none hover:bg-sidebar-accent focus:bg-background dark:bg-transparent"
            onInput={(event) => void store.act('search', { text: event.currentTarget.value })}
          />
        </div>
      </div>
      <nav
        data-testid="chat-list"
        aria-label="Conversations"
        className="min-h-0 flex-1 overflow-y-auto px-2 pb-2"
        onKeyDown={(event) => moveBetweenChats(event, (id) => void store.act('selectChat', { id }))}
      >
        {error ? (
          <p data-testid="sidebar-error" className="px-2 py-2 text-sm text-destructive">
            {error}
          </p>
        ) : null}
        {empty ? (
          <p data-testid="sidebar-empty" className="px-2 py-2 text-sm text-muted-foreground">
            {empty}
          </p>
        ) : null}
        {groups.map((group) => (
          <section key={group.title} aria-label={group.title} className="flex flex-col gap-px pb-2">
            <h2 className="group-label px-2 pt-2 pb-1">{group.title}</h2>
            {group.chats.map((chat) => (
              <Row
                key={chat.id}
                chat={chat}
                current={chat.id === chatID}
                onDelete={() => setDeleting(chat)}
              />
            ))}
          </section>
        ))}
      </nav>
      <div className="flex items-center gap-0.5 border-t border-sidebar-border p-2">
        <Hint text="Settings" keys="⌘," side="top" align="start">
          <Button
            variant="ghost"
            className={cn(destination, 'w-auto')}
            data-testid="settings-button"
            onClick={() => env.openSettings()}
          >
            <SettingsIcon />
            Settings
          </Button>
        </Hint>
        <span className="flex-1" />
        <Hint text="Show changelog" side="top">
          <Button
            variant="ghost"
            size="sm"
            data-testid="sidebar-version"
            className="font-normal text-xs tabular-nums"
            onClick={env.openChangelog}
          >
            v{version}
          </Button>
        </Hint>
        <IconButton
          label="Analytics"
          hint="⇧⌘A"
          side="top"
          data-testid="analytics-button"
          onClick={() => void store.openWindow('aux.analytics')}
        >
          <ChartColumnIcon />
        </IconButton>
      </div>
      <ConfirmDialog
        name="delete-chat-dialog"
        confirmTestId="delete-chat-confirm"
        cancelTestId="delete-chat-cancel"
        destructive
        question={
          deleting
            ? {
                title: 'Delete this chat?',
                message: 'The saved conversation “' + deleting.title + '” will be deleted.',
                confirm: 'Delete',
              }
            : null
        }
        onConfirm={() => {
          if (deleting) void store.act('deleteChat', { id: deleting.id });
          setDeleting(null);
        }}
        onCancel={() => setDeleting(null)}
      />
    </aside>
  );
}
