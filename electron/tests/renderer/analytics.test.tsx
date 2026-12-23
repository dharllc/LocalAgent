import { act, fireEvent, render, screen, within } from '@testing-library/react';
import { setNonce } from 'get-nonce';
import { afterEach, beforeEach, expect, test, vi } from 'vitest';
import type { Bridge } from '@/lib/bridge';
import { App } from '@/surfaces/analytics/app';
import { createAnalyticsStore, share } from '@/surfaces/analytics/store';
import { nearest, timeAxis } from '@/surfaces/analytics/time-axis';
import type { AnalyticsSnapshot, ColumnID } from '@/surfaces/analytics/types';
import { dashboard, empty, models, series, toolsOnly } from '../../scripts/gallery/analytics-fixtures.cjs';
import { root, settle } from './harness';

// The app, as far as the Analytics window can tell: it answers `analytics.snapshot`
// with whatever the test last set and records every other command.
function fakeApp(initial: AnalyticsSnapshot) {
  let snapshot = initial;
  const calls: { command: string; args: Record<string, unknown> }[] = [];
  const listeners = new Set<() => void>();
  const handlers = new Map<string, (args: Record<string, unknown>) => unknown>();
  let reads = 0;
  const api: Bridge = {
    async request<T>(command: string, args: Record<string, unknown> = {}) {
      if (command === 'analytics.snapshot') reads += 1;
      else calls.push({ command, args });
      const handler = handlers.get(command);
      if (handler) return (await handler(args)) as T;
      return (command === 'analytics.snapshot' ? snapshot : null) as T;
    },
    attachFiles: async () => null,
    onChange(listener) {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
    onCommand: () => () => {},
  };
  return {
    api,
    calls,
    reads: () => reads,
    on: (command: string, handler: (args: Record<string, unknown>) => unknown) => handlers.set(command, handler),
    /** What the app holds changed, and it said so: `surfaceChanged`. */
    set(next: AnalyticsSnapshot) {
      snapshot = next;
      for (const listener of listeners) listener();
    },
  };
}

// jsdom lays nothing out, and a chart draws nothing in a box of no size. Every element
// here is 640 by 240 at the top left of the page, which is all a chart asks to know.
// The reader has asked for less motion unless a test says otherwise, so a chart is
// complete as soon as it is drawn.
let lessMotion = true;
beforeEach(() => {
  lessMotion = true;
  vi.spyOn(Element.prototype, 'getBoundingClientRect').mockReturnValue(new DOMRect(0, 0, 640, 240));
  vi.stubGlobal('matchMedia', (query: string) => ({
    matches: lessMotion && query.includes('prefers-reduced-motion'),
    addEventListener() {},
    removeEventListener() {},
  }));
});
afterEach(() => vi.unstubAllGlobals());

const immediately = (callback: () => void) => {
  queueMicrotask(callback);
  return 1;
};

async function open(snapshot: AnalyticsSnapshot) {
  const app = fakeApp(snapshot);
  const store = createAnalyticsStore(app.api, immediately);
  const view = render(<App store={store} />, { container: root() });
  await settle();
  return { ...view, app, store };
}

const pointerDown = (node: Element) =>
  fireEvent.pointerDown(node, { button: 0, ctrlKey: false, pointerType: 'mouse' });
const texts = (nodes: Element[]) => nodes.map((node) => node.textContent);

// What a control's tooltip says: the pointer rests on it for longer than the window's
// delay, and the tooltip is read and put away. A control whose tooltip is attached
// around it (a select, which shows its own state) is pointed at through its wrapper.
async function hint(node: Element) {
  const wait = (milliseconds: number) => act(() => new Promise((resolve) => setTimeout(resolve, milliseconds)));
  fireEvent.pointerMove(node);
  await wait(600);
  const text = screen.queryAllByRole('tooltip').at(-1)?.textContent;
  // Put away before the next is read: Escape closes a tooltip as it closes a menu.
  fireEvent.keyDown(document, { key: 'Escape' });
  await settle();
  expect(screen.queryAllByRole('tooltip')).toEqual([]);
  return text;
}
const around = (testid: string) => screen.getByTestId(testid).parentElement as HTMLElement;

// A Radix select opens when its button is pressed; an option is chosen by a click.
async function choose(trigger: string, option: string, id: string) {
  pointerDown(screen.getByTestId(trigger));
  await settle();
  const item = screen.getAllByTestId(option).find((node) => node.dataset.id === id);
  if (!item) throw new Error('No option ' + id);
  fireEvent.click(item);
  await settle();
}

test('over an empty database the window says so and offers nothing to export', async () => {
  const { app } = await open(empty());
  expect(screen.getByTestId('analytics').dataset.state).toBe('empty');
  const state = screen.getByTestId('state-empty');
  expect(within(state).getByRole('heading').textContent).toBe('No Responses Yet');
  expect(state.textContent).toContain(
    'Local metrics cover all chats, including zero retention chats. They record times, models, token counts and tool categories without conversation text.'
  );
  expect(screen.queryByTestId('dashboard')).toBeNull();
  // One choice is a plain button, and with nothing recorded it is off.
  const button = screen.getByTestId('export-button') as HTMLButtonElement;
  expect(button.textContent).toBe('Export All Rows (CSV)…');
  expect(button.disabled).toBe(true);
  // Off, it still says what it would do.
  expect(await hint(around('export-button'))).toBe('Export all response metrics, including zero retention chats, regardless of filters');
  // Only window responses are present, so there is no such filter.
  expect(screen.queryByTestId('filter-origin')).toBeNull();
  expect(screen.getByTestId('filter-range').textContent).toBe('All Time');
  expect(screen.getByTestId('filter-model').textContent).toBe('All Models');
  expect(app.reads()).toBeGreaterThan(0);
  expect(app.calls).toEqual([]);
});

test('every number on the dashboard is the string the app sent', async () => {
  const snapshot = dashboard();
  await open(snapshot);
  expect(screen.getByTestId('analytics').dataset.state).toBe('content');
  const tiles = screen.getAllByTestId('tile');
  expect(tiles.map((tile) => [tile.querySelector('dt')?.textContent, tile.querySelector('dd')?.textContent])).toEqual(
    snapshot.tiles?.map((tile) => [tile.label, tile.value])
  );

  const table = screen.getByTestId('models-table');
  expect(texts(within(table).getAllByRole('columnheader'))).toEqual([
    'Model', 'Generation', 'Prompt', 'First Token', 'With Images', 'Rejected', 'Responses', 'Tokens', 'Time',
  ]);
  const rows = within(table).getAllByTestId('models-row');
  expect(rows.map((row) => row.dataset.id)).toEqual(snapshot.table?.rows.map((row) => row.modelRef));
  rows.forEach((row, index) => {
    const expected = snapshot.table?.rows[index];
    const columns = snapshot.table?.columns ?? [];
    // The name is cut in the middle by the layout alone: the text in the page is whole.
    expect(texts([...row.querySelectorAll('td')])).toEqual(columns.map((column) => expected?.cells[column]));
    expect(within(row).getByTestId('models-name').title).toBe(expected?.modelRef);
    const rejected = within(row).getAllByTestId('models-cell').find((cell) => cell.dataset.id === 'toolRejectionRate');
    expect(rejected?.title).toBe(expected?.toolCallsHelp);
  });
  expect(await hint(within(table).getByText('With Images'))).toBe(
    'Median prompt speed and time to first token of responses to prompts with images'
  );

  // Tools: the app's rows in the app's order, with its own shares and times.
  const tools = screen.getByTestId('section-tools');
  expect(within(tools).getByRole('heading').textContent).toBe('Tools');
  expect(tools.textContent).toContain(snapshot.tools?.subtitle);
  expect(texts(within(tools).getAllByRole('columnheader'))).toEqual([
    'Tool', 'Calls', 'Median Time', 'Errors', 'Denied', 'Malformed',
  ]);
  expect(within(tools).getAllByTestId('tools-row').map((row) => texts([...row.querySelectorAll('td')]))).toEqual(
    snapshot.tools?.rows.map((row) => [
      row.label, row.callsText, row.medianText, row.errorsText, row.deniedText, row.malformedText,
    ])
  );
  expect(screen.getByTestId('analytics-notes').textContent).toBe(snapshot.notes?.join(' '));
  expect(within(screen.getByTestId('section-speed')).getByRole('heading').textContent).toBe('Speed over Time');
  expect(screen.getByTestId('section-speed').textContent).toContain(
    'Each point is one response. The line is the rolling median.'
  );
  expect(screen.getByTestId('speed-model').textContent).toBe(snapshot.speedOverTime?.model?.name);
  expect(await hint(around('speed-model'))).toBe(snapshot.speedOverTime?.model?.modelRef);
  // The speeds are compared where they are listed: a bar under each name, the selected
  // model's at full strength, and none for a model with no median.
  const bars = within(table).getAllByTestId('models-speed-bar');
  expect(bars).toHaveLength(snapshot.table?.rows.filter((row) => row.values.generationSpeed).length ?? 0);
  expect(bars.map((bar) => bar.getAttribute('aria-hidden'))).toEqual(bars.map(() => 'true'));
});

test('nothing is computed, sorted or formatted again in the window', async () => {
  // Strings no formatter here would produce, numbers that contradict them, and an
  // order no sort would give. All of it is shown as it came.
  const snapshot = dashboard();
  const odd = {
    ...snapshot,
    tiles: [
      { label: 'Responses', value: 'seven' },
      { label: 'Time generating', value: '≈ a while' },
    ],
    table: {
      columns: ['name', 'responses', 'generationSpeed'] as ColumnID[],
      sort: { column: 'responses' as ColumnID, ascending: true },
      selected: models[1].modelRef,
      rows: [
        { modelRef: models[0].modelRef, selected: false, cells: { name: 'Zed', responses: '9,99', generationSpeed: '1e3 tok/s' }, values: { responses: 5, generationSpeed: 1 } },
        { modelRef: models[1].modelRef, selected: true, cells: { name: 'Alpha', responses: '1 000', generationSpeed: '—' }, values: { responses: 99 } },
        { modelRef: models[2].modelRef, selected: false, cells: { name: 'Mid', responses: 'many', generationSpeed: 'slow' }, values: { generationSpeed: 4 } },
      ],
    },
    tools: {
      subtitle: 'As sent.',
      rows: [
        { kind: 'search', label: 'search', calls: 1, callsText: 'one', medianDurationMs: 5, medianText: 'quick', errors: 1, errorsText: '250%', denied: 0, deniedText: 'none', malformed: 0, malformedText: '0 %' },
        { kind: 'read_file', label: 'read_file', calls: 500, callsText: '500', medianText: '—', errors: 0, errorsText: '0%', denied: 0, deniedText: '0%', malformed: 0, malformedText: '0%' },
      ],
    },
    notes: ['One.', 'Two.'],
  } satisfies AnalyticsSnapshot;
  await open(odd);
  expect(texts(screen.getAllByTestId('tile-value'))).toEqual(['seven', '≈ a while']);
  expect(screen.getAllByTestId('models-row').map((row) => texts([...row.querySelectorAll('td')]))).toEqual([
    ['Zed', '9,99', '1e3 tok/s'],
    ['Alpha', '1 000', '—'],
    ['Mid', 'many', 'slow'],
  ]);
  expect(screen.getAllByTestId('tools-row').map((row) => texts([...row.querySelectorAll('td')]))).toEqual([
    ['search', 'one', 'quick', '250%', 'none', '0 %'],
    ['read_file', '500', '—', '0%', '0%', '0%'],
  ]);
  expect(screen.getByTestId('analytics-notes').textContent).toBe('One. Two.');
  // A bar's length is its number beside the largest one, and nothing else. A model with no
  // number has no bar.
  expect(screen.getAllByTestId('models-speed-bar').map((bar) => bar.style.width)).toEqual(['25%', '100%']);
  // The selected row and the leading column are what the app says they are.
  expect(screen.getAllByTestId('models-row').map((row) => row.dataset.state)).toEqual([undefined, 'selected', undefined]);
  expect(
    screen.getAllByTestId('models-sort').map((heading) => [heading.dataset.id, heading.dataset.sorted])
  ).toEqual([
    ['name', undefined],
    ['responses', 'ascending'],
    ['generationSpeed', undefined],
  ]);
});

test('a heading sorts, a row selects, and both only ask the app', async () => {
  const snapshot = dashboard();
  const { app } = await open(snapshot);
  const headings = screen.getAllByTestId('models-sort');
  expect(headings.find((heading) => heading.dataset.id === 'generationSpeed')?.closest('th')?.getAttribute('aria-sort')).toBe(
    'descending'
  );
  expect(headings.find((heading) => heading.dataset.id === 'name')?.closest('th')?.getAttribute('aria-sort')).toBe('none');
  fireEvent.click(headings.find((heading) => heading.dataset.id === 'name') as HTMLElement);
  fireEvent.click(headings.find((heading) => heading.dataset.id === 'generationSpeed') as HTMLElement);
  await settle();
  // No direction is sent: the app turns the leading column round, or starts another in its own order.
  expect(app.calls).toEqual([
    { command: 'analytics.sort', args: { column: 'name' } },
    { command: 'analytics.sort', args: { column: 'generationSpeed' } },
  ]);
  // The rows did not move: the order on screen is the app's until it sends another.
  expect(screen.getAllByTestId('models-row').map((row) => row.dataset.id)).toEqual(
    snapshot.table?.rows.map((row) => row.modelRef)
  );

  app.calls.length = 0;
  const first = screen.getAllByTestId('models-row')[0];
  fireEvent.click(first);
  // The name is a button, for the keyboard: it selects the row once, not twice.
  fireEvent.click(within(screen.getAllByTestId('models-row')[1]).getByTestId('models-name'));
  await settle();
  expect(app.calls).toEqual([
    { command: 'analytics.selectModel', args: { modelRef: models[0].modelRef } },
    { command: 'analytics.selectModel', args: { modelRef: models[1].modelRef } },
  ]);
  expect(within(first).getByTestId('models-name').getAttribute('aria-pressed')).toBe('false');

  // The app answers with another snapshot, and that is what the table then shows.
  const table = snapshot.table as NonNullable<AnalyticsSnapshot['table']>;
  await act(async () =>
    app.set({
      ...snapshot,
      table: {
        ...table,
        sort: { column: 'name', ascending: true },
        selected: models[0].modelRef,
        rows: [...table.rows].reverse().map((row) => ({ ...row, selected: row.modelRef === models[0].modelRef })),
      },
    })
  );
  await settle();
  expect(screen.getAllByTestId('models-row').map((row) => row.dataset.id)).toEqual(
    [...table.rows].reverse().map((row) => row.modelRef)
  );
  expect(screen.getAllByTestId('models-row').at(-1)?.dataset.state).toBe('selected');
  expect(
    screen.getAllByTestId('models-sort').find((heading) => heading.dataset.id === 'name')?.closest('th')?.getAttribute('aria-sort')
  ).toBe('ascending');
});

test('each filter sends its command, and "all" is sent by leaving the argument out', async () => {
  const snapshot = dashboard();
  const { app } = await open(snapshot);
  expect(screen.getByTestId('filter-range').getAttribute('aria-label')).toBe('Date range');
  expect(await hint(around('filter-range'))).toBe('Show responses from this period');
  expect(screen.getByTestId('filter-model').getAttribute('aria-label')).toBe('Model');
  expect(await hint(around('filter-model'))).toBe('Show one model only');
  expect(screen.getByTestId('filter-origin').getAttribute('aria-label')).toBe('Asked from');
  expect(screen.getByTestId('filter-origin').textContent).toBe('Windows and Scheduled Tasks');

  pointerDown(screen.getByTestId('filter-range'));
  await settle();
  expect(texts(screen.getAllByTestId('filter-range-option'))).toEqual(
    snapshot.filters.rangeOptions.map((option) => option.label)
  );
  fireEvent.click(screen.getAllByTestId('filter-range-option')[1]);
  await settle();

  pointerDown(screen.getByTestId('filter-model'));
  await settle();
  // All Models first, then the app's options in the app's order.
  expect(texts(screen.getAllByTestId('filter-model-option'))).toEqual([
    'All Models',
    ...snapshot.filters.modelOptions.map((option) => option.name),
  ]);
  fireEvent.click(screen.getAllByTestId('filter-model-option')[2]);
  await settle();

  await choose('filter-origin', 'filter-origin-option', 'scheduled_task');
  expect(app.calls).toEqual([
    { command: 'analytics.setRange', args: { preset: 'last7Days' } },
    { command: 'analytics.setModel', args: { modelRef: snapshot.filters.modelOptions[1].modelRef } },
    { command: 'analytics.setOrigin', args: { origin: 'scheduled_task' } },
  ]);

  // With the filters set, the first row of each menu takes them off again.
  await act(async () =>
    app.set({
      ...snapshot,
      filters: {
        ...snapshot.filters,
        range: 'last7Days',
        model: snapshot.filters.modelOptions[1].modelRef,
        origin: { ...(snapshot.filters.origin as NonNullable<typeof snapshot.filters.origin>), value: 'scheduled_task' },
        isFiltered: true,
      },
    })
  );
  await settle();
  expect(screen.getByTestId('filter-range').textContent).toBe('Last 7 Days');
  expect(screen.getByTestId('filter-model').textContent).toBe(snapshot.filters.modelOptions[1].name);
  expect(screen.getByTestId('filter-origin').textContent).toBe('Scheduled Tasks');
  app.calls.length = 0;
  await choose('filter-model', 'filter-model-option', '');
  await choose('filter-origin', 'filter-origin-option', '');
  expect(app.calls).toEqual([
    { command: 'analytics.setModel', args: {} },
    { command: 'analytics.setOrigin', args: {} },
  ]);
});

test('a custom range shows two days, sends whole days only, and leaves a field alone while it is being typed in', async () => {
  const snapshot = dashboard();
  const custom = (start: string, end: string): AnalyticsSnapshot => ({
    ...snapshot,
    filters: { ...snapshot.filters, range: 'custom', isCustomRange: true, customStart: start, customEnd: end, isFiltered: true },
  });
  const { app } = await open(snapshot);
  expect(screen.queryByTestId('filter-from')).toBeNull();
  await act(async () => app.set(custom('2026-11-16', '2026-11-22')));
  await settle();
  const from = screen.getByTestId('filter-from') as HTMLInputElement;
  const to = screen.getByTestId('filter-to') as HTMLInputElement;
  expect([from.type, from.getAttribute('aria-label'), from.value]).toEqual(['date', 'From', '2026-11-16']);
  expect([to.type, to.getAttribute('aria-label'), to.value]).toEqual(['date', 'To', '2026-11-22']);

  from.focus();
  fireEvent.change(from, { target: { value: '2026-10-01' } });
  // A date that is being cleared or half typed is not a day: nothing is sent for it.
  fireEvent.change(to, { target: { value: '' } });
  await settle();
  expect(app.calls).toEqual([{ command: 'analytics.setCustomRange', args: { start: '2026-10-01' } }]);

  // An older answer arrives while the field has the keyboard: what was typed stays.
  await act(async () => app.set(custom('2026-11-16', '2026-11-20')));
  await settle();
  expect(from.value).toBe('2026-10-01');
  // The other field is not being edited, so it shows what the app holds.
  expect(to.value).toBe('2026-11-20');
  from.blur();
  await settle();
  expect(from.value).toBe('2026-11-16');
});

test('the dashboard follows the app with no Refresh button, and the two exports go to the app, which owns the save panel', async () => {
  const snapshot = dashboard();
  const { app } = await open(snapshot);
  // The app says when the tables change, and the window reads again.
  expect(screen.queryByTestId('refresh-button')).toBeNull();

  app.calls.length = 0;
  const button = screen.getByTestId('export-button');
  expect(button.textContent).toBe('Export All Rows (CSV)');
  expect(await hint(button)).toBe('Export all response or tool metrics, including zero retention chats, regardless of filters');
  pointerDown(button);
  await settle();
  const choices = screen.getAllByTestId('export-choice');
  expect(texts(choices)).toEqual(['Responses…', 'Tool Calls…']);
  fireEvent.click(choices[1]);
  await settle();
  pointerDown(button);
  await settle();
  fireEvent.click(screen.getAllByTestId('export-choice')[0]);
  await settle();
  expect(app.calls).toEqual([
    { command: 'analytics.export', args: { kind: 'toolCalls' } },
    { command: 'analytics.export', args: { kind: 'responses' } },
  ]);
  // No path is ever the window's to send.
  expect(JSON.stringify(app.calls)).not.toMatch(/path|exportTo/);

  // While the app reads the table, and while its save panel is up, there is nothing to press.
  await act(async () => app.set({ ...snapshot, export: { ...snapshot.export, saving: true } }));
  await settle();
  expect((screen.getByTestId('export-button') as HTMLButtonElement).disabled).toBe(true);
  expect(screen.queryByTestId('export-message')).toBeNull();
  await act(async () =>
    app.set({
      ...snapshot,
      export: {
        ...snapshot.export,
        message: 'Exported 5 responses.',
        choices: [
          { id: 'responses', title: 'Responses…', enabled: true },
          { id: 'toolCalls', title: 'Tool Calls…', enabled: false },
        ],
      },
    })
  );
  await settle();
  expect(screen.getByTestId('export-message').textContent).toBe('Exported 5 responses.');
  pointerDown(screen.getByTestId('export-button'));
  await settle();
  expect(screen.getAllByTestId('export-choice').map((choice) => choice.hasAttribute('data-disabled'))).toEqual([
    false,
    true,
  ]);
});

test('with one kind of export there is one button, and it exports responses', async () => {
  const { app } = await open(dashboard({}, { toolCalls: false, images: false }));
  const button = screen.getByTestId('export-button') as HTMLButtonElement;
  expect(button.textContent).toBe('Export All Rows (CSV)…');
  expect(button.disabled).toBe(false);
  fireEvent.click(button);
  await settle();
  expect(app.calls).toEqual([{ command: 'analytics.export', args: { kind: 'responses' } }]);
  // Without tools or images the table and the totals are as they were before either existed.
  expect(screen.getAllByTestId('tile')).toHaveLength(4);
  expect(texts(within(screen.getByTestId('models-table')).getAllByRole('columnheader'))).toEqual([
    'Model', 'Generation', 'Prompt', 'First Token', 'Responses', 'Tokens', 'Time',
  ]);
  expect(screen.queryByTestId('section-tools')).toBeNull();
});

test('the states without a dashboard each say what they are, and the filtered ones offer the way back', async () => {
  const { app } = await open({ ...empty({ state: 'loading' }) });
  // Still reading: nothing is drawn under the bar, and nothing is claimed.
  expect(screen.getByTestId('analytics-content').childElementCount).toBe(0);
  expect(screen.getByTestId('analytics-content').getAttribute('aria-busy')).toBe('true');

  await act(async () => app.set(empty({ state: 'failed', readFailure: 'The analytics could not be read.' })));
  await settle();
  const failed = screen.getByTestId('state-failed');
  expect(within(failed).getByRole('heading').textContent).toBe('Analytics Unavailable');
  expect(failed.textContent).toContain('The analytics could not be read.');

  await act(async () => app.set(empty({ state: 'noMatches' })));
  await settle();
  const none = screen.getByTestId('state-no-matches');
  expect(within(none).getByRole('heading').textContent).toBe('No Matching Responses');
  expect(none.textContent).toContain('Nothing was recorded for this date range, model and origin.');
  fireEvent.click(within(none).getByRole('button', { name: 'Show All Responses' }));
  await settle();
  expect(app.calls).toEqual([{ command: 'analytics.resetFilters', args: {} }]);
});

test('tool calls with no response in view: a notice stands where the responses would be', async () => {
  const snapshot = toolsOnly();
  const { app } = await open(snapshot);
  const notice = screen.getByTestId('responses-notice');
  expect(within(notice).getByRole('heading').textContent).toBe(snapshot.responsesNotice?.title);
  expect(notice.textContent).toContain(snapshot.responsesNotice?.message);
  expect(screen.queryByTestId('tiles')).toBeNull();
  expect(screen.queryByTestId('models-table')).toBeNull();
  expect(screen.queryByTestId('section-speed')).toBeNull();
  expect(screen.queryByTestId('analytics-notes')).toBeNull();
  expect(screen.getAllByTestId('tools-row')).toHaveLength(snapshot.tools?.rows.length ?? 0);
  fireEvent.click(screen.getByTestId('notice-reset'));
  await settle();
  expect(app.calls).toEqual([{ command: 'analytics.resetFilters', args: {} }]);

  // "No Responses Yet" over tool calls has nothing to reset.
  await act(async () =>
    app.set({
      ...snapshot,
      responsesNotice: { title: 'No Responses Yet', message: 'As sent.', systemImage: 'chart.xyaxis.line', offersReset: false },
    })
  );
  await settle();
  expect(screen.getByTestId('responses-notice').textContent).toBe('No Responses YetAs sent.');
  expect(screen.queryByTestId('notice-reset')).toBeNull();
});

test('the speed chart reads out the response nearest the pointer, in the app’s own words', async () => {
  const speed = series({ count: 5, days: 10, speed: 40, seed: 11 });
  const snapshot = dashboard({}, { speed });
  await open(snapshot);
  const chart = screen.getByTestId('speed-chart');
  expect(chart.getAttribute('aria-label')).toContain('5 responses');
  // One dot for each response, and nothing of the highlight until one is picked.
  expect(within(chart).getAllByTestId('speed-point')).toHaveLength(5);
  expect(screen.queryByTestId('speed-rule')).toBeNull();
  expect(screen.queryByTestId('speed-tooltip')).toBeNull();
  // Every change of version is marked and named.
  expect(texts(within(chart).getAllByTestId('speed-version').map((rule) => rule.querySelector('title') as Element))).toEqual(
    speed.versionChanges.map((change) => 'App ' + change.appVersion)
  );

  // The keyboard walks the responses in time order, as the pointer would.
  chart.focus();
  fireEvent.keyDown(chart, { key: 'ArrowRight' });
  await settle();
  expect(screen.getByTestId('speed-tooltip').textContent).toBe(speed.points[0].detail);
  expect(screen.getByTestId('speed-highlight').dataset.id).toBe(speed.points[0].id);
  expect(screen.getByTestId('speed-announcement').textContent).toBe(speed.points[0].detail);
  fireEvent.keyDown(chart, { key: 'ArrowRight' });
  fireEvent.keyDown(chart, { key: 'End' });
  await settle();
  expect(screen.getByTestId('speed-tooltip').textContent).toBe(speed.points[4].detail);
  fireEvent.keyDown(chart, { key: 'ArrowRight' });
  fireEvent.keyDown(chart, { key: 'ArrowLeft' });
  await settle();
  expect(screen.getByTestId('speed-tooltip').textContent).toBe(speed.points[3].detail);
  fireEvent.keyDown(chart, { key: 'Home' });
  await settle();
  expect(screen.getByTestId('speed-tooltip').textContent).toBe(speed.points[0].detail);
  fireEvent.keyDown(chart, { key: 'Escape' });
  await settle();
  expect(screen.queryByTestId('speed-tooltip')).toBeNull();

  // The pointer: far to the right is the last response, far to the left the first.
  const area = screen.getByTestId('speed-hover');
  fireEvent.pointerMove(area, { clientX: 10000, clientY: 50 });
  await settle();
  expect(screen.getByTestId('speed-tooltip').textContent).toBe(speed.points[4].detail);
  fireEvent.pointerMove(area, { clientX: -10000, clientY: 50 });
  await settle();
  expect(screen.getByTestId('speed-tooltip').textContent).toBe(speed.points[0].detail);
  expect(screen.getByTestId('speed-rule')).toBeTruthy();
  fireEvent.pointerLeave(area);
  await settle();
  expect(screen.queryByTestId('speed-tooltip')).toBeNull();
  expect(screen.queryByTestId('speed-highlight')).toBeNull();
});

test('the median line draws itself only for a reader who has not asked for less motion', async () => {
  const dashes = () => screen.getByTestId('speed-chart').querySelector('.recharts-line-curve')?.getAttribute('stroke-dasharray');
  const still = await open(dashboard());
  // Drawn whole at once.
  expect(dashes()).toBeNull();
  still.unmount();
  lessMotion = false;
  await open(dashboard());
  expect(dashes()).not.toBeNull();
});

test('the chart’s own menu chooses its model with the same command as a row of the table', async () => {
  const snapshot = dashboard();
  const { app } = await open(snapshot);
  pointerDown(screen.getByTestId('speed-model'));
  await settle();
  // The table's rows, in the table's order.
  expect(texts(screen.getAllByTestId('speed-model-option'))).toEqual(
    snapshot.speedOverTime?.modelOptions.map((option) => option.name)
  );
  fireEvent.click(screen.getAllByTestId('speed-model-option')[0]);
  await settle();
  expect(app.calls).toEqual([{ command: 'analytics.selectModel', args: { modelRef: models[0].modelRef } }]);
});

test('a chart with nothing long enough to draw says so', async () => {
  await open(dashboard({}, { speed: { points: [], trend: [], versionChanges: [] } }));
  expect(screen.getByTestId('speed-empty').textContent).toBe('No response long enough to chart.');
  expect(screen.queryByTestId('speed-chart')).toBeNull();
});

test('no style is written into the page without the document’s nonce', async () => {
  // The window's content security policy refuses any other <style>: a chart colours
  // its marks through the CSSOM, and a menu's own style element carries the nonce.
  setNonce('document-nonce');
  await open(dashboard());
  expect(document.querySelectorAll('style')).toHaveLength(0);
  expect(screen.getByTestId('speed-chart').style.getPropertyValue('--color-speed')).toBe('var(--chart-1)');
  for (const trigger of ['filter-range', 'filter-model', 'speed-model']) {
    pointerDown(screen.getByTestId(trigger));
    await settle();
    const styles = [...document.querySelectorAll('style')];
    expect(styles.length).toBeGreaterThan(0);
    expect(styles.map((style) => style.nonce)).toEqual(styles.map(() => 'document-nonce'));
    fireEvent.keyDown(document.activeElement ?? document.body, { key: 'Escape' });
    await settle();
  }
});

test('the window follows the app’s appearance, and every change the app announces', async () => {
  const snapshot = dashboard({ appearance: 'dark' });
  const { app } = await open(snapshot);
  expect(document.documentElement.classList.contains('dark')).toBe(true);
  const reads = app.reads();
  await act(async () =>
    app.set({ ...snapshot, appearance: 'light', tiles: [{ label: 'Responses', value: '1,873' }] })
  );
  await settle();
  expect(app.reads()).toBe(reads + 1);
  expect(document.documentElement.classList.contains('dark')).toBe(false);
  expect(texts(screen.getAllByTestId('tile-value'))).toEqual(['1,873']);
});

test('a command the app refuses, or a dashboard it cannot give, is said plainly and can be retried', async () => {
  const snapshot = dashboard();
  const { app } = await open(snapshot);
  expect(screen.queryByTestId('banner-failure')).toBeNull();
  app.on('analytics.sort', () => {
    throw new Error('The action could not be completed.');
  });
  fireEvent.click(screen.getAllByTestId('models-sort')[0]);
  await settle();
  const banner = screen.getByTestId('banner-failure');
  // The app's rejection has no detail, and none is invented.
  expect(banner.textContent).toContain('LocalAgent could not complete this action.');
  // The dashboard is still there: the last snapshot stands.
  expect(screen.getAllByTestId('models-row')).toHaveLength(snapshot.table?.rows.length ?? 0);
  const reads = app.reads();
  fireEvent.click(screen.getByTestId('failure-retry'));
  await settle();
  expect(screen.queryByTestId('banner-failure')).toBeNull();
  expect(app.reads()).toBe(reads + 1);
});

test('a window whose surface is closed shows the failure instead of an empty page', async () => {
  const app = fakeApp(empty());
  app.on('analytics.snapshot', () => {
    throw new Error('closed');
  });
  const store = createAnalyticsStore(app.api, immediately);
  render(<App store={store} />, { container: root() });
  await settle();
  expect(screen.getByTestId('banner-failure')).toBeTruthy();
  expect(screen.queryByTestId('analytics')).toBeNull();
});

test('the store reads once for many announcements, keeps commands in order, and shares what did not change', async () => {
  const snapshot = dashboard();
  const app = fakeApp(snapshot);
  const scheduled: (() => void)[] = [];
  const store = createAnalyticsStore(app.api, (callback) => scheduled.push(callback));
  const stop = store.start();
  store.refresh();
  store.refresh();
  expect(scheduled).toHaveLength(1);
  await act(async () => scheduled.shift()?.());
  expect(app.reads()).toBe(1);
  const first = store.getView().snapshot as AnalyticsSnapshot;

  // The same payload again: every part is the object the window already holds.
  app.set(JSON.parse(JSON.stringify(snapshot)));
  await act(async () => scheduled.shift()?.());
  expect(store.getView().snapshot).toBe(first);
  // One tile changed: the points of the chart are still the same array.
  const changed = JSON.parse(JSON.stringify(snapshot)) as AnalyticsSnapshot;
  (changed.tiles as NonNullable<AnalyticsSnapshot['tiles']>)[0].value = '1,873';
  app.set(changed);
  await act(async () => scheduled.shift()?.());
  const second = store.getView().snapshot as AnalyticsSnapshot;
  expect(second).not.toBe(first);
  expect(second.tiles?.[0].value).toBe('1,873');
  expect(second.tiles?.[1]).toBe(first.tiles?.[1]);
  expect(second.speedOverTime).toBe(first.speedOverTime);
  expect(second.table).toBe(first.table);

  const order: string[] = [];
  app.on('analytics.setRange', async () => {
    await new Promise((resolve) => setTimeout(resolve, 5));
    order.push('range');
  });
  app.on('analytics.setModel', () => void order.push('model'));
  await act(async () => {
    void store.act('analytics.setRange', { preset: 'last7Days' });
    await store.act('analytics.setModel', {});
  });
  expect(order).toEqual(['range', 'model']);
  stop();
  const reads = app.reads();
  app.set(snapshot);
  expect(scheduled).toHaveLength(1);
  await act(async () => scheduled.shift()?.());
  // After the window stops following the app, an announcement asks for nothing.
  app.set(snapshot);
  expect(scheduled).toHaveLength(0);
  expect(app.reads()).toBe(reads + 1);
});

test('share keeps equal parts and replaces the rest', () => {
  const before = { a: [1, 2, { b: 'x' }], c: { d: 1 }, e: 'same' };
  expect(share(before, JSON.parse(JSON.stringify(before)))).toBe(before);
  const after = share(before, { a: [1, 2, { b: 'x' }], c: { d: 2 }, e: 'same' });
  expect(after).not.toBe(before);
  expect(after.a).toBe(before.a);
  expect(after.c).toEqual({ d: 2 });
  // A field that went away, or a list that grew, is a change.
  expect(share(before, { a: before.a, c: before.c } as unknown as typeof before)).not.toBe(before);
  expect(share([1, 2], [1, 2, 3])).toEqual([1, 2, 3]);
  expect(share({ a: 1 }, [1] as unknown as { a: number })).toEqual([1]);
  expect(share(undefined, before)).toBe(before);
});

test('the time axis puts its ticks on round moments of the clock and the calendar', () => {
  const at = (month: number, day: number, hour = 0, minute = 0) => new Date(2026, month, day, hour, minute).getTime();
  // Three hours of one afternoon: half hours, as times of day.
  const hours = timeAxis(at(10, 22, 13, 10), at(10, 22, 16, 5), 6, 'en-US');
  expect(hours.domain).toEqual([at(10, 22, 13, 10), at(10, 22, 16, 5)]);
  expect(hours.ticks.map(hours.format)).toEqual(['1:30 PM', '2:00 PM', '2:30 PM', '3:00 PM', '3:30 PM', '4:00 PM']);
  // Two days: every twelve hours, and the day where a day begins.
  const days = timeAxis(at(10, 20, 9), at(10, 22, 9), 5, 'en-US');
  expect(days.ticks.map(days.format)).toEqual(['12:00 PM', 'Nov 21', '12:00 PM', 'Nov 22']);
  // Six weeks: whole days.
  const weeks = timeAxis(at(9, 10, 8), at(10, 22, 8), 8, 'en-US');
  expect(weeks.ticks.every((tick) => new Date(tick).getHours() === 0)).toBe(true);
  expect(weeks.ticks.map(weeks.format).slice(0, 2)).toEqual(['Oct 17', 'Oct 24']);
  expect(weeks.ticks.length).toBeLessThanOrEqual(8);
  // Two years: the first of a month, and the year where a year begins.
  const years = timeAxis(at(-10, 5), at(10, 22), 6, 'en-US');
  expect(years.ticks.map(years.format)).toContain('2026');
  expect(years.ticks.map(years.format)).toContain('Jul');
  // Fewer labels when there is less room, never more than fit.
  expect(timeAxis(at(9, 10, 8), at(10, 22, 8), 3, 'en-US').ticks.length).toBeLessThanOrEqual(3);
  expect(timeAxis(at(0, 1), at(0, 1) + 1000 * 86400000, 4, 'en-US').ticks.length).toBeLessThanOrEqual(4);
  // One response: its moment, with room either side.
  const one = timeAxis(at(10, 22, 12, 37), at(10, 22, 12, 37), 6, 'en-US');
  expect(one.ticks).toEqual([at(10, 22, 12, 37)]);
  expect(one.format(one.ticks[0])).toBe('Nov 22, 12:37 PM');
  expect(one.domain[0]).toBeLessThan(one.ticks[0]);
  expect(one.domain[1]).toBeGreaterThan(one.ticks[0]);
});

test('the nearest response is found along the time axis alone', () => {
  const points = [10, 20, 40, 80].map((time) => ({ time }));
  expect(nearest([], 5)).toBeUndefined();
  expect(nearest(points.slice(0, 1), 500)).toBe(0);
  expect([-5, 10, 14, 16, 29, 31, 61, 500].map((time) => nearest(points, time))).toEqual([0, 0, 0, 1, 1, 2, 3, 3]);
  expect(nearest(points, Number.NaN)).toBeDefined();
});
