import { ChevronDownIcon, ShareIcon } from 'lucide-react';
import { useLayoutEffect, useRef } from 'react';
import { Hint } from '@/components/hint';
import { MiddleTruncate } from '@/components/middle-truncate';
import { Button } from '@/components/ui/button';
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu';
import { Input } from '@/components/ui/input';
import { Select, SelectContent, SelectItem, SelectSeparator, SelectTrigger, SelectValue } from '@/components/ui/select';
import { useAnalytics, useAnalyticsStore } from './store';

// A menu's first row means "no filter". The app is told so by leaving the argument out.
// No model reference (repository@revision) and no origin is this.
const all = '*';

// A day as the app keeps it, YYYY-MM-DD. The field belongs to whoever is typing in
// it: what the app holds replaces it only once the field is left.
function DayField({
  label,
  value,
  onChange,
  ...props
}: {
  label: string;
  value: string;
  onChange: (day: string) => void;
  'data-testid': string;
}) {
  const field = useRef<HTMLInputElement>(null);
  const sync = () => {
    const input = field.current;
    if (input && document.activeElement !== input && input.value !== value) input.value = value;
  };
  useLayoutEffect(sync);
  return (
    <Input
      ref={field}
      type="date"
      aria-label={label}
      defaultValue={value}
      className="w-[8.5rem] tabular-nums"
      onChange={(event) => {
        // Half a date is not a day yet.
        if (/^\d{4}-\d{2}-\d{2}$/.test(event.currentTarget.value)) onChange(event.currentTarget.value);
      }}
      onBlur={() => queueMicrotask(sync)}
      {...props}
    />
  );
}

function Filters() {
  const store = useAnalyticsStore();
  const filters = useAnalytics((s) => s.filters);
  const origin = filters.origin;
  return (
    <>
      <Select value={filters.range} onValueChange={(preset) => void store.act('analytics.setRange', { preset })}>
        <Hint around text="Show responses from this period">
          <SelectTrigger aria-label="Date range" data-testid="filter-range">
            <SelectValue />
          </SelectTrigger>
        </Hint>
        <SelectContent data-testid="filter-range-menu">
          {filters.rangeOptions.map((option) => (
            <SelectItem key={option.id} value={option.id} data-testid="filter-range-option" data-id={option.id}>
              {option.label}
            </SelectItem>
          ))}
        </SelectContent>
      </Select>
      {filters.isCustomRange ? (
        <span className="flex items-center gap-2">
          <DayField
            label="From"
            data-testid="filter-from"
            value={filters.customStart}
            onChange={(start) => void store.act('analytics.setCustomRange', { start })}
          />
          <span className="text-muted-foreground">to</span>
          <DayField
            label="To"
            data-testid="filter-to"
            value={filters.customEnd}
            onChange={(end) => void store.act('analytics.setCustomRange', { end })}
          />
        </span>
      ) : null}
      <Select
        value={filters.model ?? all}
        onValueChange={(modelRef) => void store.act('analytics.setModel', modelRef === all ? {} : { modelRef })}
      >
        <Hint around text="Show one model only">
          <SelectTrigger aria-label="Model" data-testid="filter-model" className="max-w-[220px]">
            {/* A model's name loses its middle, as in the table: the end tells two apart. */}
            <SelectValue>
              <MiddleTruncate
                text={filters.modelOptions.find((option) => option.modelRef === filters.model)?.name ?? 'All Models'}
                tail={8}
              />
            </SelectValue>
          </SelectTrigger>
        </Hint>
        <SelectContent data-testid="filter-model-menu" className="max-w-96">
          <SelectItem value={all} data-testid="filter-model-option" data-id="">
            All Models
          </SelectItem>
          {filters.modelOptions.length ? <SelectSeparator /> : null}
          {filters.modelOptions.map((option) => (
            <SelectItem
              key={option.modelRef}
              value={option.modelRef}
              title={option.modelRef}
              data-testid="filter-model-option"
              data-id={option.modelRef}
            >
              {option.name}
            </SelectItem>
          ))}
        </SelectContent>
      </Select>
      {origin ? (
        <Select
          value={origin.value ?? all}
          onValueChange={(value) => void store.act('analytics.setOrigin', value === all ? {} : { origin: value })}
        >
          <Hint around text="Filter responses by where they started">
            <SelectTrigger aria-label="Asked from" data-testid="filter-origin">
              <SelectValue />
            </SelectTrigger>
          </Hint>
          <SelectContent data-testid="filter-origin-menu">
            <SelectItem value={all} data-testid="filter-origin-option" data-id="">
              {origin.allLabel}
            </SelectItem>
            <SelectSeparator />
            {origin.options.map((option) => (
              <SelectItem key={option.id} value={option.id} data-testid="filter-origin-option" data-id={option.id}>
                {option.label}
              </SelectItem>
            ))}
          </SelectContent>
        </Select>
      ) : null}
    </>
  );
}

// An export is the whole table, whatever the filters show. The app reads it, then
// puts up its own save panel; this window is never given a place on disk.
function Export() {
  const store = useAnalyticsStore();
  const state = useAnalytics((s) => s.export);
  const busy = state.preparing || state.saving;
  const disabled = !state.canExport || busy;
  if (state.choices.length < 2) {
    return (
      <Hint around text="Export all response metrics, including zero retention chats, regardless of filters">
        <Button
          variant="outline"
          data-testid="export-button"
          disabled={disabled}
          aria-busy={busy || undefined}
          onClick={() => void store.act('analytics.export', { kind: 'responses' })}
        >
          <ShareIcon />
          Export All Rows (CSV)…
        </Button>
      </Hint>
    );
  }
  return (
    <DropdownMenu>
      <DropdownMenuTrigger asChild>
        <Hint text="Export all response or tool metrics, including zero retention chats, regardless of filters">
          <Button variant="outline" data-testid="export-button" disabled={disabled} aria-busy={busy || undefined}>
            <ShareIcon />
            Export All Rows (CSV)
            <ChevronDownIcon className="size-3.5 text-muted-foreground" aria-hidden />
          </Button>
        </Hint>
      </DropdownMenuTrigger>
      <DropdownMenuContent align="end" data-testid="export-menu" className="min-w-40">
        {state.choices.map((choice) => (
          <DropdownMenuItem
            key={choice.id}
            data-testid="export-choice"
            data-id={choice.id}
            disabled={!choice.enabled}
            onSelect={() => void store.act('analytics.export', { kind: choice.id })}
          >
            {choice.title}
          </DropdownMenuItem>
        ))}
      </DropdownMenuContent>
    </DropdownMenu>
  );
}

/** Across the top: what the dashboard is narrowed to, and what can be done with all of it. */
export function FilterBar() {
  const message = useAnalytics((s) => s.export.message);
  return (
    <header
      data-testid="analytics-bar"
      aria-label="Filters and export"
      className="chrome flex min-h-11 shrink-0 flex-wrap items-center gap-2 border-b px-5 py-2"
    >
      <Filters />
      {/* One group, kept to the right edge of whichever row it lands on when the filters wrap. */}
      <div className="ml-auto flex min-w-0 items-center gap-2">
        {message ? (
          <span
            role="status"
            data-testid="export-message"
            title={message}
            className="max-w-72 min-w-0 truncate text-xs text-muted-foreground"
          >
            {message}
          </span>
        ) : null}
        <Export />
      </div>
    </header>
  );
}
