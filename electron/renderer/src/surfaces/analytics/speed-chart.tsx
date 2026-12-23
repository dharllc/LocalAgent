import {
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  type KeyboardEvent,
  type RefObject,
} from 'react';
import { createPortal } from 'react-dom';
import {
  CartesianGrid,
  ComposedChart,
  Line,
  Scatter,
  XAxis,
  YAxis,
  ZIndexLayer,
  useChartWidth,
  usePlotArea,
  useXAxisInverseScale,
  useXAxisScale,
  useYAxisScale,
} from 'recharts';
import { Card } from '@/components/ui/card';
import { ChartContainer, ChartTooltipFrame, type ChartConfig } from '@/components/ui/chart';
import { useReducedMotion, useWidth } from './hooks';
import { nearest, timeAxis } from './time-axis';
import type { SpeedOverTime, SpeedPoint, VersionChange } from './types';

// One measure, so one colour and no legend: the section's title says what is drawn.
const config = { speed: { label: 'tok/s', color: 'var(--chart-1)' } } satisfies ChartConfig;
// Room above the plot for the unit, the version labels and the highlighted response.
const margin = { top: 32, right: 16, bottom: 6, left: 4 };
const fromZero: [number, 'auto'] = [0, 'auto'];
const inset = { left: 12, right: 12 };
const baseline = { stroke: 'var(--chart-axis)' };

// Which response is highlighted. It is kept beside the chart, not in it: the pointer
// moves it many times a second, and only the highlight is drawn again, never the
// thousand dots under it.
function createPick() {
  let id: string | undefined;
  const listeners = new Set<() => void>();
  return {
    get: () => id,
    set(next: string | undefined) {
      if (next === id) return;
      id = next;
      for (const listener of [...listeners]) listener();
    },
    subscribe(listener: () => void) {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
  };
}
type Pick = ReturnType<typeof createPick>;

function usePicked(pick: Pick, points: SpeedPoint[]): SpeedPoint | undefined {
  const id = useSyncExternalStore(pick.subscribe, pick.get);
  return id === undefined ? undefined : points.find((point) => point.id === id);
}

function Dot({ cx, cy }: { cx?: number; cy?: number }) {
  if (cx == null || cy == null) return null;
  return <circle data-testid="speed-point" cx={cx} cy={cy} r={3.5} className="fill-(--color-speed)" fillOpacity={0.45} />;
}

function AxisUnit() {
  const plot = usePlotArea();
  if (!plot) return null;
  return (
    <text x={plot.x - 6} y={plot.y - 12} textAnchor="end" className="fill-muted-foreground">
      tok/s
    </text>
  );
}

// A dashed rule where the app's version changed, named at its top. Rules can fall close
// together; a name is drawn only where it has room, and every rule keeps its title.
function VersionRules({ changes }: { changes: VersionChange[] }) {
  const plot = usePlotArea();
  const x = useXAxisScale();
  if (!plot || !x) return null;
  const room = 72;
  let named = -Infinity;
  return (
    <ZIndexLayer zIndex={50}>
      <g data-testid="speed-versions">
        {changes.map((change) => {
          const at = x(change.time);
          if (at === undefined) return null;
          const name = 'App ' + change.appVersion;
          const shows = at - named >= room;
          if (shows) named = at;
          const atEnd = at > plot.x + plot.width - room;
          return (
            <g key={change.time + ' ' + change.appVersion} data-testid="speed-version">
              <title>{name}</title>
              <line
                x1={at}
                x2={at}
                y1={plot.y - 16}
                y2={plot.y + plot.height}
                className="stroke-muted-foreground"
                strokeDasharray="3 3"
              />
              {shows ? (
                <text
                  x={atEnd ? at - 5 : at + 5}
                  y={plot.y - 7}
                  textAnchor={atEnd ? 'end' : 'start'}
                  className="fill-muted-foreground"
                >
                  {name}
                </text>
              ) : null}
            </g>
          );
        })}
      </g>
    </ZIndexLayer>
  );
}

// What the chart says about the response under the pointer, in the app's own words,
// kept inside the chart however near an edge the response is.
function PointDetail({ at, host, children }: { at: number; host: HTMLElement; children: string }) {
  const width = useChartWidth() ?? 0;
  const box = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const node = box.current;
    if (!node) return;
    const half = node.offsetWidth / 2;
    const left = Math.max(half + 4, Math.min(at, width - half - 4));
    node.style.left = left + 'px';
  });
  return createPortal(
    <ChartTooltipFrame
      ref={box}
      data-testid="speed-tooltip"
      className="pointer-events-none absolute top-1 z-10 w-max max-w-[calc(100%-8px)] min-w-0 -translate-x-1/2 tabular-nums"
      style={{ left: at }}
    >
      {children}
    </ChartTooltipFrame>,
    host
  );
}

// The pointer picks the response nearest to it along the time axis: nobody has to
// land on a 7px dot. The picked response gets a rule, a full-strength dot and its detail.
function Highlight({
  points,
  pick,
  host,
}: {
  points: SpeedPoint[];
  pick: Pick;
  host: RefObject<HTMLDivElement | null>;
}) {
  const active = usePicked(pick, points);
  const plot = usePlotArea();
  const x = useXAxisScale();
  const y = useYAxisScale();
  const timeAt = useXAxisInverseScale();
  if (!plot || !x || !y || !timeAt) return null;
  const cx = active ? x(active.time) : undefined;
  const cy = active ? y(active.tokensPerSecond) : undefined;
  return (
    <ZIndexLayer zIndex={1300}>
      <g>
        {active && cx !== undefined && cy !== undefined ? (
          <>
            <line
              data-testid="speed-rule"
              x1={cx}
              x2={cx}
              y1={plot.y}
              y2={plot.y + plot.height}
              className="stroke-chart-axis"
            />
            <circle
              data-testid="speed-highlight"
              data-id={active.id}
              cx={cx}
              cy={cy}
              r={5}
              className="fill-(--color-speed) stroke-card"
              strokeWidth={2}
            />
            {host.current ? (
              <PointDetail at={cx} host={host.current}>
                {active.detail}
              </PointDetail>
            ) : null}
          </>
        ) : null}
        <rect
          data-testid="speed-hover"
          x={plot.x}
          y={plot.y}
          width={plot.width}
          height={plot.height}
          fill="transparent"
          onPointerMove={(event) => {
            const left = event.currentTarget.ownerSVGElement?.getBoundingClientRect().left ?? 0;
            const index = nearest(points, Number(timeAt(event.clientX - left)));
            pick.set(index === undefined ? undefined : points[index].id);
          }}
          onPointerLeave={() => pick.set(undefined)}
        />
      </g>
    </ZIndexLayer>
  );
}

// Read out as the highlighted response changes.
function Announcement({ points, pick }: { points: SpeedPoint[]; pick: Pick }) {
  return (
    <p data-testid="speed-announcement" aria-live="polite" className="sr-only">
      {usePicked(pick, points)?.detail}
    </p>
  );
}

/** The speed of each response of one model, with the rolling median drawn through them. */
export function SpeedChart({ speed }: { speed: SpeedOverTime }) {
  const { points, trend, versionChanges } = speed;
  const frame = useRef<HTMLDivElement>(null);
  const width = useWidth(frame, 640);
  const reducedMotion = useReducedMotion();
  const [pick] = useState(createPick);

  const axis = useMemo(() => {
    const times = [...points, ...trend, ...versionChanges].map((item) => item.time);
    // About one label for every 80px of plot.
    return timeAxis(Math.min(...times), Math.max(...times), (width - 64) / 80);
  }, [points, trend, versionChanges, width]);

  if (!points.length) {
    return (
      <Card
        data-testid="speed-empty"
        className="h-60 items-center justify-center text-center text-sm text-muted-foreground"
      >
        No response long enough to chart.
      </Card>
    );
  }

  // The same walk the pointer makes, for the keyboard: one response at a time.
  const onKeyDown = (event: KeyboardEvent) => {
    const picked = pick.get();
    const activeIndex = picked === undefined ? -1 : points.findIndex((point) => point.id === picked);
    const last = points.length - 1;
    const next =
      event.key === 'ArrowRight'
        ? Math.min(last, activeIndex + 1)
        : event.key === 'ArrowLeft'
          ? activeIndex < 0
            ? last
            : Math.max(0, activeIndex - 1)
          : event.key === 'Home'
            ? 0
            : event.key === 'End'
              ? last
              : undefined;
    if (event.key === 'Escape') pick.set(undefined);
    if (next === undefined) return;
    event.preventDefault();
    pick.set(points[next].id);
  };

  const count = points.length === 1 ? '1 response' : points.length + ' responses';
  return (
    <Card className="relative p-0">
      <ChartContainer
        ref={frame}
        config={config}
        data-testid="speed-chart"
        role="group"
        aria-roledescription="chart"
        aria-label={
          'Speed over time' +
          (speed.model ? ' of ' + speed.model.name : '') +
          ', ' +
          count +
          '. The arrow keys read one response at a time.'
        }
        tabIndex={0}
        className="relative aspect-auto h-60 w-full rounded-lg"
        onKeyDown={onKeyDown}
        onBlur={() => pick.set(undefined)}
      >
        <ComposedChart data={points} margin={margin} accessibilityLayer={false}>
          <CartesianGrid vertical={false} />
          <XAxis
            dataKey="time"
            type="number"
            domain={axis.domain}
            ticks={axis.ticks}
            tickFormatter={axis.format}
            tickLine={false}
            axisLine={baseline}
            tickMargin={8}
            minTickGap={16}
            padding={inset}
          />
          <YAxis
            dataKey="tokensPerSecond"
            type="number"
            domain={fromZero}
            width={44}
            tickCount={5}
            tickLine={false}
            axisLine={false}
            tickMargin={6}
          />
          <AxisUnit />
          <VersionRules changes={versionChanges} />
          <Scatter dataKey="tokensPerSecond" shape={Dot} isAnimationActive={false} />
          <Line
            data={trend}
            dataKey="tokensPerSecond"
            type="monotone"
            stroke="var(--color-speed)"
            strokeWidth={2}
            strokeLinecap="round"
            strokeLinejoin="round"
            dot={false}
            activeDot={false}
            isAnimationActive={!reducedMotion}
            animationDuration={300}
          />
          <Highlight points={points} pick={pick} host={frame} />
        </ComposedChart>
      </ChartContainer>
      <Announcement points={points} pick={pick} />
    </Card>
  );
}
