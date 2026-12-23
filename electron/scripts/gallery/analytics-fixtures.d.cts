import type {
  AnalyticsSnapshot,
  ModelOption,
  SpeedOverTime,
  ToolRow,
} from '../../renderer/src/surfaces/analytics/types';

// The unit tests in tests/renderer build their snapshots with the same helpers.
type Series = Pick<SpeedOverTime, 'points' | 'trend' | 'versionChanges'>;

export function empty(overrides?: Partial<AnalyticsSnapshot>): AnalyticsSnapshot;
export function dashboard(
  overrides?: Partial<AnalyticsSnapshot>,
  options?: { images?: boolean; toolCalls?: boolean; scheduledTasks?: boolean; selected?: string; speed?: Series }
): AnalyticsSnapshot;
export function toolsOnly(overrides?: Partial<AnalyticsSnapshot>): AnalyticsSnapshot;
export function series(options?: {
  count?: number;
  days?: number;
  speed?: number;
  seed?: number;
  versions?: string[];
}): Series;
export const models: ModelOption[];
export const tools: { subtitle: string; rows: ToolRow[] };
export const now: number;
