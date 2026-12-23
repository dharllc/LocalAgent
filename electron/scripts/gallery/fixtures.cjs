'use strict';

// Building blocks for gallery fixtures. A fixture is a chat snapshot, the object
// electron/Bridge/ChatSnapshot.swift sends a window; `chat({ ... })` fills in every
// field so a scenario names only what it is about.

let sequence = 0;
const id = (prefix = 'id') => prefix + '-' + String(++sequence).padStart(4, '0');

/** A row of the model picker. Pass only what is particular to the model. */
const model = (row) => ({ available: !row.unavailableReason, imageModel: false, videoModel: false, badges: [], ...row });

const models = [
  model({
    id: 'm-qwen',
    repoID: 'mlx-community/Qwen3.6-35B-A3B-4bit',
    name: 'Qwen3.6 35B A3B',
    detail: '4-bit · 19.7 GB',
  }),
  model({
    id: 'm-inkling',
    repoID: 'local/Inkling-2-Mini-8bit',
    name: 'Inkling 2 Mini',
    detail: '8-bit · 4.1 GB',
    badges: ['Images'],
    note: 'Images',
  }),
  model({
    id: 'm-gemma',
    repoID: 'mlx-community/gemma-4-12b-it-4bit',
    name: 'Gemma 4 12B',
    detail: '4-bit · 7.4 GB',
  }),
  model({
    id: 'm-big',
    repoID: 'mlx-community/Llama-4-90B-8bit',
    name: 'Llama 4 90B',
    detail: '8-bit · 96 GB',
    memoryWarning: { fit: 'tooLarge', summary: 'Needs about 96 GB. This Mac has 64 GB.' },
    note: 'Needs about 96 GB. This Mac has 64 GB.',
  }),
  model({
    id: 'm-gguf',
    repoID: 'someone/old-model-GGUF',
    name: 'old-model-GGUF',
    detail: '4.2 GB',
    unavailableReason: 'Not an MLX model. LocalAgent runs MLX models only.',
  }),
];

const groups = [
  {
    title: 'Today',
    chats: [
      { id: 'c-1', title: 'Averaging sensor readings in Swift', type: 'chat' },
      { id: 'c-2', title: 'Refactor the importer', type: 'agent', mark: 'Working', markKind: 'running' },
      { id: 'c-3', title: 'Release notes for 0.8', type: 'agent', mark: 'Needs permission', markKind: 'needsPermission' },
      { id: 'c-4', title: 'A haiku about memory pressure', type: 'chat', mark: 'New response', markKind: 'unread' },
    ],
  },
  {
    title: 'Yesterday',
    chats: [
      { id: 'c-5', title: 'Why is my Metal shader slow on the first frame?', type: 'chat' },
      { id: 'c-6', title: 'Tidy up the docs folder', type: 'agent' },
    ],
  },
  {
    title: 'Previous 7 Days',
    chats: [
      { id: 'c-7', title: 'Explain actor reentrancy with an example', type: 'chat' },
      { id: 'c-8', title: 'Trip packing list', type: 'chat' },
      { id: 'c-9', title: 'SQLite migration plan', type: 'agent' },
    ],
  },
];

const servers = [
  { id: 's-1', name: 'filesystem', on: true, available: true, detail: '11 tools, about 2,300 tokens', state: 'running' },
  { id: 's-2', name: 'github', on: false, available: true, detail: 'Starting…', state: 'starting' },
  { id: 's-3', name: 'old-notes', on: true, available: false, detail: 'Removed from Settings' },
];

// What the context meter says, as `ContextMeter` in Swift words it (docs/spec/ui.md,
// "Context meter").
const meterNotes = {
  counted:
    "The last prompt and response were counted by the model. The prompt's count includes the system prompt and any tool definitions.",
  uncounted: 'Nothing here has been counted by the model yet, so the total is an estimate.',
  nextPrompt:
    'The model counted the prompt the next message would be sent with: the system prompt, any tool definitions, the conversation and what is in the composer.',
  estimate: 'Estimates take one token for every four bytes of text.',
  counting: 'When typing pauses, the model counts the next prompt, if it is in memory and nothing else is using it.',
  limit: 'When a conversation outgrows the window, its oldest messages are left out of what the model is sent.',
};

/**
 * The context meter of a snapshot. By default, after a counted response with something
 * typed since and not counted yet: an estimate. With `next`, once the model has counted
 * the next prompt: exact. A meter with nothing in use is an empty chat's.
 */
function meter(used, of, level = 'normal', { next = false } = {}) {
  const count = (value) => value.toLocaleString('en-US');
  const tokens = (value) => count(value) + ' tokens';
  const limit = level === 'normal' ? [] : [meterNotes.limit];
  if (used === 0 || next) {
    return {
      label: count(used) + ' of ' + count(of),
      level,
      fraction: used / of,
      detail: [
        ...(used === 0 ? [] : [{ label: 'Next prompt', value: tokens(used) }]),
        { label: 'In use', value: tokens(used) },
        { label: 'Context window', value: tokens(of) },
        { label: 'Left', value: tokens(of - used) },
      ],
      notes: [used === 0 ? meterNotes.uncounted : meterNotes.nextPrompt, ...limit],
    };
  }
  const prompt = Math.round(used * 0.8);
  const composer = Math.round(used * 0.05);
  return {
    label: 'about ' + count(used) + ' of ' + count(of),
    level,
    fraction: used / of,
    detail: [
      { label: 'Last prompt', value: tokens(prompt) },
      { label: 'From the prompt cache', value: tokens(Math.round(used * 0.7)) },
      { label: 'Last response', value: tokens(used - prompt - composer) },
      { label: 'In the composer', value: 'about ' + tokens(composer) },
      { label: 'In use', value: 'about ' + tokens(used) },
      { label: 'Context window', value: tokens(of) },
      { label: 'Left', value: 'about ' + tokens(of - used) },
    ],
    notes: [meterNotes.counted, meterNotes.estimate, meterNotes.counting, ...limit],
  };
}

const sessionTypes = [
  { type: 'chat', label: 'Chat', explanation: 'Everything runs on this Mac. Type a message to begin.' },
  {
    type: 'agent',
    label: 'Agent',
    explanation:
      'Agent uses your enabled tools and asks before changes unless you’ve already granted permission.',
  },
];

/** A whole snapshot. Pass only what the scenario is about. */
function chat(overrides = {}) {
  const snapshot = {
    chatID: 'c-1',
    title: 'Averaging sensor readings in Swift',
    anonymous: false,
    version: '0.8.0',
    appearance: 'light',
    loaded: true,
    busy: false,
    draft: '',
    canSend: false,
    canQueue: false,
    canAttach: true,
    composerPrompt: 'Message',
    offersFolderChoice: false,
    modelTitle: 'Qwen3.6 35B A3B',
    pickerOpen: false,
    refreshingModels: false,
    models,
    selectedModel: 'm-qwen',
    groups,
    messages: [],
    sessionType: 'chat',
    sessionTypes,
    sessionHelp: 'Chat',
    rendersHTML: true,
    hasChatSettings: false,
    chatSettingsOpen: false,
    canChooseFolder: true,
    explanation: sessionTypes[0].explanation,
    hasWorkingFolder: false,
    servers: [],
    inspectorOpen: false,
    imageTool: { supported: true, enabled: true, installed: false, offered: false },
    videoTool: { supported: true, enabled: true, installed: false, offered: false },
    serversLabel: 'No Servers',
    hasFailedServer: false,
    permissionMode: 'ask',
    permissionLabel: 'Ask First',
    permissionHelp: 'This chat has no working folder. MCP tools ask unless you granted permission for that tool.',
    regenerateHelp: 'Regenerate',
    serverProblems: [],
    queue: [],
    queuePaused: false,
    queueTitle: '',
    attachments: [],
    attachmentReading: false,
    editDraft: '',
    editAttachments: [],
    editAttachmentReading: false,
    canCommitEdit: false,
    transcriptRevision: 1,
    context: meter(0, 262144),
    // A saved chat's window has Copy Trace; an anonymous one has none.
    ...(overrides.anonymous ? {} : { trace: { busy: false } }),
    ...overrides,
  };
  // The app says which start page a chat with no messages shows.
  if (!('emptyState' in overrides) && !snapshot.messages.length)
    snapshot.emptyState = snapshot.noModels && !snapshot.models.length ? 'noModels' : 'freshChat';
  return snapshot;
}

const skillRows = [
  {
    name: 'release-notes',
    used: true,
    detail: 'Used in this chat · Writes release notes from the commits since the last tag.',
  },
  {
    name: 'swift-style',
    used: false,
    detail: 'The house style for Swift in this repository. Use it before writing or reviewing Swift.',
  },
];

/** The skills an agent chat is offered, as its Tools menu lists them. */
function skills(rows = skillRows, notice) {
  return {
    label: rows.length ? rows.length + (rows.length === 1 ? ' Skill' : ' Skills') : 'No Skills',
    rows,
    ...(notice ? { notice } : {}),
  };
}

/** What the inspector shows: the files the tools changed. */
function inspector(changedFiles = []) {
  return {
    changedFiles: changedFiles.map(([path, change]) => ({
      path,
      name: path.split('/').at(-1),
      ...(path.includes('/') ? { folder: path.slice(0, path.lastIndexOf('/')) } : {}),
      change,
      label: change === 'created' ? 'Created' : 'Modified',
      help: 'Show ' + path + ' in the Finder',
    })),
    changedEmpty: 'No files changed since this chat was opened.',
    changedNote: 'Files written or edited by the tools. What a command changed is not known.',
  };
}

/** An agent chat in a working folder. Pass `folder: undefined` for one that has none. */
function agent(overrides = {}) {
  const folder = 'folder' in overrides ? overrides.folder : '~/Developer/importer';
  const path = folder ? folder.replace(/^~/, '/Users/alex') : undefined;
  const mode = overrides.permissionMode ?? 'ask';
  return chat({
    chatID: 'c-2',
    title: 'Refactor the importer',
    sessionType: 'agent',
    sessionHelp: path ? 'Agent in ' + path : 'Agent',
    hasWorkingFolder: Boolean(folder),
    folderName: folder ? folder.split('/').at(-1) : undefined,
    explanation: sessionTypes[1].explanation,
    servers,
    serversLabel: '2 Servers',
    permissionHelp: folder
      ? mode === 'ask'
        ? 'The model asks before it changes a file or runs a command in this folder.'
        : 'The model changes files and runs commands in this folder without asking.'
      : 'This chat has no working folder. MCP tools ask unless you granted permission for that tool.',
    regenerateHelp: 'Run this turn again from your message. What the tools already did is not undone.',
    skills: folder ? skills() : skills([], 'Skills are offered in a chat that has a working folder.'),
    inspector: inspector(),
    ...overrides,
    folder,
  });
}

function user(text, extra = {}) {
  return {
    id: id('u'),
    role: 'user',
    text,
    thinking: '',
    status: 'complete',
    streaming: false,
    showsThinking: false,
    canCopy: true,
    canEdit: false,
    canRegenerate: false,
    detail: [],
    attachments: [],
    calls: [],
    ...extra,
  };
}

const measurements = [
  { label: 'Speed', value: '48.2 tok/s' },
  { label: 'Time to first token', value: '0.41 s' },
  { label: 'Prompt tokens', value: '1,204' },
  { label: 'From the prompt cache', value: '1,150' },
  { label: 'Output tokens', value: '312' },
  { label: 'Total time', value: '6.9 s' },
  { label: 'Model', value: 'Qwen3.6 35B A3B' },
  { label: 'Context window', value: '262,144' },
];

function assistant(text, extra = {}) {
  return {
    id: id('a'),
    role: 'assistant',
    text,
    thinking: '',
    status: 'complete',
    streaming: false,
    showsThinking: false,
    canCopy: true,
    canEdit: false,
    canRegenerate: false,
    detail: measurements,
    attachments: [],
    calls: [],
    stats: '48.2 tok/s · 0.4 s to first token · 312 tokens',
    ...extra,
  };
}

const toolKinds = [
  'list_files',
  'read_file',
  'search',
  'write_file',
  'edit_file',
  'run_command',
  'use_skill',
  'save_skill',
  'remove_skill',
  'generate_image',
  'generate_video',
];
const toolStates = {
  Writing: 'writing',
  'Writing the prompt': 'writing',
  Done: 'succeeded',
  Error: 'failed',
  Denied: 'denied',
  Stopped: 'stopped',
  Waiting: 'waiting',
  'Needs permission': 'awaitingPermission',
  'No result': 'unanswered',
};

// What a row calls each tool, as `ToolCallViewModel.title` in Swift words it.
const toolTitles = {
  list_files: 'List',
  read_file: 'Read',
  search: 'Search',
  write_file: 'Write',
  edit_file: 'Edit',
  run_command: 'Run',
  use_skill: 'Use skill',
  save_skill: 'Save skill',
  remove_skill: 'Remove skill',
  generate_image: 'Make image',
  generate_video: 'Make video',
};

/** A tool call's row. Its kind follows from the tool and its state from the status, unless given. */
function call(name, target, status, extra = {}) {
  return {
    id: id('call'),
    name,
    // A server's tool keeps the name its server gave it.
    title: extra.server ? name : (toolTitles[name] ?? name),
    target,
    status,
    state: toolStates[status] ?? 'running',
    kind: extra.server ? 'server' : toolKinds.includes(name) ? name : 'unknown',
    arguments: [{ name: 'path', value: target }],
    ...(status === 'Done' ? { duration: '0.2 s', output: '' } : {}),
    ...extra,
  };
}

/** What a call asks before it runs. Pass the layout's kind and what is particular to the prompt. */
function permission(kind, extra = {}) {
  return {
    kind,
    title: '',
    subject: '',
    summary: '',
    detail: (extra.lines ?? []).map((line) => line.text).join('\n'),
    explanation: '',
    denyLabel: 'Deny',
    allowOnceLabel: 'Allow Once',
    ...extra,
  };
}

const fileKind = (name) => (/\.pdf$/i.test(name) ? 'pdf' : /\.(png|jpe?g|gif|webp|heic)$/i.test(name) ? 'image' : 'text');
const file = (name, detail, extra = {}) => ({ id: id('file'), name, detail, kind: fileKind(name), ...extra });

// A 16-pixel indigo square: the picture on an image chip.
const thumbnail =
  'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAm0lEQVR4nJXKYQrBAAAG0O98SguthdZCa6G10FpordFaSEpJOQUhhBBCLIQ4jjN87/dDSPiFI18h9omKb1F6SfFnIvmQ5buiBOnUTc1cNfWS08569mTkj0X9AGqbxh7Utgo7ULtS2oLatrkBtR1rDWrXyitQ26suQW3fXoDaTWcOarfdGajdqU9B7a43AbV7/hjU7jdGoPagNfwDCyWjEGLM6AAAAAAASUVORK5CYII=';

module.exports = {
  id,
  chat,
  agent,
  user,
  assistant,
  call,
  permission,
  file,
  meter,
  model,
  skills,
  inspector,
  models,
  groups,
  servers,
  sessionTypes,
  thumbnail,
};
