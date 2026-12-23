import type { Message, ModelRow, Snapshot, SnapshotReply, ToolCall } from './types';

// A full snapshot establishes a baseline. Patches carry new row values and only
// include an order when the list changed (new reply, edit, regenerate, deletion).
export function mergeSnapshot(previous: Snapshot | undefined, next: SnapshotReply): Snapshot | null {
  if (Array.isArray(next.messages)) return next as Snapshot;
  const patch = next.messagePatch;
  if (!patch || !previous || previous.chatID !== next.chatID || !Array.isArray(patch.rows)) return null;
  if (!patch.rows.length && !patch.order) return { ...next, messages: previous.messages };
  const byID = new Map(previous.messages.map((row) => [row.id, row]));
  for (const row of patch.rows) byID.set(row.id, row);
  const messages = patch.order
    ? patch.order.map((id) => byID.get(id))
    : previous.messages.map((row) => byID.get(row.id));
  if (messages.some((value) => !value)) return null;
  return { ...next, messages } as Snapshot;
}

const same = (a: unknown, b: unknown) => a === b || JSON.stringify(a) === JSON.stringify(b);

// Every read parses a new object. Keeping the previous value of each part that did
// not change lets a component that reads `groups` or one message skip the frames
// that only moved a token somewhere else.
export function shareStructure(previous: Snapshot | undefined, next: Snapshot): Snapshot {
  if (!previous || previous.chatID !== next.chatID) return next;
  const shared = { ...next } as Record<string, unknown>;
  const before = previous as unknown as Record<string, unknown>;
  for (const [key, value] of Object.entries(next)) {
    if (key !== 'messages' && value !== null && typeof value === 'object' && same(before[key], value))
      shared[key] = before[key];
  }
  if (previous.messages !== next.messages) {
    const rows = new Map(previous.messages.map((row) => [row.id, row]));
    const messages = next.messages.map((row) => {
      const old = rows.get(row.id);
      return old && same(old, row) ? old : row;
    });
    const unchanged =
      messages.length === previous.messages.length &&
      messages.every((row, index) => row === previous.messages[index]);
    shared.messages = unchanged ? previous.messages : messages;
  }
  return shared as unknown as Snapshot;
}

export function modelMatches(model: Pick<ModelRow, 'name'> & { repoID?: string }, query: string) {
  const name = model.name.toLocaleLowerCase();
  const repo = model.repoID?.toLocaleLowerCase();
  return query
    .toLocaleLowerCase()
    .trim()
    .split(/\s+/)
    .every((term) => name.includes(term) || repo?.includes(term));
}

/** The call the model is waiting on, if any: the one Escape denies and Command-Return allows. */
export function pendingPermission(snapshot: Pick<Snapshot, 'messages'>): string | undefined {
  for (const message of snapshot.messages) {
    if (message.role === 'tool') continue;
    for (const call of message.calls ?? []) if (call.permission) return call.id;
  }
  return undefined;
}

/** One exchange: a message of the user's and every response the model gave to it. */
export interface Turn {
  /** The user's message, or the first response of a chat that begins with one. */
  id: string;
  user?: Message;
  replies: Message[];
}

/** The transcript as exchanges. A tool's own message is never drawn: its call's row shows it. */
export function groupTurns(messages: Message[]): Turn[] {
  const turns: Turn[] = [];
  for (const message of messages) {
    if (message.role === 'tool') continue;
    if (message.role === 'user') turns.push({ id: message.id, user: message, replies: [] });
    else if (turns.length) turns[turns.length - 1].replies.push(message);
    else turns.push({ id: message.id, replies: [message] });
  }
  return turns;
}

/**
 * A remark between two calls ("Now I'll run the tests."), which folds away with them, as
 * against something the model wrote to be read, which never does: one short paragraph.
 */
export const isRemark = (text: string) => text.trim().length <= 280 && !/\n\s*\n/.test(text.trim());

/** A call that made something to look at. Its row stays in view when the run is folded. */
export const madeMedia = (call: ToolCall) => Boolean(call.images?.length || call.videos?.length);

/**
 * Which part of a response its row draws (transcript.tsx).
 *
 *   whole   all of it: a plain answer
 *   step    all of it, on the way to an answer: closer together, its measurements on hover
 *   last    the step a run stopped at, without what follows it, which has a row of its own
 *   answer  what the response that ends a run says; its thinking is with the steps
 *   kept    what stays of a step once its run is folded: a long text, a picture, a video
 */
export type Part = 'whole' | 'step' | 'last' | 'answer' | 'kept';

/** Where a turn stands, which decides what each of its responses' rows draws. */
export interface RunState {
  /** The model called tools. An answer that took none is only that. */
  usesTools: boolean;
  /** The model is still at it. */
  working: boolean;
  /** Once it is over: its steps are on show. */
  open: boolean;
  /** It ends with something said. One that ends on a tool was stopped, failed or ran out of steps. */
  answered: boolean;
}

/** What a response's row draws, or nothing while it is folded away. */
export function partOf(reply: Message, isLast: boolean, run: RunState): Part | undefined {
  if (!run.usesTools) return 'whole';
  if (run.working) return 'step';
  if (isLast && run.answered) return 'answer';
  if (run.open) return isLast ? 'last' : 'step';
  return reply.calls.some(madeMedia) || !isRemark(reply.text) ? 'kept' : undefined;
}

/** What went wrong in a finished run, for the mark on its line: the worst of it, or nothing. */
export function runProblem(replies: Message[]): 'failed' | 'denied' | undefined {
  const states = replies.flatMap((reply) => reply.calls.map((call) => call.state));
  if (states.includes('failed')) return 'failed';
  return states.includes('denied') ? 'denied' : undefined;
}

// Only the two raster formats produced by AttachmentReader/ImageNormalizer and
// ImageThumbnails are admitted here. A model-supplied URL never becomes an image.
export function imageSource(value: unknown): string | null {
  if (typeof value === 'string' && /^data:image\/(?:png|jpe?g);base64,[A-Za-z0-9+/=]+$/.test(value))
    return value;
  return null;
}

export function clickableURL(value: unknown): string | null {
  try {
    const url = new URL(String(value));
    return ['http:', 'https:', 'mailto:'].includes(url.protocol) ? url.href : null;
  } catch {
    return null;
  }
}
