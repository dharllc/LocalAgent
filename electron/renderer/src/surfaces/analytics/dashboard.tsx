import { cn } from 'cn';
import { ChartLineIcon, ListFilterIcon } from 'lucide-react';
import { useId, type ReactNode } from 'react';
import { EmptyState } from '@/components/empty-state';
import { Hint } from '@/components/hint';
import { MiddleTruncate } from '@/components/middle-truncate';
import { SectionHeading } from '@/components/section-heading';
import { Button } from '@/components/ui/button';
import { Card } from '@/components/ui/card';
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/components/ui/select';
import { SpeedChart } from './speed-chart';
import { useAnalytics, useAnalyticsStore } from './store';
import { ModelsTable, ToolsTable } from './tables';
import type { ResponsesNotice, SpeedOverTime, Tile } from './types';

function Section({
  title,
  subtitle,
  action,
  children,
  ...props
}: {
  title: string;
  subtitle?: string;
  /** A control at the right of the title. */
  action?: ReactNode;
  children: ReactNode;
  'data-testid': string;
}) {
  const id = useId();
  return (
    <section aria-labelledby={id} className="flex min-w-0 flex-col gap-2" {...props}>
      <SectionHeading id={id} title={title} subtitle={subtitle} aside={action} />
      {children}
    </section>
  );
}

// The totals, across the top on one line: four, or six once a response was offered tools.
function Tiles({ tiles }: { tiles: Tile[] }) {
  return (
    <dl
      data-testid="tiles"
      aria-label="Totals"
      className={cn(
        'grid gap-x-6 gap-y-3 px-3',
        tiles.length > 4
          ? 'grid-cols-3 @min-[840px]/dashboard:grid-cols-6'
          : 'grid-cols-2 @min-[560px]/dashboard:grid-cols-4'
      )}
    >
      {tiles.map((tile) => (
        <div key={tile.label} data-testid="tile" data-id={tile.label} className="flex min-w-0 flex-col-reverse">
          <dt className="truncate text-xs text-muted-foreground">{tile.label}</dt>
          <dd data-testid="tile-value" className="truncate text-xl font-semibold tracking-tight tabular-nums select-text">
            {tile.value}
          </dd>
        </div>
      ))}
    </dl>
  );
}

function SpeedModel({ speed }: { speed: SpeedOverTime }) {
  const store = useAnalyticsStore();
  return (
    <Select
      value={speed.model?.modelRef ?? ''}
      onValueChange={(modelRef) => void store.act('analytics.selectModel', { modelRef })}
    >
      {/* Around the trigger: the select's own open state is what the trigger shows. */}
      <Hint around text={speed.model?.modelRef} side="top" align="end">
        <SelectTrigger aria-label="Model" data-testid="speed-model" className="max-w-[280px]">
          <SelectValue>
            <MiddleTruncate text={speed.model?.name ?? ''} tail={8} />
          </SelectValue>
        </SelectTrigger>
      </Hint>
      <SelectContent align="end" data-testid="speed-model-menu" className="max-w-96">
        {speed.modelOptions.map((option) => (
          <SelectItem
            key={option.modelRef}
            value={option.modelRef}
            title={option.modelRef}
            data-testid="speed-model-option"
            data-id={option.modelRef}
          >
            {option.name}
          </SelectItem>
        ))}
      </SelectContent>
    </Select>
  );
}

// Stands where the responses would be when the filters leave only tool calls to show: the
// window's empty state, at the size of a card.
function Notice({ notice }: { notice: ResponsesNotice }) {
  const store = useAnalyticsStore();
  const Icon = notice.systemImage.startsWith('chart') ? ChartLineIcon : ListFilterIcon;
  return (
    <Card data-testid="responses-notice" className="p-0">
      <EmptyState
        size="card"
        icon={Icon}
        title={notice.title}
        description={notice.message}
        actions={
          notice.offersReset ? (
            <Button data-testid="notice-reset" onClick={() => void store.act('analytics.resetFilters')}>
              Show All Responses
            </Button>
          ) : undefined
        }
      />
    </Card>
  );
}

/** Everything the window shows once there is something to show, top to bottom. */
export function Dashboard() {
  const tiles = useAnalytics((s) => s.tiles);
  const table = useAnalytics((s) => s.table);
  const speed = useAnalytics((s) => s.speedOverTime);
  const notes = useAnalytics((s) => s.notes);
  const notice = useAnalytics((s) => s.responsesNotice);
  const tools = useAnalytics((s) => s.tools);
  const showsResponses = useAnalytics((s) => s.showsResponses);
  const showsTools = useAnalytics((s) => s.showsTools);
  return (
    <div className="@container/dashboard">
      <div data-testid="dashboard" className="mx-auto flex max-w-[1480px] flex-col gap-6 p-5">
        {showsResponses ? (
          <>
            {tiles ? <Tiles tiles={tiles} /> : null}
            {table ? (
              <Section title="Models" data-testid="section-models">
                <ModelsTable table={table} />
              </Section>
            ) : null}
            {speed ? (
              <Section
                title="Speed over Time"
                subtitle="Each point is one response. The line is the rolling median."
                action={speed.modelOptions.length ? <SpeedModel speed={speed} /> : undefined}
                data-testid="section-speed"
              >
                <SpeedChart speed={speed} />
              </Section>
            ) : null}
          </>
        ) : null}
        {notice ? <Notice notice={notice} /> : null}
        {showsTools && tools ? (
          <Section title="Tools" subtitle={tools.subtitle} data-testid="section-tools">
            <ToolsTable rows={tools.rows} />
          </Section>
        ) : null}
        {showsResponses && notes?.length ? (
          <p data-testid="analytics-notes" className="text-xs text-muted-foreground select-text">
            {notes.join(' ')}
          </p>
        ) : null}
      </div>
    </div>
  );
}
