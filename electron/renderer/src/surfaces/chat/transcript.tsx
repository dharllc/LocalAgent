import { cn } from 'cn';
import {
  BanIcon,
  BrainIcon,
  ChevronRightIcon,
  CirclePauseIcon,
  CircleXIcon,
  PaperclipIcon,
  PencilIcon,
  RotateCcwIcon,
} from 'lucide-react';
import { Fragment, memo, useEffect, useLayoutEffect, useMemo, useReducer, useRef, type RefObject } from 'react';
import { CopyButton } from '@/components/copy-button';
import { Hint } from '@/components/hint';
import { IconButton } from '@/components/icon-button';
import { LabelledRows } from '@/components/labelled-rows';
import { RendersHTML } from '@/components/markdown';
import { Notice } from '@/components/notice';
import { Spinner } from '@/components/spinner';
import { Button } from '@/components/ui/button';
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/popover';
import { Progress } from '@/components/ui/progress';
import { Chips } from './attachments';
import { useEnvironment, useNearby, useSyncedField } from './env';
import { ChatBlocks, useMarkdown } from './markdown';
import { groupTurns, isRemark, madeMedia, partOf, runProblem, type Part, type Turn as TurnRows } from './state';
import { useChat, useChatStore } from './store';
import { ToolCallRow } from './tool-calls';
import type { Message, ToolCall } from './types';

function MessageMarkdown({ message }: { message: Message }) {
  const { scroll } = useEnvironment();
  const [node, near] = useNearby(scroll);
  const blocks = useMarkdown(message.text, message.streaming, near);
  return (
    <div ref={node} data-testid="message-markdown" className="markdown select-text">
      {blocks ? (
        <ChatBlocks blocks={blocks} path={message.id} />
      ) : (
        <span className="whitespace-pre-wrap">{message.text}</span>
      )}
    </div>
  );
}

/** What the model thought, on a line like a tool call's. It opens in place. */
function Thinking({ message }: { message: Message }) {
  const store = useChatStore();
  if (!message.thinking) return null;
  const open = message.showsThinking;
  return (
    <div data-testid="message-thinking" data-state={open ? 'open' : 'closed'} className="-mx-2 flex flex-col">
      <button
        type="button"
        data-testid="thinking-toggle"
        aria-expanded={open}
        onClick={() => void store.act('thinking', { id: message.id, open: !open })}
        className="chrome group/call flex h-7 items-center gap-2 self-start rounded-md px-2 text-sm font-medium text-muted-foreground hover:bg-accent hover:text-foreground"
      >
        <BrainIcon className="size-4" aria-hidden />
        Thinking
        <ChevronRightIcon
          className={cn(
            'size-3.5 opacity-0 transition group-hover/call:opacity-100 group-focus-visible/call:opacity-100',
            open && 'rotate-90 opacity-100'
          )}
          aria-hidden
        />
      </button>
      {open ? (
        <div className="pt-1 pr-2 pb-2 pl-8 text-sm whitespace-pre-wrap text-muted-foreground select-text">
          {message.thinking}
        </div>
      ) : null}
    </div>
  );
}

function Stats({ message }: { message: Message }) {
  if (!message.stats) return null;
  return (
    <Popover>
      {/* The popover's trigger outside the hint, so the button shows that it is open. */}
      <PopoverTrigger asChild>
        <Hint text="Show all measurements">
          <button
            type="button"
            data-testid="message-stats"
            className="rounded-md px-1 text-xs text-muted-foreground tabular-nums hover:bg-accent hover:text-foreground data-[state=open]:bg-accent data-[state=open]:text-foreground"
          >
            {message.stats}
          </button>
        </Hint>
      </PopoverTrigger>
      <PopoverContent align="start" className="w-auto max-w-[min(360px,90vw)] min-w-56 p-3">
        <h3 className="mb-2 text-sm font-semibold">Response measurements</h3>
        <LabelledRows rows={message.detail} />
      </PopoverContent>
    </Popover>
  );
}

function Actions({ message, step = false }: { message: Message; step?: boolean }) {
  const store = useChatStore();
  // In an agent chat this says that the turn is run again and what the tools did stays done.
  const regenerateHelp = useChat((s) => s.regenerateHelp);
  const user = message.role === 'user';
  const shows =
    message.streaming || message.speed || message.stats || message.canEdit || message.canCopy || message.canRegenerate;
  if (!shows) return null;
  // Out of the way until the message is pointed at or focused.
  const onHover =
    'opacity-0 transition-opacity group-focus-within/message:opacity-100 group-hover/message:opacity-100 has-data-[state=open]:opacity-100';
  return (
    <div
      className={cn(
        'chrome flex min-h-6 shrink-0 items-center gap-1',
        // Under the bubble at its right edge, 4 pixels from it and 4 from the next message:
        // the row hangs into the space between the two rather than adding its height to it.
        user && ['-mt-1 -mb-5 self-end', onHover],
        // A step of a run on its way to the answer: over its corner, taking no room of its own.
        step &&
          !message.streaming && ['absolute -top-2 right-0 z-1 rounded-md border bg-popover px-0.5 shadow-xs', onHover]
      )}
    >
      {/* A response that is still arriving says so, beside its live speed. */}
      {message.streaming ? <Spinner className="mx-1" /> : null}
      {message.speed ? <span className="px-1 text-xs text-muted-foreground tabular-nums">{message.speed}</span> : null}
      <Stats message={message} />
      {message.canEdit ? (
        <IconButton
          label="Edit and resend"
          size="icon-sm"
          data-testid="message-edit"
          onClick={() => void store.act('beginEdit')}
        >
          <PencilIcon />
        </IconButton>
      ) : null}
      {message.canCopy ? (
        <CopyButton
          label="Copy message"
          size="icon-sm"
          data-testid="message-copy"
          copy={() => store.request('copy', { id: message.id })}
        />
      ) : null}
      {message.canRegenerate ? (
        <IconButton
          label="Regenerate"
          tip={regenerateHelp || 'Regenerate'}
          size="icon-sm"
          data-testid="message-regenerate"
          onClick={() => void store.act('regenerate')}
        >
          <RotateCcwIcon />
        </IconButton>
      ) : null}
    </div>
  );
}

// Edit-and-resend, in the place of the message it replaces.
function Editor() {
  const store = useChatStore();
  const field = useRef<HTMLTextAreaElement>(null);
  const editDraft = useChat((s) => s.editDraft);
  const attachments = useChat((s) => s.editAttachments);
  const reading = useChat((s) => s.editAttachmentReading);
  const notice = useChat((s) => s.editNotice || s.editAttachmentNotice || '');
  const canCommit = useChat((s) => s.canCommitEdit);
  useSyncedField(field, editDraft);
  useEffect(() => {
    const frame = requestAnimationFrame(() => field.current?.focus());
    return () => cancelAnimationFrame(frame);
  }, []);
  const commit = () => void store.act('commitEdit', { text: field.current?.value ?? '' });
  return (
    <div
      data-testid="edit-frame"
      className="flex w-full flex-col gap-2 rounded-xl border border-input bg-card p-3 shadow-sm transition-colors focus-within:border-ring"
    >
      <Chips files={attachments} reading={reading} owner="edit" data-testid="edit-chips" />
      <textarea
        ref={field}
        rows={3}
        data-testid="edit-draft"
        aria-label="Edit message"
        spellCheck={false}
        defaultValue=""
        className="field-sizing-content max-h-[40vh] min-h-16 w-full resize-none bg-transparent text-base outline-none"
        onInput={(event) => void store.act('editDraft', { text: event.currentTarget.value })}
        onKeyDown={(event) => {
          if (event.key === 'Enter' && !event.shiftKey && !event.altKey && !event.nativeEvent.isComposing) {
            event.preventDefault();
            commit();
          }
        }}
      />
      {notice ? (
        <div data-testid="edit-notice" className="text-xs text-warning">
          {notice}
        </div>
      ) : null}
      <div className="chrome flex items-center gap-2">
        <IconButton
          label="Attach files"
          data-testid="edit-attach"
          onClick={() => void store.act('chooseAttachments')}
        >
          <PaperclipIcon />
        </IconButton>
        <span className="flex-1" />
        <Button variant="outline" data-testid="edit-cancel" onClick={() => void store.act('cancelEdit')}>
          Cancel
        </Button>
        <Button data-testid="edit-resend" disabled={!canCommit} onClick={commit}>
          Resend
        </Button>
      </div>
    </div>
  );
}

function UserMessage({ message, editing }: { message: Message; editing: boolean }) {
  if (editing) return <Editor />;
  return (
    <>
      <Chips files={message.attachments} className="justify-end" />
      {message.text ? (
        <div
          data-testid="message-text"
          className="max-w-[85%] self-end rounded-xl bg-bubble px-3.5 py-2 text-base whitespace-pre-wrap text-bubble-foreground select-text [overflow-wrap:anywhere]"
        >
          {message.text}
        </div>
      ) : null}
      <Actions message={message} />
    </>
  );
}

function ToolCalls({ calls }: { calls: ToolCall[] }) {
  if (!calls.length) return null;
  return (
    <div data-testid="tool-calls" className="flex flex-col">
      {calls.map((call) => (
        <ToolCallRow key={call.id} call={call} />
      ))}
    </div>
  );
}

/** A row draws part of a response (state.ts), or `end`: what follows the step a run stopped at. */
type RowPart = Part | 'end';

function AssistantMessage({ message, part }: { message: Message; part: RowPart }) {
  const store = useChatStore();
  const works = part === 'whole' || part === 'step' || part === 'last';
  const speaks = works || part === 'answer' || (part === 'kept' && !isRemark(message.text));
  return (
    <>
      {works ? <Thinking message={message} /> : null}
      {speaks && message.text ? <MessageMarkdown message={message} /> : null}
      {works ? <ToolCalls calls={message.calls} /> : part === 'kept' ? <ToolCalls calls={message.calls.filter(madeMedia)} /> : null}
      {part === 'last' || part === 'kept' ? null : (
        <>
          {message.placeholder ? (
            <div data-testid="message-placeholder" className="chrome text-sm text-muted-foreground">
              {message.placeholder}
            </div>
          ) : null}
          {message.error ? (
            <Notice
              tone="error"
              data-testid="message-error"
              role="alert"
              actions={
                message.canRegenerate ? (
                  <Button variant="outline" size="sm" data-testid="message-retry" onClick={() => void store.act('retry')}>
                    Retry
                  </Button>
                ) : undefined
              }
            >
              {message.error}
            </Notice>
          ) : null}
          <Actions message={message} step={part === 'step'} />
        </>
      )}
    </>
  );
}

/** The steps of a run that is open again, beside a line that says how far they go. */
const rail = 'ml-1.5 border-l pl-4.5';

// A row is drawn again only when its own snapshot object changed (mergeSnapshot and
// shareStructure keep the others), so a streaming token touches one row.
const MessageRow = memo(function MessageRow({
  message,
  editing = false,
  marked = false,
  railed = false,
  part = 'whole',
}: {
  message: Message;
  editing?: boolean;
  marked?: boolean;
  railed?: boolean;
  part?: RowPart;
}) {
  const user = message.role === 'user';
  // What follows a run's last step belongs to that step's own row, which is the message.
  if (part === 'end')
    return (
      <div data-testid="message-end" data-id={message.id} className="group/message flex flex-col gap-2 pb-3">
        <AssistantMessage message={message} part={part} />
      </div>
    );
  return (
    <article
      data-testid="message"
      data-id={message.id}
      data-role={user ? 'user' : 'assistant'}
      data-part={part}
      aria-label={user ? 'Your message' : 'Model response'}
      className={cn(
        'group/message relative flex flex-col gap-2',
        part === 'whole' || part === 'answer' ? 'py-3' : 'py-1',
        railed && rail
      )}
    >
      {marked ? <ContextMarker /> : null}
      {user ? <UserMessage message={message} editing={editing} /> : <AssistantMessage message={message} part={part} />}
    </article>
  );
});

function ContextMarker() {
  return (
    <div
      data-testid="context-marker"
      className="chrome mb-2 flex items-center gap-3 text-xs text-muted-foreground before:h-px before:flex-1 before:bg-border after:h-px after:flex-1 after:bg-border"
    >
      Earlier messages are no longer in the model’s context
    </div>
  );
}

/** The one line a finished run is: what it came to, and what went wrong in it. It opens the steps. */
function RunLine({
  replies,
  open,
  toggle,
  onToggle,
}: {
  replies: Message[];
  open: boolean;
  toggle: RefObject<HTMLButtonElement | null>;
  onToggle: () => void;
}) {
  const problem = runProblem(replies);
  return (
    <div data-testid="run" data-state={open ? 'open' : 'closed'} className="flex pt-2 pb-1">
      <Hint
        side="top"
        align="start"
        text="This turn: model responses, tool calls, time generating, and time the tools ran"
      >
        <button
          ref={toggle}
          type="button"
          data-testid="run-toggle"
          aria-expanded={open}
          onClick={onToggle}
          className="chrome -ml-1 flex min-h-7 items-center gap-1.5 rounded-md px-1 text-left text-sm text-muted-foreground tabular-nums hover:bg-accent hover:text-foreground"
        >
          <ChevronRightIcon className={cn('size-4 shrink-0 transition-transform', open && 'rotate-90')} aria-hidden />
          {/* The summary is the app's, and there is none when the stats line is switched off. */}
          <span data-testid="message-summary">{replies[replies.length - 1].summary ?? 'Steps'}</span>
          {problem === 'failed' ? (
            <CircleXIcon role="img" aria-label="A tool call failed" className="size-3.5 shrink-0" />
          ) : problem === 'denied' ? (
            <BanIcon role="img" aria-label="A tool call was denied" className="size-3.5 shrink-0" />
          ) : null}
        </button>
      </Hint>
    </div>
  );
}

/**
 * Everything the model did for one message of the user's, and what it said at the end.
 *
 * An answer that took no tools is only that. With tools it is a run. While the model works,
 * each step is on show as it happens. Once it is over the steps fold into one line, the
 * turn's summary, and the answer is what is left: the line opens them again. Nothing worth
 * reading goes with them. A picture, a video or a text of some length stays; a call that
 * failed or was denied leaves its mark on the line; and a run that stopped before it
 * answered, or that the user was looking into or reading further up, stays open.
 *
 * Whatever the turn's state, the rows are one list, each by its response's own key. So what
 * is on show before and after a run ends (the answer, a picture) stays the row it was: it is
 * not made afresh, with its Markdown to be parsed and its picture to be drawn again.
 */
function Replies({ id, replies, live, marker }: { id: string; replies: Message[]; live: boolean; marker: string | undefined }) {
  const { openCalls, openRuns, overlays, layout, following, scroll } = useEnvironment();
  const toggle = useRef<HTMLButtonElement>(null);
  const held = useRef<number | null>(null);
  const [, redraw] = useReducer((count: number) => count + 1, 0);
  const last = replies.at(-1);
  const usesTools = replies.some((reply) => reply.calls.length > 0);
  const answered = last !== undefined && !last.calls.length;
  // The chat is busy from the moment a message is sent, and the message is in the list a moment
  // later. Until then the run before it is the last one, and is as finished as it was.
  const working = live && !(openRuns.has(id) && answered && !last.streaming);
  if (usesTools && working) openRuns.delete(id);
  else if (usesTools && !openRuns.has(id))
    openRuns.set(
      id,
      !answered ||
        !last.text ||
        !following() ||
        replies.some((reply) => reply.showsThinking || reply.calls.some((call) => openCalls.has(call.id)))
    );
  const open = openRuns.get(id) === true;
  const over = usesTools && !working;
  const parts = replies.map((reply) => partOf(reply, reply === last, { usesTools, working, open, answered }));
  // The line that was clicked stays under the pointer, whatever opened or folded below it.
  useLayoutEffect(() => {
    const area = scroll.current;
    if (held.current === null || !area || !toggle.current) return layout();
    area.scrollTop += toggle.current.getBoundingClientRect().top - held.current;
    held.current = null;
    overlays.schedule();
  }, [open, working, layout, overlays, scroll]);
  return (
    <>
      {over ? (
        <>
          {/* The marker is at its response. Over the line only while that is folded away in it. */}
          {replies.some((reply, index) => reply.id === marker && !parts[index]) ? <ContextMarker /> : null}
          <RunLine
            replies={replies}
            open={open}
            toggle={toggle}
            onToggle={() => {
              held.current = toggle.current?.getBoundingClientRect().top ?? null;
              openRuns.set(id, !open);
              redraw();
            }}
          />
        </>
      ) : null}
      {replies.map((reply, index) => {
        const part = parts[index];
        const shown = over && open;
        const marked = reply.id === marker;
        const thinks = shown && part === 'answer' && Boolean(reply.thinking);
        return (
          <Fragment key={reply.id}>
            {thinks ? (
              <>
                {marked ? <ContextMarker /> : null}
                <div className={cn('py-1', rail)}>
                  <Thinking message={reply} />
                </div>
              </>
            ) : null}
            {part ? (
              <MessageRow
                message={reply}
                part={part}
                railed={shown && part !== 'answer'}
                marked={marked && !thinks}
              />
            ) : null}
            {over && !answered && reply === last ? <MessageRow message={reply} part="end" /> : null}
          </Fragment>
        );
      })}
    </>
  );
}

const sameRows = (a: Message[], b: Message[]) => a.length === b.length && a.every((row, index) => row === b[index]);

const Turn = memo(
  function Turn({
    turn,
    live,
    editingID,
    marker,
  }: {
    turn: TurnRows;
    /** The model is still at it. */
    live: boolean;
    editingID: string | undefined;
    marker: string | undefined;
  }) {
    const { id, user, replies } = turn;
    return (
      <>
        {user ? <MessageRow message={user} editing={editingID === user.id} marked={marker === user.id} /> : null}
        <Replies id={id} replies={replies} live={live} marker={marker} />
      </>
    );
  },
  (before, after) =>
    before.turn.user === after.turn.user &&
    sameRows(before.turn.replies, after.turn.replies) &&
    before.live === after.live &&
    before.editingID === after.editingID &&
    before.marker === after.marker
);

// After the last message: waiting, a model loading, the model reading the prompt (where
// its response will be, until it has something to show), an error with Retry, a message
// that got no response, or a tool turn that stopped before the model answered.
function Footer() {
  const store = useChatStore();
  const footer = useChat((s) => s.footer);
  if (!footer) return null;
  const { action, kind } = footer;
  const button = action ? (
    <Button variant="outline" size="sm" data-testid="footer-action" onClick={() => void store.act(action)}>
      {footer.label}
    </Button>
  ) : null;
  if (kind === 'error') {
    return (
      <div className="pt-1 pb-4">
        <Notice tone="error" data-testid="transcript-footer" data-kind={kind} role="alert" actions={button ?? undefined}>
          {footer.text}
        </Notice>
      </div>
    );
  }
  return (
    <div
      data-testid="transcript-footer"
      data-kind={kind}
      className="chrome flex min-h-6 items-center gap-2 pt-1 pb-4 text-sm text-muted-foreground"
    >
      {footer.progress != null ? (
        <Progress
          data-testid="footer-progress"
          aria-label={footer.progressLabel}
          value={Math.round(100 * Math.min(1, Math.max(0, footer.progress)))}
          className="h-1.5 w-[120px] shrink-0"
        />
      ) : kind === 'turn' ? (
        <CirclePauseIcon className="size-4 shrink-0" aria-hidden />
      ) : kind === 'unanswered' ? null : (
        <Spinner className="text-current" />
      )}
      <span className="tabular-nums">{footer.text}</span>
      {button}
    </div>
  );
}

export function Transcript({ messagesRef }: { messagesRef: React.RefObject<HTMLDivElement | null> }) {
  const messages = useChat((s) => s.messages);
  const busy = useChat((s) => s.busy);
  const editingID = useChat((s) => s.editingID);
  const contextMarker = useChat((s) => s.contextMarker);
  const rendersHTML = useChat((s) => s.rendersHTML);
  const turns = useMemo(() => groupTurns(messages), [messages]);
  const { layout } = useEnvironment();
  useLayoutEffect(layout);
  return (
    <div className="mx-auto w-full max-w-[800px] px-6">
      <div ref={messagesRef} data-testid="messages" className={cn(turns.length && 'pt-1')}>
        <RendersHTML value={rendersHTML}>
          {turns.map((turn, index) => (
            <Turn
              key={turn.id}
              turn={turn}
              live={busy && index === turns.length - 1}
              editingID={editingID}
              marker={contextMarker}
            />
          ))}
        </RendersHTML>
      </div>
      <Footer />
    </div>
  );
}
