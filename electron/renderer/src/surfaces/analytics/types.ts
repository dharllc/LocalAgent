import type { Appearance } from '@/lib/theme';

// What `analytics.snapshot` answers, typed from electron/Bridge/AnalyticsBridge.swift.
// A value that is not there is absent: the bridge never sends null.
//
// Every `…Text`, `cells`, `label`, `value` and `detail` string is the app's own
// formatting and is drawn as given. The numbers beside them only place marks in a chart.

export type RangePreset = 'last24Hours' | 'last7Days' | 'last30Days' | 'allTime' | 'custom';
export type Origin = 'window' | 'scheduled_task' | 'quick_ask';
export type ExportKind = 'responses' | 'toolCalls';
export type DashboardState = 'loading' | 'failed' | 'empty' | 'noMatches' | 'content';

export type ColumnID =
  | 'name'
  | 'generationSpeed'
  | 'promptSpeed'
  | 'timeToFirstToken'
  | 'imageTimeToFirstToken'
  | 'toolRejectionRate'
  | 'responses'
  | 'outputTokens'
  | 'generationTime';

export interface ModelOption {
  /** repository@revision */
  modelRef: string;
  name: string;
}

export interface Filters {
  range: RangePreset;
  rangeOptions: { id: RangePreset; label: string }[];
  isCustomRange: boolean;
  /** YYYY-MM-DD, always present. */
  customStart: string;
  /** YYYY-MM-DD, inclusive. */
  customEnd: string;
  /** Absent: all models. */
  model?: string;
  modelOptions: ModelOption[];
  /** Present for scheduled tasks or historical Quick Ask responses. */
  origin?: {
    /** Absent: all origins. */
    value?: Origin;
    allLabel: string;
    options: { id: Origin; label: string }[];
  };
  isFiltered: boolean;
}

export interface ExportState {
  canExport: boolean;
  /** The table is being read and encoded. */
  preparing: boolean;
  /** The app's save panel is on screen. */
  saving: boolean;
  choices: { id: ExportKind; title: string; enabled: boolean }[];
  message?: string;
}

export interface Tile {
  label: string;
  value: string;
}

export interface ModelRow {
  modelRef: string;
  selected: boolean;
  cells: Partial<Record<ColumnID, string>>;
  values: Partial<Record<string, number>>;
  /** Tooltip of the Rejected cell. */
  toolCallsHelp?: string;
}

export interface ModelTable {
  columns: ColumnID[];
  sort?: { column: ColumnID; ascending: boolean };
  selected?: string;
  rows: ModelRow[];
}

export interface SpeedPoint {
  id: string;
  /** Milliseconds since 1970. */
  time: number;
  tokensPerSecond: number;
  outputTokens: number;
  appVersion: string;
  /** What the chart says about this response. */
  detail: string;
}

export interface TrendPoint {
  time: number;
  tokensPerSecond: number;
}

export interface VersionChange {
  time: number;
  appVersion: string;
}

export interface SpeedOverTime {
  model?: ModelOption;
  modelOptions: ModelOption[];
  points: SpeedPoint[];
  trend: TrendPoint[];
  versionChanges: VersionChange[];
}

export interface ResponsesNotice {
  title: string;
  message: string;
  systemImage: string;
  offersReset: boolean;
}

export interface ToolRow {
  kind: string;
  label: string;
  calls: number;
  callsText: string;
  medianDurationMs?: number;
  medianText: string;
  errors: number;
  errorsText: string;
  denied: number;
  deniedText: string;
  malformed: number;
  malformedText: string;
}

export interface AnalyticsSnapshot {
  surface: 'analytics';
  version: string;
  appearance: Appearance;
  state: DashboardState;
  /** The message for the state "failed". */
  readFailure: string;
  filters: Filters;
  export: ExportState;
  showsResponses: boolean;
  showsTools: boolean;
  // Present only when showsResponses:
  tiles?: Tile[];
  table?: ModelTable;
  speedOverTime?: SpeedOverTime;
  notes?: string[];
  // Present only when there are tool calls to show and no response in view:
  responsesNotice?: ResponsesNotice;
  // Present only when showsTools:
  tools?: { subtitle: string; rows: ToolRow[] };
}
