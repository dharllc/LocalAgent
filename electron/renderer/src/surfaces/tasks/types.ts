import type { Appearance } from '@/lib/theme';

// What `tasks.snapshot` answers, typed from electron/Bridge/TasksBridge.swift. A value
// that is not there is absent: the bridge never sends null.
//
// Every title, label, status, result and detail is the app's own wording and formatting
// (core/Sources/AppUI/TasksViewModel.swift) and is drawn as given. A task's name and
// instructions are the user's words, and a run of the screenshot organizer says what a
// screenshot showed: all of it is text, never markup.

/** How a state reads at a glance. The words beside it say the rest. */
export type Tone = 'off' | 'ok' | 'warning' | 'error' | 'running';

export interface Option {
  id: string;
  label: string;
}

export interface Fact {
  label: string;
  value: string;
}

/** One task in the list at the side. */
export interface TaskRow {
  id: string;
  name: string;
  /** When it runs, in a few words: "Daily at 9:00 AM". */
  schedule: string;
  tone: Tone;
  /** What the tone means: "Active", "Paused", "Running". For the tooltip and assistive technology. */
  status: string;
}

export interface RunItem {
  /** The file's name before it was organized. */
  source: string;
  tone: Tone;
  result: string;
  details: Fact[];
  /** The file is somewhere the Finder can show. */
  canReveal: boolean;
}

export interface Run {
  id: string;
  title: string;
  /** When, what started it, and how long it took or with which model. */
  detail: string;
  tone: Tone;
  /** The run is a saved chat, which a click opens in a window (`tasks.openRun`). */
  canOpen: boolean;
  /** A run of the screenshot organizer, shown with each of its screenshots. */
  expanded: boolean;
  /** The screenshots of a run of the screenshot organizer. Empty for a run that is a chat. */
  items: RunItem[];
}

/** The page of the selected task. */
export interface TaskDetail {
  id: string;
  /** Instructions sent to a model, or the screenshot organizer's fixed procedure. */
  kind: 'instructions' | 'screenshots';
  name: string;
  /** What it does, in a sentence. The screenshot organizer has one. */
  summary?: string;
  /** Whether it runs by itself: the switch. */
  active: boolean;
  /** False for a task whose file cannot be used. */
  canToggle: boolean;
  status: { tone: Tone; text: string };
  /** How it is set up: schedule, model, what a run is, folder. */
  facts: Fact[];
  /** What the model is told, for a task that is instructions. */
  instructions?: string;
  /** A run is under way. */
  running: boolean;
  canRun: boolean;
  canEdit: boolean;
  /** What deleting it removes, for the question asked first. */
  deleteMessage: string;
  /** What to say where the runs would be, while there are none. */
  noRuns: string;
  /** Newest first. */
  runs: Run[];
}

/** The form a scheduled task is made and edited in, while it is open. */
export interface TaskForm {
  /** "New scheduled task" or "Edit scheduled task". */
  title: string;
  /** "Create" or "Save". */
  submitTitle: string;
  canSubmit: boolean;
  /** What the form still needs, while it cannot be saved. */
  hint?: string;
  name: string;
  namePlaceholder: string;
  instructions: string;
  instructionsPlaceholder: string;
  /** The chosen model's option. */
  model: string;
  /** The default first, then the installed models. */
  models: Option[];
  modelNote?: string;
  /** What a run is: `agent`, with tools, servers and skills, or `chat`, a plain chat. */
  mode: string;
  modes: Option[];
  cadence: string;
  cadences: Option[];
  /** `09:05`, on the 24-hour clock. Present when the cadence takes a time. */
  time?: string;
  /** The chosen day's option. Present when the cadence is weekly. */
  day?: string;
  days: Option[];
  /** The minute of the hour, 0 to 59. Present when the cadence is hourly. */
  minute?: number;
  /** The minutes between runs, 1 to 1440. Present when the cadence is every few minutes. */
  interval?: number;
  /** The five fields of a custom schedule, as typed. Present when the cadence is custom. */
  cron?: string;
  /** The custom schedule's example, shown in its empty field. */
  cronPlaceholder: string;
  /** What the schedule chosen means, in a sentence. */
  scheduleNote: string;
  /** Why the schedule cannot be used, shown in place of the note. */
  scheduleProblem?: string;
  /**
   * The folder an agent works in, as shown: a path with the home folder as `~`, or that
   * it is a folder of the task's own. Absent for a plain chat, which has none.
   */
  folder?: string;
  /** The folder is one the user chose, which can be taken back. */
  canClearFolder: boolean;
  /** What the mode and the folder mean for the run. */
  folderNote: string;
}

/** The screenshot organizer's settings, while their dialog is open. */
export interface OrganizerSettings {
  title: string;
  /** As written, with the home folder as `~`. */
  watchedFolder: string;
  destinationFolder: string;
  /** The chosen model's option. Absent: none is chosen, or the chosen one is gone. */
  model?: string;
  /** The installed models that take images. */
  models: Option[];
  modelNote?: string;
  trigger: string;
  triggers: Option[];
  /** From 0 to 1. */
  minimumConfidence: number;
  confidenceLabel: string;
  uncertain: string;
  uncertainOptions: Option[];
  acceptsAnyImageName: boolean;
  instructions: string;
}

export interface TasksSnapshot {
  surface: 'tasks';
  version: string;
  appearance: Appearance;
  /** The list's heading: "Scheduled tasks". */
  heading: string;
  /** That tasks run while the app is open, in a sentence. */
  whileOpen: string;
  /** What the window says while there is no task. */
  empty: { title: string; detail: string };
  /** Every task, by name. */
  tasks: TaskRow[];
  /**
   * What adding the screenshot organizer is offered under (`tasks.addOrganizer`). Absent
   * once it is in the list, and in a copy of the app without it.
   */
  organizerOffer?: string;
  /** The id of the task whose page is shown. */
  selected?: string;
  detail?: TaskDetail;
  form?: TaskForm;
  organizer?: OrganizerSettings;
  /** Why the last change or run could not be made, until it is dismissed. */
  problem?: string;
  /** The app's folder chooser is up, and for which folder. */
  choosing?: 'watchedFolder' | 'destinationFolder' | 'taskFolder';
}
