import { cn } from 'cn';
import { ArrowDownIcon, ArrowUpIcon } from 'lucide-react';
import { Hint } from '@/components/hint';
import { MiddleTruncate } from '@/components/middle-truncate';
import { Card } from '@/components/ui/card';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { useAnalyticsStore } from './store';
import type { ColumnID, ModelTable, ToolRow } from './types';

// The headings are the window's; every cell under them is the app's own text.
const headings: Record<ColumnID, { title: string; help?: string }> = {
  name: { title: 'Model' },
  generationSpeed: { title: 'Generation' },
  promptSpeed: { title: 'Prompt' },
  timeToFirstToken: { title: 'First Token' },
  imageTimeToFirstToken: {
    title: 'With Images',
    help: 'Median prompt speed and time to first token of responses to prompts with images',
  },
  toolRejectionRate: { title: 'Rejected' },
  responses: { title: 'Responses' },
  outputTokens: { title: 'Tokens' },
  generationTime: { title: 'Time' },
};

const number = 'text-right tabular-nums';

/** A model's generation speed beside the fastest one's: a bar under its name. The number is in its own column. */
function SpeedBar({ value, most, selected }: { value: number | undefined; most: number; selected: boolean }) {
  if (!value || !most) return <span className="block h-[3px]" aria-hidden />;
  return (
    <span
      aria-hidden
      data-testid="models-speed-bar"
      className={cn('block h-[3px] rounded-full', selected ? 'bg-chart-1' : 'bg-chart-1/45')}
      style={{ width: `${(100 * value) / most}%` }}
    />
  );
}

/**
 * One row per model. A heading sorts by its column, and again to turn it round; the
 * order is the app's. A row is the model of the speed chart: clicking it selects it.
 */
export function ModelsTable({ table }: { table: ModelTable }) {
  const store = useAnalyticsStore();
  const most = Math.max(0, ...table.rows.map((row) => row.values.generationSpeed ?? 0));
  return (
    <Card className="overflow-hidden p-0">
      {/* Ten rows show; more scroll under the headings. Never shorter than two. */}
      <Table data-testid="models-table" containerClassName="max-h-[392px] min-h-24">
        <TableHeader>
          <tr>
            {table.columns.map((column) => {
              const leading = table.sort?.column === column;
              const ascending = Boolean(table.sort?.ascending);
              const Arrow = leading && ascending ? ArrowUpIcon : ArrowDownIcon;
              return (
                <TableHead
                  key={column}
                  aria-sort={leading ? (ascending ? 'ascending' : 'descending') : 'none'}
                  className={cn(
                    'px-0.5 first:pl-2.5 last:pr-2.5 @max-[860px]/dashboard:px-0 @max-[860px]/dashboard:first:pl-2.5 @max-[860px]/dashboard:last:pr-2.5',
                    column === 'name' ? 'w-full' : 'text-right'
                  )}
                >
                  <Hint text={headings[column].help} side="top">
                    <button
                      type="button"
                      data-testid="models-sort"
                      data-id={column}
                      data-sorted={leading ? (ascending ? 'ascending' : 'descending') : undefined}
                      className={cn(
                        'group/sort relative inline-flex h-6 items-center gap-1 rounded-sm px-1.5 hover:bg-accent hover:text-accent-foreground',
                        leading && 'text-foreground'
                      )}
                      onClick={() => void store.act('analytics.sort', { column })}
                    >
                      {headings[column].title}
                      <Arrow
                        aria-hidden
                        className={cn(
                          'size-3 shrink-0',
                          // Before a heading of numbers, in the gap between two columns: the
                          // heading still ends where its numbers do, and no column is wider for it.
                          column !== 'name' && 'absolute top-1.5 right-full -mr-1',
                          !leading && 'opacity-0 group-hover/sort:opacity-60'
                        )}
                      />
                    </button>
                  </Hint>
                </TableHead>
              );
            })}
          </tr>
        </TableHeader>
        <TableBody>
          {table.rows.map((row) => (
            <TableRow
              key={row.modelRef}
              data-testid="models-row"
              data-id={row.modelRef}
              data-state={row.selected ? 'selected' : undefined}
              className="group/row hover:bg-muted data-[state=selected]:hover:bg-accent"
              onClick={() => void store.act('analytics.selectModel', { modelRef: row.modelRef })}
            >
              {table.columns.map((column) =>
                column === 'name' ? (
                  // No width of its own: the name takes what the numbers leave, and is cut in the
                  // middle. The selected row is marked at its edge in the colour of its bar.
                  <TableCell
                    key={column}
                    className="w-full max-w-0 min-w-28 pr-0 pl-2 group-data-[state=selected]/row:shadow-[inset_2px_0_0_var(--color-primary)]"
                  >
                    <button
                      type="button"
                      data-testid="models-name"
                      aria-pressed={row.selected}
                      title={row.modelRef}
                      className="flex w-full min-w-0 flex-col rounded-sm px-2 pb-1 text-left leading-6 font-medium"
                    >
                      <MiddleTruncate text={row.cells.name ?? ''} tail={8} className="w-full" />
                      <SpeedBar value={row.values.generationSpeed} most={most} selected={row.selected} />
                    </button>
                  </TableCell>
                ) : (
                  <TableCell
                    key={column}
                    data-testid="models-cell"
                    data-id={column}
                    title={column === 'toolRejectionRate' ? row.toolCallsHelp : undefined}
                    className={cn(number, 'px-2 last:pr-4 @max-[860px]/dashboard:px-1.5 @max-[860px]/dashboard:last:pr-4')}
                  >
                    {row.cells[column]}
                  </TableCell>
                )
              )}
            </TableRow>
          ))}
        </TableBody>
      </Table>
    </Card>
  );
}

const toolColumns: { title: string; text: (row: ToolRow) => string }[] = [
  { title: 'Calls', text: (row) => row.callsText },
  { title: 'Median Time', text: (row) => row.medianText },
  { title: 'Errors', text: (row) => row.errorsText },
  { title: 'Denied', text: (row) => row.deniedText },
  { title: 'Malformed', text: (row) => row.malformedText },
];

/** One row per kind of tool, in the app's order. Nothing to sort or select. */
export function ToolsTable({ rows }: { rows: ToolRow[] }) {
  return (
    <Card className="overflow-hidden p-0">
      <Table data-testid="tools-table" containerClassName="min-h-24">
        <TableHeader>
          <tr>
            <TableHead className="w-full pl-4">Tool</TableHead>
            {toolColumns.map((column) => (
              <TableHead key={column.title} className="text-right last:pr-4">
                {column.title}
              </TableHead>
            ))}
          </tr>
        </TableHeader>
        <TableBody>
          {rows.map((row) => (
            <TableRow key={row.kind} data-testid="tools-row" data-id={row.kind}>
              <TableCell className="w-full max-w-0 min-w-28 truncate pl-4 font-medium">{row.label}</TableCell>
              {toolColumns.map((column) => (
                <TableCell
                  key={column.title}
                  data-testid="tools-cell"
                  data-id={column.title}
                  className={cn(number, 'last:pr-4')}
                >
                  {column.text(row)}
                </TableCell>
              ))}
            </TableRow>
          ))}
        </TableBody>
      </Table>
    </Card>
  );
}
