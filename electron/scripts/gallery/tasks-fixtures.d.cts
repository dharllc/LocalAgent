import type {
  Option,
  Run,
  RunItem,
  TaskForm,
  TaskRow,
  TasksSnapshot,
} from '../../renderer/src/surfaces/tasks/types';

// The unit tests in tests/renderer build their snapshots with the same helpers.
type Overrides = Partial<TasksSnapshot>;
/** A page's own fields can be changed with `detail`. */
type PageOverrides = Omit<Overrides, 'detail'> & { detail?: Partial<NonNullable<TasksSnapshot['detail']>> };

export function none(overrides?: Overrides): TasksSnapshot;
export function several(overrides?: PageOverrides): TasksSnapshot;
export function underWay(overrides?: PageOverrides): TasksSnapshot;
export function paused(overrides?: PageOverrides): TasksSnapshot;
export function unusable(overrides?: Overrides): TasksSnapshot;
export function organizerOff(overrides?: Overrides): TasksSnapshot;
export function organizerWatching(overrides?: Overrides): TasksSnapshot;
export function formBlank(overrides?: Overrides): TasksSnapshot;
export function formWeekly(overrides?: Overrides): TasksSnapshot;
export function formAgentOwnFolder(overrides?: Overrides): TasksSnapshot;
export function formChat(overrides?: Overrides): TasksSnapshot;
export function formHourly(overrides?: Overrides): TasksSnapshot;
export function formCron(overrides?: Overrides): TasksSnapshot;
export function formCronProblem(overrides?: Overrides): TasksSnapshot;
export function ownFolder(overrides?: PageOverrides): TasksSnapshot;
export function chatTask(overrides?: PageOverrides): TasksSnapshot;
export function organizerSettings(
  overrides?: Omit<Overrides, 'organizer'> & { organizer?: Partial<NonNullable<TasksSnapshot['organizer']>> }
): TasksSnapshot;
export function long(overrides?: PageOverrides): TasksSnapshot;
export function longForm(overrides?: PageOverrides): TasksSnapshot;
export function form(overrides?: Partial<TaskForm>): TaskForm;
export function snapshot(overrides?: Overrides): TasksSnapshot;
export function chat(id: string, overrides?: Partial<Run>): Run;
export function shot(id: string, overrides?: Partial<Run>): Run;
export const rows: Record<'briefing' | 'organizer' | 'sweep' | 'broken', TaskRow>;
export const chatRuns: Run[];
export const shotRuns: Run[];
export const items: Record<'organized' | 'review' | 'left' | 'planned' | 'failed', RunItem>;
export const models: Option[];
