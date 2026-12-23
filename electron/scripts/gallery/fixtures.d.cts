import type {
  AttachmentChip,
  ChangedFile,
  ChatGroup,
  ContextMeter,
  Inspector,
  Message,
  ModelRow,
  PermissionRequest,
  ServerChoice,
  SkillRow,
  Skills,
  Snapshot,
  ToolCall,
} from '../../renderer/src/surfaces/chat/types';

// The unit tests in tests/renderer build their snapshots with the same helpers.
export function id(prefix?: string): string;
export function chat(overrides?: Partial<Snapshot>): Snapshot;
export function agent(overrides?: Partial<Snapshot>): Snapshot;
export function user(text: string, extra?: Partial<Message>): Message;
export function assistant(text: string, extra?: Partial<Message>): Message;
export function call(name: string, target: string, status: string, extra?: Partial<ToolCall>): ToolCall;
export function permission(kind: PermissionRequest['kind'], extra?: Partial<PermissionRequest>): PermissionRequest;
export function file(name: string, detail: string, extra?: Partial<AttachmentChip>): AttachmentChip;
export function meter(
  used: number,
  of: number,
  level?: ContextMeter['level'],
  options?: { next?: boolean }
): ContextMeter;
export function model(row: Partial<ModelRow> & Pick<ModelRow, 'id' | 'repoID' | 'name' | 'detail'>): ModelRow;
export function skills(rows?: SkillRow[], notice?: string): Skills;
export function inspector(changedFiles?: [path: string, change: ChangedFile['change']][]): Inspector;
export const models: ModelRow[];
export const groups: ChatGroup[];
export const servers: ServerChoice[];
export const sessionTypes: Snapshot['sessionTypes'];
export const thumbnail: string;
