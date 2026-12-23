// The chat window's state as electron/Bridge/ChatSnapshot.swift and ChatPanels.swift
// present it. Swift owns the conversation; this is what one frame of it looks like. A
// field added there is added here, and nowhere else is the shape written down.
//
// An optional field is left out, never null. Every label is the app's: the window shows
// it as it is and builds none of its own from other fields.

export interface LabelledValue {
  label: string;
  value: string;
}

/** What a file is, for its icon. */
export type AttachmentKind = 'text' | 'pdf' | 'image';

export interface AttachmentChip {
  id: string;
  name: string;
  detail: string;
  kind: AttachmentKind;
  /** A small PNG as a data URL, for an image. */
  image?: string;
}

export interface AttachmentPreview {
  id: string;
  name: string;
  detail: string;
  note?: string;
  kind: string;
  image?: string;
  text?: string;
}

export interface DiffLine {
  kind: 'fileHeader' | 'hunkHeader' | 'added' | 'removed' | 'context' | 'note';
  text: string;
}

export interface PermissionRequest {
  /** "Create a new file?", "Run this command?", "Add this skill?" and so on. */
  title: string;
  /** The file's path, the folder a command runs in, a server tool's name, a skill's name. */
  subject: string;
  /** Line counts, or the time limit. */
  summary: string;
  /** Decides the layout. */
  kind: 'diff' | 'command' | 'serverCall';
  /** The command line, a server call's arguments as JSON, or the whole diff as text. */
  detail: string;
  lines?: DiffLine[];
  truncated?: boolean;
  truncatedNotice?: string;
  /** A skill's other files, as paths below its folder. */
  files?: string[];
  /** For a server's tool: the server's name. */
  server?: string;
  caution?: string;
  /** Absent for a prompt with no "always allow" choice: saving or removing a skill. */
  alwaysLabel?: string;
  /** The tooltip of the "always allow" button. Empty when there is none. */
  explanation: string;
  denyLabel: string;
  allowOnceLabel: string;
}

/** Which tool a row is for. Chooses its icon. */
export type ToolKind =
  | 'list_files'
  | 'read_file'
  | 'search'
  | 'write_file'
  | 'edit_file'
  | 'run_command'
  | 'use_skill'
  | 'save_skill'
  | 'remove_skill'
  | 'generate_image'
  | 'generate_video'
  | 'server'
  | 'unknown';

/** Where a call is on its way to a result. Chooses its status icon; never shown as text. */
export type ToolState =
  | 'writing'
  | 'waiting'
  | 'running'
  | 'awaitingPermission'
  | 'succeeded'
  | 'failed'
  | 'denied'
  | 'stopped'
  | 'unanswered';

/** A picture `generate_image` made. Its own bytes are asked for by id (`toolImage`). */
export interface ToolImage {
  id: string;
  /** The accessibility label and alt text. */
  label: string;
  /** In pixels. Absent only when the bytes cannot be read as an image. */
  width?: number;
  height?: number;
  /** A small JPEG as a data URL, shown until the picture itself has arrived. Absent while hidden. */
  thumbnail?: string;
  /** The user hid it: a gray box of its size stands in its place until they show it again. */
  hidden?: boolean;
}

/** What `toolImage` answers: the picture in full, as a PNG data URL. */
export interface FullToolImage {
  id: string;
  label: string;
  image: string;
  width?: number;
  height?: number;
}

/** How far an image is, for a progress bar. `status` says the same in words. */
export type ImageProgress =
  | { stage: 'writing' }
  | { stage: 'loading'; fraction: number }
  | { stage: 'encodingPrompt' }
  | { stage: 'encodingImages' }
  | { stage: 'denoising'; step: number; total: number }
  | { stage: 'decoding' };

/** A video `generate_video` made. No bytes of it are in the snapshot: they are asked for by id (`toolVideo`). */
export interface ToolVideo {
  id: string;
  /** The accessibility label. */
  label: string;
  /** In pixels. Absent, with `seconds`, only when the bytes cannot be read as an MP4. */
  width?: number;
  height?: number;
  /** How long it plays. */
  seconds?: number;
  /** The user hid it: a gray box of its size stands in its place until they show it again. */
  hidden?: boolean;
}

/** What `toolVideo` answers: the video in full, as an MP4 data URL. */
export interface FullToolVideo {
  id: string;
  label: string;
  video: string;
  width?: number;
  height?: number;
  seconds?: number;
}

/** The eye on the header of a call that made a picture or a video, in the app's words. */
export interface MediaVisibility {
  /** All of what the call made is hidden. */
  hidden: boolean;
  /** What clicking it does: "Hide Video", "Show Image". */
  title: string;
  /** Its tooltip: "Hide the video", "Show the image". */
  help: string;
}

/** How far a video is: the stages of an image, but for reading a picture. `status` says the same in words. */
export type VideoProgress = Exclude<ImageProgress, { stage: 'encodingImages' }>;

export interface ToolCall {
  id: string;
  /** The tool's own name, as the model calls it. */
  name: string;
  /** The tool in a word or two: "Run", "Read", "Make image". */
  title?: string;
  /** What the call acts on. */
  target: string;
  /** The status in words. */
  status: string;
  state: ToolState;
  kind: ToolKind;
  arguments: { name: string; value: string }[];
  duration?: string;
  output?: string;
  /** The MCP server's name, for a server's tool. */
  server?: string;
  /** Present once `generate_image` has succeeded. */
  images?: ToolImage[];
  /** Present only while an image is being made, from when the model starts writing its prompt. */
  imageProgress?: ImageProgress;
  /** Present once `generate_video` has succeeded. */
  videos?: ToolVideo[];
  /** Present only while a video is being made, from when the model starts writing its prompt. */
  videoProgress?: VideoProgress;
  /** Present when the call made a picture or a video: the eye on its header. */
  visibility?: MediaVisibility;
  /** The prompt, while this call waits for an answer. */
  permission?: PermissionRequest;
}

export interface Message {
  id: string;
  role: 'user' | 'assistant' | 'tool' | 'system';
  text: string;
  thinking: string;
  status: string;
  streaming: boolean;
  showsThinking: boolean;
  canCopy: boolean;
  canEdit: boolean;
  canRegenerate: boolean;
  detail: LabelledValue[];
  attachments: AttachmentChip[];
  calls: ToolCall[];
  stats?: string;
  summary?: string;
  placeholder?: string;
  error?: string;
  speed?: string;
}

export type MemoryFit = 'tight' | 'tooLarge';

export interface MemoryWarning {
  summary: string;
  fit: MemoryFit;
}

export interface ModelRow {
  id: string;
  repoID: string;
  name: string;
  detail: string;
  /** Whether the row can be chosen. */
  available: boolean;
  /** The image model, whole. Never selectable. */
  imageModel: boolean;
  /** The video model, whole. Never selectable. */
  videoModel: boolean;
  /** The row's capsules, in order: "Completion only", "No tools", "Images". */
  badges: string[];
  /** Why the model cannot run this chat, when it cannot. */
  sessionNotice?: string;
  memoryWarning?: MemoryWarning;
  /** The three above joined in one line. The window draws the separate fields. */
  note?: string;
  unavailableReason?: string;
}

export interface ChatRow {
  id: string;
  title: string;
  type: SessionType;
  /** "Working", "Needs permission", "New response": the mark's tooltip. */
  mark?: string;
  markKind?: 'running' | 'needsPermission' | 'unread';
}

export interface ChatGroup {
  title: string;
  chats: ChatRow[];
}

export type ServerState = 'running' | 'failed' | 'starting' | 'off' | 'unchecked';

export interface ServerChoice {
  id: string;
  name: string;
  on: boolean;
  available: boolean;
  detail?: string;
  /** Absent for a server that is no longer configured. */
  state?: ServerState;
}

export interface QueuedMessage {
  id: string;
  text: string;
  note?: string;
}

export interface ContextMeter {
  label: string;
  detail: LabelledValue[];
  notes: string[];
  level: 'normal' | 'warning' | 'critical';
  fraction?: number;
}

export interface TranscriptFooter {
  kind:
    | 'preparing'
    | 'waitingForModel'
    | 'loadingModel'
    | 'startingServers'
    | 'reading'
    | 'error'
    | 'unanswered'
    | 'turn';
  text: string;
  label?: string;
  action?: 'retry' | 'regenerate' | 'continueTurn';
  /** 0 to 1, while a model loads, and while the model reads a prompt once it has said how far it has got. */
  progress?: number;
  /** What the progress bar is called, for assistive technology. */
  progressLabel?: string;
}

export interface NoModels {
  folders: string[];
  disabledNotice?: string;
  exampleCommand: string;
}

export type SessionType = 'chat' | 'agent';

export interface SkillRow {
  /** The skill's name, which is also its identifier. */
  name: string;
  /** The model has read this skill in this chat. */
  used: boolean;
  /** The menu row's second line. */
  detail: string;
}

/** The skills an agent chat's next turn offers. Absent in a plain chat. */
export interface Skills {
  /** "No Skills", "1 Skill", "3 Skills". */
  label: string;
  /** Present only in an agent chat without a working folder. */
  notice?: string;
  rows: SkillRow[];
}

export interface ChangedFile {
  /** Relative to the working folder. Also the identifier. */
  path: string;
  /** The file's own name, and the folder it is in when that is not the working folder itself. */
  name: string;
  folder?: string;
  change: 'created' | 'modified';
  label: string;
  help: string;
}

/** The right-hand pane of an agent chat. Present whether or not the pane is open. */
export interface Inspector {
  changedFiles: ChangedFile[];
  changedEmpty: string;
  changedNote: string;
}

export type GenerationSettingID =
  | 'maxTokens'
  | 'temperature'
  | 'topP'
  | 'repetitionPenalty'
  | 'contextWindow'
  | 'seed';

export interface GenerationSetting {
  id: GenerationSettingID;
  title: string;
  /** The value in effect, in words. */
  valueLabel: string;
  /** Where that value comes from. */
  sourceLabel: string;
  /** This chat sets it. */
  overridden: boolean;
  help: string;
  control: 'slider' | 'optionalSlider' | 'optionalInteger' | 'optionalSeed';
  /** The control's value. A seed is a decimal string: it is 64 bits wide. */
  value: number | string;
  min?: number;
  max?: number;
  step?: number;
  /** For the optional controls: whether the setting has a value. */
  on?: boolean;
  canTurnOn?: boolean;
  unit?: string;
}

export interface SystemPrompt {
  /** This chat's own prompt. Empty inherits. */
  text: string;
  /** The inherited prompt, shown dimmed in the empty field. */
  placeholder: string;
  /** "No system prompt" is ticked for this chat. */
  off: boolean;
  canTurnOff: boolean;
  offLabel: string;
  overridden: boolean;
  status: string;
}

/** This chat's own system prompt and generation settings: what the toolbar's popover shows. */
export interface ChatSettings {
  systemPrompt: SystemPrompt;
  settings: GenerationSetting[];
  canResetAll: boolean;
}

/** Why an agent chat is or is not offered `generate_image`. Nothing on screen reads it directly. */
export interface ImageTool {
  supported: boolean;
  enabled: boolean;
  installed: boolean;
  /** The next turn of this chat is offered the tool. */
  offered: boolean;
  model?: string;
}

/** Why an agent chat is or is not offered `generate_video`, in the same terms. Nothing on screen reads it directly. */
export type VideoTool = ImageTool;

export interface MemoryPrompt {
  title: string;
  message: string;
  confirm: string;
  cancel: string;
  fit: MemoryFit;
}

/**
 * Copy Trace in a saved chat's window (docs/spec/trace-export.md). The page never sees a
 * trace: it sends a chat's id and is told how it went.
 */
export interface TraceState {
  /** A trace is being made: the trace items are off. */
  busy: boolean;
  /** How the last copy went, until it is dismissed. */
  notice?: { tone: 'info' | 'warning' | 'error'; text: string };
}

export interface Snapshot {
  chatID: string;
  title: string;
  anonymous: boolean;
  /** Absent in an anonymous window, which has no trace. */
  trace?: TraceState;
  version: string;
  appearance: 'system' | 'light' | 'dark';
  loaded: boolean;
  busy: boolean;
  draft: string;
  canSend: boolean;
  canQueue: boolean;
  canAttach: boolean;
  composerPrompt: string;
  offersFolderChoice: boolean;
  modelTitle: string;
  pickerOpen: boolean;
  refreshingModels: boolean;
  models: ModelRow[];
  groups: ChatGroup[];
  messages: Message[];
  sessionType: SessionType;
  /** The session types, in the order they are offered. */
  sessionTypes: { type: SessionType; label: string; explanation: string }[];
  sessionHelp?: string;
  /** Which start page to show. Absent when the transcript is shown. */
  emptyState?: 'noModels' | 'freshChat';
  rendersHTML: boolean;
  hasChatSettings: boolean;
  canChooseFolder: boolean;
  explanation: string;
  /** The chat's tool session has a folder it can use. */
  hasWorkingFolder: boolean;
  /** The working folder with the home folder as `~`, and its last component. */
  folder?: string;
  folderName?: string;
  servers: ServerChoice[];
  inspectorOpen: boolean;
  /** Present only in an agent chat, open or not. */
  inspector?: Inspector;
  /** Present only in an agent chat. */
  skills?: Skills;
  imageTool: ImageTool;
  videoTool: VideoTool;
  chatSettingsOpen: boolean;
  /** Present only while the settings panel is open. */
  chatSettings?: ChatSettings;
  serversLabel?: string;
  hasFailedServer: boolean;
  permissionMode: 'ask' | 'alwaysAllow';
  permissionLabel: string;
  permissionHelp?: string;
  serverProblems: { id: string; text: string }[];
  queue: QueuedMessage[];
  queuePaused: boolean;
  queueTitle: string;
  attachments: AttachmentChip[];
  attachmentReading: boolean;
  editDraft: string;
  editAttachments: AttachmentChip[];
  editAttachmentReading: boolean;
  canCommitEdit: boolean;
  regenerateHelp: string;
  transcriptRevision?: number;
  notice?: string;
  storageError?: string;
  toolError?: string;
  selectedModel?: string;
  loadingProgress?: number;
  sidebarEmpty?: string;
  sidebarError?: string;
  noModels?: NoModels;
  attachmentNotice?: string;
  editAttachmentNotice?: string;
  editNotice?: string;
  editingID?: string;
  contextMarker?: string;
  memory?: MemoryPrompt;
  rerunConfirm?: string;
  rerunTitle?: string;
  alwaysConfirm?: string;
  alwaysTitle?: string;
  footer?: TranscriptFooter;
  context?: ContextMeter;
}

/** What `snapshot` answers when asked for the rows changed since a revision. */
export type SnapshotReply = Omit<Snapshot, 'messages'> & {
  messages?: Message[];
  messagePatch?: { rows: Message[]; order?: string[] };
};

// The shared Markdown parser's output, as every window draws it.
export type { Block, CodeBlock, CodeToken, Run, TableCell } from '@/lib/markdown';
