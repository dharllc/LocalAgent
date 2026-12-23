import type { PermissionRequest } from '@/surfaces/chat/types';

export type Mode = 'chat' | 'agent';
export type Summary = {
  id: string;
  type: Mode;
  title: string;
  mark?: string;
  status?: 'needsPermission' | 'running' | 'unread';
};
export type Task = { id: string; type: Mode; name: string; chat?: string };
export type Activity = { running: string[]; waiting: string[] };
export type Library = {
  activity?: Activity;
  groups: { title: string; chats: Summary[] }[];
  tasks: Task[];
  models: { id: string; name: string; selected: boolean; tools: boolean }[];
  folder?: string;
};
export type Call = {
  id: string;
  name: string;
  target: string;
  status: string;
  permission?: Omit<PermissionRequest, 'alwaysLabel' | 'explanation'> & { folder?: string };
};
export type Message = {
  id: string;
  role: string;
  text: string;
  status: string;
  error?: string;
  calls: Call[];
  placeholder?: string;
  attachments: number;
};
export type Chat = {
  id: string;
  type: Mode;
  title: string;
  model: string;
  folder?: string;
  busy: boolean;
  turn?: string;
  messages: Message[];
  footer?: string;
  epoch?: string;
  revision?: number;
  saved?: string;
};
export type Update = { activity?: Activity } & (
  | { unchanged: true }
  | (Omit<Chat, 'messages'> & {
      messages?: Message[];
      patch?: { rows: Message[]; order?: string[] };
    })
);
export type Action =
  | { action: 'new'; text: string; model: string; type: Mode; folder?: string }
  | { action: 'reply'; id: string; text: string; after: string }
  | { action: 'stop'; id: string; turn: string }
  | { action: 'answer'; id: string; row: string; decision: 'allowOnce' | 'deny' }
  | { action: 'run'; task: string };
export type Client = {
  pair: (code: string) => Promise<void>;
  list: () => Promise<Library>;
  read: (id: string, previous?: Chat) => Promise<Update>;
  act: (request: Action) => Promise<{ id: string } | { error: string }>;
};

export class AccessError extends Error {}
export class Conflict extends Error {}

// A lost baseline requires a full read. Never merge rows across conversations.
export function merge(previous: Chat | undefined, update: Update): Chat | undefined {
  if ('unchanged' in update) return previous;
  const { messages, patch, ...next } = update;
  if (messages) return { ...next, messages };
  if (!previous || previous.id !== next.id || previous.epoch !== next.epoch || !patch) return;
  if (!patch.order && !patch.rows.length) return { ...next, messages: previous.messages };
  const rows = new Map(previous.messages.map((row) => [row.id, row]));
  for (const row of patch.rows) rows.set(row.id, row);
  const order = patch.order ?? previous.messages.map((row) => row.id);
  if (!order.every((id) => rows.has(id))) return;
  return { ...next, messages: order.map((id) => rows.get(id)!) };
}
