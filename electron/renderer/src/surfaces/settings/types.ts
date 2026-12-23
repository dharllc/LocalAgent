import type { Appearance } from '@/lib/theme';
import type { Block } from '@/lib/markdown';
import type { SessionType } from '../chat/types';

// The Settings window as electron/Bridge/SettingsSnapshot.swift describes it. A value
// that is not there is absent, never null. Every string a view model owns is in here;
// the few that belong to the layout are written where they are drawn.

export type TabID = 'general' | 'models' | 'agent' | 'servers' | 'skills' | 'privacy';

export interface TabRow {
  id: TabID;
  title: string;
  systemImage: string;
  /** Servers that have failed. */
  badge?: number;
}

export interface General {
  appearance: Appearance;
  appearanceOptions: { id: string; label: string }[];
  defaultSessionType: SessionType;
  sessionTypeOptions: { id: SessionType; label: string }[];
  showMenuBarIcon: boolean;
  showStatsLine: boolean;
  displayThinking: boolean;
  renderHTML: boolean;
}

export interface FolderRow {
  path: string;
  display: string;
}

export interface InstalledModel {
  key: string;
  name: string;
  detail: string;
  alias: string;
  enabled: boolean;
}

export interface Models {
  catalogLoaded: boolean;
  chatModels: InstalledModel[];
  imageModels?: InstalledModel[];
  imageOptions?: { key: string; label: string }[];
  defaultImageKey?: string;
  videoModels?: InstalledModel[];
  videoOptions?: { key: string; label: string }[];
  defaultVideoKey?: string;
  loaded: boolean;
  folders: FolderRow[];
  usesDefaultFolders: boolean;
  /** Minutes; 0 means never. */
  idleUnload: number;
  idleUnloadOptions: { minutes: number; label: string }[];
  /** How many chats may write a response at once. */
  responsesAtOnce: number;
  responsesAtOnceOptions: { count: number; label: string }[];
}

export type SettingID = 'maxTokens' | 'temperature' | 'topP' | 'repetitionPenalty' | 'contextWindow' | 'seed';

export interface SettingRow {
  id: SettingID;
  title: string;
  help: string;
  valueLabel: string;
  sourceLabel: string;
  overridden: boolean;
  control: 'slider' | 'integer' | 'seed';
  /** A number for a slider or an integer. A seed is 64 bits wide, so it is digits. */
  value: number | string;
  min?: number;
  max?: number;
  step?: number;
  optional?: true;
  on?: boolean;
  canTurnOn?: boolean;
}

export interface SystemPrompt {
  text: string;
  placeholder: string;
  status: string;
  overridden: boolean;
  canTurnOff: boolean;
  off: boolean;
  offLabel?: string;
}

export interface Generation {
  /** The model being edited. Absent: the defaults for every model. */
  model?: string;
  choices: { key: string; name: string; customized: boolean; onDisk: boolean }[];
  explanation: string;
  error?: string;
  systemPrompt: SystemPrompt;
  settings: SettingRow[];
  canReset: boolean;
  /** What the model's own files set. Only for a model that is on disk. */
  modelDefaults?: { title: string; value: string }[];
}

export interface ToolRow {
  id: string;
  summary: string;
  note?: string;
  on: boolean;
}

/** A tool that needs a model of its own. `note` says which it uses, or why it is not offered. */
export interface MediaToolRow extends ToolRow {
  note: string;
  /** There is no model for it to use. */
  needsModel?: boolean;
}

export interface Agent {
  tools: ToolRow[];
  imageTool?: MediaToolRow;
  videoTool?: MediaToolRow;
  canResetTools: boolean;
  /** While every tool is off: what that makes of an agent chat. */
  toolsNote?: string;
  folders: FolderRow[];
  foldersEmptyMessage?: string;
  foldersError?: string;
  stepLimit: { value: number; rangeLabel: string; min: number; max: number; canReset: boolean };
}

export type ServerState = 'running' | 'failed' | 'starting' | 'off' | 'unchecked';
export type PermissionMode = 'ask' | 'alwaysAllow';

export interface ServerRow {
  id: string;
  name: string;
  usable: boolean;
  enabled: boolean;
  state: ServerState;
  systemImage: string;
  statusText: string;
  selected: boolean;
  failureReason?: string;
  changeNotice?: string;
  errorOutput?: string;
}

export interface ServerTool {
  name: string;
  title?: string;
  description: string;
  offered: boolean;
  permission: PermissionMode;
}

export interface SelectedServer {
  id: string;
  name: string;
  command: string;
  arguments: string[];
  /** Names only. A value, which may be a secret, is never here. */
  variableNames: string[];
  splitNote?: string;
  testLabel: string;
  canTest: boolean;
  testing: boolean;
  toolsMessage?: string;
  tools: ServerTool[];
  contextCost?: string;
  unlisted: string[];
  unlistedHeading: string;
  statistics?: string;
}

export interface ServerEditor {
  title: string;
  isNew: boolean;
  name: string;
  command: string;
  arguments: { id: string; text: string }[];
  variables: { id: string; name: string; value: string }[];
  message?: string;
}

export interface ImportedServer {
  name: string;
  nameDerived: boolean;
  command: string;
  arguments: string[];
  variableNames: string[];
  remark?: string;
}

export interface ServerImport {
  text: string;
  importing: boolean;
  canAdd: boolean;
  preview: {
    summary: string;
    understood: boolean;
    servers: ImportedServer[];
    skipped: { name: string; message: string }[];
  };
  report?: { summary: string; notes: string[] };
  error?: string;
}

export interface ServerStrings {
  explanation: string;
  emptyMessage: string;
  setupNote: string;
  fileProblemTitle: string;
  fileProblemAdvice: string;
  toolsNote: string;
  secretsNote: string;
  commandExample: string;
  commandNote: string;
  argumentsNote: string;
  importNote: string;
  importExample: string;
}

export interface ServerRemoval {
  id: string;
  name: string;
  title: string;
  message: string;
}

export interface Servers {
  isEmpty: boolean;
  fileProblem?: string;
  filePath?: string;
  notice?: string;
  error?: string;
  rows: ServerRow[];
  selected?: SelectedServer;
  permissionOptions: { id: PermissionMode; label: string }[];
  editor?: ServerEditor;
  import?: ServerImport;
  removal?: ServerRemoval;
  strings: ServerStrings;
}

export interface SkillRow {
  name: string;
  description: string;
  on: boolean;
  problem?: string;
  status: string;
  systemImage: string;
  selected: boolean;
}

export interface SelectedSkill {
  name: string;
  usable: boolean;
  /** The instructions, as the chat's Markdown is presented. */
  blocks?: Block[];
  /** The file as it is, when it cannot be used as a skill. */
  text?: string;
  /** The skill's other files, one to a line. */
  files?: string;
}

export interface SkillEditor {
  /** New each time the editor opens. */
  id: string;
  title: string;
  text: string;
  editing?: string;
  error?: string;
}

export interface Skills {
  isEmpty: boolean;
  rows: SkillRow[];
  statusMessage?: string;
  costNote?: string;
  folderPath?: string;
  agentSavesSkills: boolean;
  selected?: SelectedSkill;
  editor?: SkillEditor;
  replacement?: { name: string; message: string };
  removal?: { name: string };
  strings: {
    emptyMessage: string;
    setupNote: string;
    footer: string;
    agentNote: string;
    agentToggleTitle: string;
    agentToggleNote: string;
  };
}

export interface PrivacyAction {
  id: 'deleteAllChats' | 'deleteAllAnalytics' | 'deleteEverything';
  buttonTitle: string;
  explanation: string;
}

export interface Privacy {
  actions: PrivacyAction[];
  deleting: boolean;
  statusMessage?: string;
  confirmation?: { action: string; title: string; message: string; confirmLabel: string };
}

export interface SettingsSnapshot {
  surface: 'settings';
  version: string;
  appearance: Appearance;
  selectedTab: TabID;
  tabs: TabRow[];
  /** A folder chooser the app opened is on screen. */
  choosing?: 'modelFolder' | 'skillFolder';
  general: General;
  models: Models;
  generation: Generation;
  agent: Agent;
  servers: Servers;
  /** Only in a copy of the app that has skills. */
  skills?: Skills;
  privacy: Privacy;
}
