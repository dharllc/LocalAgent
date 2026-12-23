// The time axis of the speed chart: where its ticks fall and what they say.
//
// This is the one place the window formats anything, and it is the axis, not a
// measurement: a response's own time is in its `detail`, as the app wrote it.

const minute = 60_000;
const hour = 60 * minute;
const day = 24 * hour;

type Step =
  | { unit: 'time'; size: number }
  | { unit: 'day'; count: number }
  | { unit: 'month'; count: number }
  | { unit: 'year'; count: number };

// From fine to coarse. The first one that needs no more ticks than there is room for is used.
const steps: Step[] = [
  ...[minute, 5 * minute, 15 * minute, 30 * minute, hour, 3 * hour, 6 * hour, 12 * hour].map(
    (size): Step => ({ unit: 'time', size })
  ),
  ...[1, 2, 7, 14].map((count): Step => ({ unit: 'day', count })),
  ...[1, 3, 6].map((count): Step => ({ unit: 'month', count })),
  ...[1, 2, 5, 10, 25, 100].map((count): Step => ({ unit: 'year', count })),
];

const length = (step: Step) =>
  step.unit === 'time'
    ? step.size
    : step.count * (step.unit === 'day' ? day : step.unit === 'month' ? 30.44 * day : 365.25 * day);

// Ticks on round moments of the reader's own clock and calendar: the hour, midnight,
// the first of a month.
function ticksOf(step: Step, start: number, end: number): number[] {
  const first = new Date(start);
  const ticks: number[] = [];
  const at = (index: number) => {
    const [year, month, date] = [first.getFullYear(), first.getMonth(), first.getDate()];
    if (step.unit === 'time') return new Date(year, month, date).getTime() + index * step.size;
    if (step.unit === 'day') return new Date(year, month, date + index * step.count).getTime();
    if (step.unit === 'month')
      return new Date(year, Math.floor(month / step.count) * step.count + index * step.count, 1).getTime();
    return new Date(Math.floor(year / step.count) * step.count + index * step.count, 0, 1).getTime();
  };
  for (let index = 0; ticks.length < 64; index++) {
    const time = at(index);
    if (time > end) break;
    if (time >= start) ticks.push(time);
  }
  return ticks;
}

export interface TimeAxis {
  domain: [number, number];
  ticks: number[];
  format: (time: number) => string;
}

/** An axis from `start` to `end` (milliseconds since 1970) with room for about `count` labels. */
export function timeAxis(start: number, end: number, count: number, locale?: string): TimeAxis {
  const text = (options: Intl.DateTimeFormatOptions) => {
    const formatter = new Intl.DateTimeFormat(locale, options);
    return (time: number) => formatter.format(time);
  };
  const clock = text({ hour: 'numeric', minute: '2-digit' });
  const date = text({ month: 'short', day: 'numeric' });
  if (!(end > start)) {
    // One moment: a single response, or several at the same instant.
    const moment = text({ month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });
    return { domain: [start - hour, start + hour], ticks: [start], format: moment };
  }
  const room = Math.max(2, Math.floor(count));
  const step = steps.find((candidate) => (end - start) / length(candidate) <= room) ?? (steps.at(-1) as Step);
  const ticks = ticksOf(step, start, end);
  const midnight = (time: number) => {
    const moment = new Date(time);
    return moment.getHours() === 0 && moment.getMinutes() === 0;
  };
  const month = text({ month: 'short' });
  const year = text({ year: 'numeric' });
  const format =
    step.unit === 'time'
      ? // Within a day the hour; where a day begins, the day.
        (time: number) => (midnight(time) ? date(time) : clock(time))
      : step.unit === 'day'
        ? date
        : step.unit === 'month'
          ? // Where a year begins, the year.
            (time: number) => (new Date(time).getMonth() === 0 ? year(time) : month(time))
          : year;
  return { domain: [start, end], ticks, format };
}

/** The index of the entry whose time is nearest, in a list that is in time order. */
export function nearest(points: readonly { time: number }[], time: number): number | undefined {
  if (!points.length) return undefined;
  let low = 0;
  let high = points.length - 1;
  while (high - low > 1) {
    const middle = (low + high) >> 1;
    if (points[middle].time < time) low = middle;
    else high = middle;
  }
  return Math.abs(points[low].time - time) <= Math.abs(points[high].time - time) ? low : high;
}
