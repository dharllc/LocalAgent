import { fireEvent, render, screen, within } from '@testing-library/react';
import { afterEach, beforeEach, expect, test, vi } from 'vitest';
import type { Bridge } from '@/lib/bridge';
import { App } from '@/surfaces/tasks/app';
import { createTasksStore } from '@/surfaces/tasks/store';
import type { TasksSnapshot } from '@/surfaces/tasks/types';
import {
  chat,
  chatRuns,
  form,
  formBlank,
  formAgentOwnFolder,
  formChat,
  formCron,
  formCronProblem,
  formHourly,
  chatTask,
  formWeekly,
  items,
  long,
  models,
  none,
  organizerOff,
  organizerSettings,
  organizerWatching,
  paused,
  several,
  shot,
  shotRuns,
  underWay,
  unusable,
} from '../../scripts/gallery/tasks-fixtures.cjs';
import { root, settle } from './harness';

// The app, as far as the Tasks window can tell: it answers `tasks.snapshot` with whatever
// the test last set and records every other command.
function fakeApp(initial: TasksSnapshot) {
  let snapshot: unknown = initial;
  const calls: { command: string; args: Record<string, unknown> }[] = [];
  const listeners = new Set<() => void>();
  const handlers = new Map<string, (args: Record<string, unknown>) => unknown>();
  let reads = 0;
  const api: Bridge = {
    async request<T>(command: string, args: Record<string, unknown> = {}) {
      if (command === 'tasks.snapshot') reads += 1;
      else calls.push({ command, args });
      const handler = handlers.get(command);
      if (handler) return (await handler(args)) as T;
      return (command === 'tasks.snapshot' ? snapshot : null) as T;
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
    /** What the app holds, changed without a word: the next read finds it. */
    hold(next: unknown) {
      snapshot = next;
    },
    /** What the app holds changed, and it said so: `surfaceChanged`. */
    set(next: unknown) {
      snapshot = next;
      for (const listener of listeners) listener();
    },
  };
}

beforeEach(() => {
  vi.stubGlobal('matchMedia', () => ({ matches: false, addEventListener() {}, removeEventListener() {} }));
});
afterEach(() => vi.unstubAllGlobals());

const immediately = (callback: () => void) => {
  queueMicrotask(callback);
  return 1;
};

async function open(snapshot: TasksSnapshot) {
  const app = fakeApp(snapshot);
  const store = createTasksStore(app.api, immediately);
  const view = render(<App store={store} />, { container: root() });
  await settle();
  return { ...view, app, store };
}

const pointerDown = (node: Element) =>
  fireEvent.pointerDown(node, { button: 0, ctrlKey: false, pointerType: 'mouse' });
const button = (testid: string) => screen.getByTestId(testid) as HTMLButtonElement;
const text = (testid: string) => screen.getByTestId(testid).textContent;
const texts = (testid: string, within_: HTMLElement = document.body) =>
  within(within_)
    .queryAllByTestId(testid)
    .map((node) => node.textContent);
const runs = () => screen.queryAllByTestId('tasks-run');
const run = (id: string) => runs().find((node) => node.dataset.id === id) as HTMLElement;
const list = () => screen.queryAllByTestId('tasks-row');

// A Radix select opens when its button is pressed; an option is chosen by a click.
async function choose(trigger: string, id: string) {
  pointerDown(screen.getByTestId(trigger));
  await settle();
  const item = screen.getAllByTestId(trigger + '-option').find((node) => node.dataset.id === id);
  if (!item) throw new Error('No option ' + id);
  fireEvent.click(item);
  await settle();
}

// --- The store ---------------------------------------------------------------------

test('the window reads when it opens, and again each time the app says it changed', async () => {
  const { app } = await open(several());
  expect(app.reads()).toBe(1);
  expect(app.calls).toEqual([]);
  expect(text('tasks-title')).toBe('Daily briefing');
  app.set(several({ detail: { name: 'Morning briefing' } }));
  await settle();
  expect(app.reads()).toBe(2);
  expect(text('tasks-title')).toBe('Morning briefing');
});

test('an answer that is not the tasks window’s is refused, said, and can be asked for again', async () => {
  const { app } = await open(several());
  app.set({ surface: 'analytics' });
  await settle();
  expect(text('tasks-title')).toBe('Daily briefing');
  expect(screen.getByTestId('banner-failure')).toBeTruthy();
  app.hold(several());
  fireEvent.click(screen.getByTestId('failure-retry'));
  await settle();
  expect(screen.queryByTestId('banner-failure')).toBeNull();
});

test('a window that could not read at all says so', async () => {
  const app = fakeApp(several());
  app.on('tasks.snapshot', () => {
    throw new Error('gone');
  });
  render(<App store={createTasksStore(app.api, immediately)} />, { container: root() });
  await settle();
  expect(screen.queryByTestId('tasks')).toBeNull();
  expect(screen.getByTestId('banner-failure')).toBeTruthy();
});

test('a command the app refuses is said, and the window still follows the app', async () => {
  const { app } = await open(several());
  app.on('tasks.clearRuns', () => {
    throw new Error('refused');
  });
  fireEvent.click(button('tasks-clear-runs'));
  await settle();
  expect(screen.getByTestId('banner-failure')).toBeTruthy();
  fireEvent.click(screen.getByLabelText('Dismiss'));
  await settle();
  expect(screen.queryByTestId('banner-failure')).toBeNull();
});

// --- No task ----------------------------------------------------------------------

test('with no task the whole window is the invitation, with the app’s words and the offer of the organizer', async () => {
  const { app } = await open(none());
  expect(screen.queryByTestId('tasks-list')).toBeNull();
  expect(screen.getByTestId('tasks-empty').textContent).toContain('Put tasks on repeat');
  expect(screen.getByTestId('tasks-empty').textContent).toContain('LocalAgent runs them and leaves the results here.');
  expect(text('tasks-while-open')).toContain('Tasks run while LocalAgent is open');
  expect(text('tasks-empty-organizer')).toBe('Add the screenshot organizer');

  fireEvent.click(button('tasks-empty-new'));
  await settle();
  fireEvent.click(button('tasks-empty-organizer'));
  await settle();
  expect(app.calls).toEqual([
    { command: 'tasks.new', args: {} },
    { command: 'tasks.addOrganizer', args: {} },
  ]);
});

test('the empty window has no offer in a copy of the app without the organizer', async () => {
  await open(none({ organizerOffer: undefined }));
  expect(screen.getByTestId('tasks-empty-new')).toBeTruthy();
  expect(screen.queryByTestId('tasks-empty-organizer')).toBeNull();
});

test('the empty window follows the snapshot to a list as soon as there is a task', async () => {
  const { app } = await open(none());
  app.set(organizerOff());
  await settle();
  expect(screen.queryByTestId('tasks-empty')).toBeNull();
  expect(list()).toHaveLength(1);
});

// --- The list ---------------------------------------------------------------------

test('the list has a row for each task, in the app’s order, with its schedule, and marks the selected one', async () => {
  const { app } = await open(several());
  expect(list().map((node) => node.dataset.id)).toEqual(['daily-briefing', 'screenshot-organizer', 'to-do-sweep', 'old-report']);
  expect(list()[0].textContent).toContain('Daily briefing');
  expect(list()[0].textContent).toContain('Daily at 9:00 AM');
  expect(list().map((node) => node.getAttribute('aria-current'))).toEqual(['true', null, null, null]);
  // The state is named for assistive technology.
  expect(within(list()[2]).getByRole('img').getAttribute('aria-label')).toBe('Paused');
  expect(list().map((node) => node.dataset.tone)).toEqual(['ok', 'ok', 'off', 'error']);
  expect(text('tasks-while-open')).toContain('Tasks run while LocalAgent is open');

  fireEvent.click(list()[2]);
  await settle();
  expect(app.calls).toEqual([{ command: 'tasks.select', args: { id: 'to-do-sweep' } }]);
  app.set(paused());
  await settle();
  expect(list()[2].getAttribute('aria-current')).toBe('true');
  expect(text('tasks-title')).toBe('To-do sweep');
});

test('New is one click to the form, and the organizer is offered at the foot of the list until it is added', async () => {
  const { app } = await open(chatTask());
  fireEvent.click(button('tasks-new'));
  await settle();
  expect(text('tasks-add-organizer')).toBe('Add the screenshot organizer');
  fireEvent.click(button('tasks-add-organizer'));
  await settle();
  expect(app.calls).toEqual([
    { command: 'tasks.new', args: {} },
    { command: 'tasks.addOrganizer', args: {} },
  ]);
  // Added: the offer is gone.
  app.set(several());
  await settle();
  expect(screen.queryByTestId('tasks-add-organizer')).toBeNull();
});

test('a task’s name is drawn whole where it can be read and cut where there is no room', async () => {
  await open(long());
  const name = list()[0].querySelector('[title]') as HTMLElement;
  expect(name.title).toBe(long().tasks[0].name);
  expect(name.className).toContain('truncate');
});

// --- The page ---------------------------------------------------------------------

test('the page shows the task as the app describes it', async () => {
  await open(several());
  expect(text('tasks-title')).toBe('Daily briefing');
  expect(text('tasks-status')).toBe('Next run: Tomorrow 9:00 AM');
  expect(screen.getByTestId('tasks-status').dataset.tone).toBe('ok');
  expect(screen.getByTestId('tasks-facts').textContent).toContain('Default · gemma-3-12b-it-4bit');
  expect(screen.getByTestId('tasks-facts').textContent).toContain('~/Notes/Calendar');
  expect(screen.getByTestId('tasks-detail-instructions').textContent).toContain('Keep it to ten lines.');
  expect(screen.queryByTestId('tasks-summary')).toBeNull();
  // Only the screenshot organizer has this button.
  expect(screen.queryByTestId('tasks-organize-existing')).toBeNull();
});

test('the switch pauses and resumes, and shows what the app made of it', async () => {
  const { app } = await open(several({ detail: { running: false, canRun: true } }));
  const active = () => screen.getByTestId('tasks-active');
  expect(active().getAttribute('aria-checked')).toBe('true');
  app.on('tasks.setActive', () => app.hold(paused({ selected: 'daily-briefing', detail: { id: 'daily-briefing', name: 'Daily briefing' } })));
  fireEvent.click(active());
  await settle();
  expect(app.calls).toEqual([{ command: 'tasks.setActive', args: { on: false } }]);
  expect(active().getAttribute('aria-checked')).toBe('false');
  app.on('tasks.setActive', () => app.hold(several()));
  fireEvent.click(active());
  await settle();
  expect(app.calls.at(-1)).toEqual({ command: 'tasks.setActive', args: { on: true } });
  expect(active().getAttribute('aria-checked')).toBe('true');
});

test('Run now, Edit and Delete send their commands; Delete asks first, with the app’s words', async () => {
  const { app } = await open(several({ detail: { running: false, canRun: true } }));
  fireEvent.click(button('tasks-run-now'));
  await settle();
  fireEvent.click(button('tasks-edit'));
  await settle();
  expect(app.calls).toEqual([
    { command: 'tasks.runNow', args: {} },
    { command: 'tasks.edit', args: {} },
  ]);

  fireEvent.click(button('tasks-delete'));
  await settle();
  expect(text('tasks-delete-dialog')).toContain('“Daily briefing” and the list of its runs will be deleted.');
  expect(app.calls).toHaveLength(2);
  fireEvent.click(button('tasks-delete-cancel'));
  await settle();
  expect(app.calls).toHaveLength(2);
  expect(screen.queryByTestId('tasks-delete-dialog')).toBeNull();

  fireEvent.click(button('tasks-delete'));
  await settle();
  fireEvent.click(button('tasks-delete-confirm'));
  await settle();
  expect(app.calls.at(-1)).toEqual({ command: 'tasks.delete', args: {} });
  expect(screen.queryByTestId('tasks-delete-dialog')).toBeNull();
});

test('while a run is under way, Run now waits; with nothing to run or edit, those are off', async () => {
  await open(underWay());
  expect(button('tasks-run-now').disabled).toBe(true);
  expect(button('tasks-run-now').querySelector('.animate-spin')).toBeTruthy();
  expect(screen.getByTestId('tasks-runs').getAttribute('aria-busy')).toBe('true');
});

test('a task whose file cannot be used says why, with nothing to switch, run or edit', async () => {
  await open(unusable({ selected: 'old-report' }));
  expect(screen.getByTestId('tasks-status').dataset.tone).toBe('error');
  expect(text('tasks-status')).toContain('TASK.md has no name');
  expect(screen.getByTestId('tasks-active').hasAttribute('disabled')).toBe(true);
  expect(button('tasks-run-now').disabled).toBe(true);
  expect(button('tasks-edit').disabled).toBe(true);
  expect(screen.queryByTestId('tasks-facts')).toBeNull();
  expect(screen.queryByTestId('tasks-detail-instructions')).toBeNull();
  // It can still be deleted.
  expect(button('tasks-delete').disabled).toBe(false);
});

test('a paused task shows its switch off', async () => {
  await open(paused());
  expect(screen.getByTestId('tasks-active').getAttribute('aria-checked')).toBe('false');
  expect(screen.getByTestId('tasks-status').dataset.tone).toBe('off');
});

// --- The history -------------------------------------------------------------------

test('every kind of run is drawn with the app’s title, detail and tone; only an openable one is a button', async () => {
  const { app } = await open(several());
  expect(runs().map((node) => node.dataset.id)).toEqual(chatRuns.map((each) => each.id));
  expect(runs().map((node) => node.dataset.tone)).toEqual(chatRuns.map((each) => each.tone));
  expect(texts('tasks-run-title')).toEqual(chatRuns.map((each) => each.title));
  expect(texts('tasks-run-detail')).toEqual(chatRuns.map((each) => each.detail));
  expect(runs().map((node) => node.tagName)).toEqual(chatRuns.map((each) => (each.canOpen ? 'BUTTON' : 'LI')));

  fireEvent.click(run(chatRuns[2].id));
  await settle();
  expect(app.calls).toEqual([{ command: 'tasks.openRun', args: { id: chatRuns[2].id } }]);
  // One that cannot be opened does nothing.
  expect(run(chatRuns[3].id).querySelector('button')).toBeNull();
});

test('Clear removes the runs without asking, and is not there when there are none', async () => {
  const { app } = await open(several());
  fireEvent.click(button('tasks-clear-runs'));
  await settle();
  expect(app.calls).toEqual([{ command: 'tasks.clearRuns', args: {} }]);
  expect(screen.queryByRole('alertdialog')).toBeNull();
  app.set(several({ detail: { runs: [] } }));
  await settle();
  expect(screen.queryByTestId('tasks-clear-runs')).toBeNull();
  expect(text('tasks-no-runs')).toBe('A run is listed here each time the task runs.');
});

test('a screenshot run opens and shuts as the app says, and a screenshot can be shown in the Finder', async () => {
  const { app } = await open(organizerWatching());
  expect(screen.getByTestId('tasks-organize-existing')).toBeTruthy();
  expect(screen.getByTestId('tasks-summary').textContent).toContain('Everything runs on this Mac');
  const first = shotRuns[0];
  expect(run(first.id).getAttribute('aria-expanded')).toBe('true');
  expect(screen.getAllByTestId('tasks-run-item')).toHaveLength(first.items.length);
  fireEvent.click(screen.getAllByTestId('tasks-item-reveal')[1]);
  await settle();
  fireEvent.click(run(first.id));
  await settle();
  expect(app.calls).toEqual([
    { command: 'tasks.revealItem', args: { run: first.id, index: 1 } },
    { command: 'tasks.toggleRun', args: { id: first.id } },
  ]);
  // A shut run with items has a button; one without is plain.
  expect(run(shotRuns[1].id).getAttribute('aria-expanded')).toBe('false');
  expect(run(shotRuns[3].id).tagName).toBe('LI');
});

test('Organize Existing sends its command with no question asked', async () => {
  const { app } = await open(organizerWatching());
  fireEvent.click(button('tasks-organize-existing'));
  await settle();
  expect(app.calls).toEqual([{ command: 'tasks.organizeExisting', args: {} }]);
  expect(screen.queryByRole('alertdialog')).toBeNull();
  expect(screen.queryByRole('dialog')).toBeNull();
});

test('the problem is said at the top of the page until it is dismissed, by the app', async () => {
  const { app } = await open(organizerOff({ problem: 'Choose a model for the task first.' }));
  expect(text('tasks-problem')).toContain('Choose a model for the task first.');
  app.on('tasks.dismissProblem', () => app.hold(organizerOff()));
  fireEvent.click(screen.getByTestId('tasks-problem-dismiss'));
  await settle();
  expect(app.calls).toEqual([{ command: 'tasks.dismissProblem', args: {} }]);
  expect(screen.queryByTestId('tasks-problem')).toBeNull();
});

// --- The form ----------------------------------------------------------------------

test('the form is open while the snapshot has one, and closing it by any means cancels', async () => {
  const { app } = await open(several());
  expect(screen.queryByTestId('tasks-form')).toBeNull();
  app.set(formBlank());
  await settle();
  expect(text('tasks-form-title')).toBe('New scheduled task');
  fireEvent.click(button('tasks-form-cancel'));
  await settle();
  fireEvent.keyDown(screen.getByTestId('tasks-form'), { key: 'Escape' });
  await settle();
  expect(app.calls.map((call) => call.command)).toEqual(['tasks.cancelEdit', 'tasks.cancelEdit']);
  app.set(several());
  await settle();
  expect(screen.queryByTestId('tasks-form')).toBeNull();
});

test('a blank form cannot be created, and says what it needs', async () => {
  const { app } = await open(formBlank());
  const submit = button('tasks-form-submit');
  expect(submit.disabled).toBe(true);
  expect(submit.textContent).toBe('Create');
  expect(text('tasks-form-hint')).toBe('Enter a name.');
  expect((screen.getByTestId('tasks-form-name') as HTMLInputElement).placeholder).toBe('Daily briefing');
  expect((screen.getByTestId('tasks-form-instructions') as HTMLTextAreaElement).placeholder).toContain('Give instructions');
  fireEvent.click(submit);
  await settle();
  expect(app.calls).toEqual([]);
});

test('every field of the form sends its command with the right arguments', async () => {
  const { app } = await open(formWeekly());
  const name = screen.getByTestId('tasks-form-name') as HTMLInputElement;
  expect(name.value).toBe('Release notes check');
  name.focus();
  fireEvent.input(name, { target: { value: 'Release notes' } });
  await settle();
  fireEvent.input(screen.getByTestId('tasks-form-instructions'), { target: { value: 'Read them.' } });
  await settle();
  fireEvent.input(screen.getByTestId('tasks-form-time'), { target: { value: '08:15' } });
  await settle();
  // A time that is half typed is empty, and nothing is sent for it.
  fireEvent.input(screen.getByTestId('tasks-form-time'), { target: { value: '' } });
  await settle();
  await choose('tasks-form-model', 'default');
  await choose('tasks-form-cadence', 'daily');
  await choose('tasks-form-day', '2');
  fireEvent.click(button('tasks-form-choose-folder'));
  await settle();
  fireEvent.click(button('tasks-form-clear-folder'));
  await settle();
  fireEvent.click(button('tasks-form-submit'));
  await settle();
  expect(app.calls).toEqual([
    { command: 'tasks.setDraftName', args: { text: 'Release notes' } },
    { command: 'tasks.setDraftInstructions', args: { text: 'Read them.' } },
    { command: 'tasks.setDraftTime', args: { time: '08:15' } },
    { command: 'tasks.setDraftModel', args: { id: 'default' } },
    { command: 'tasks.setDraftCadence', args: { id: 'daily' } },
    { command: 'tasks.setDraftDay', args: { id: '2' } },
    { command: 'tasks.chooseDraftFolder', args: {} },
    { command: 'tasks.clearDraftFolder', args: {} },
    { command: 'tasks.submit', args: {} },
  ]);
});

test('the form shows what the app holds: the schedule, the folder, the notes, and only the fields the cadence takes', async () => {
  const { app } = await open(formWeekly());
  expect(text('tasks-form-model')).toBe('Qwen3-30B-A3B-4bit');
  expect(text('tasks-form-model-note')).toContain('cannot use tools');
  expect(text('tasks-form-cadence')).toBe('Weekly');
  expect(text('tasks-form-day')).toBe('Friday');
  expect((screen.getByTestId('tasks-form-time') as HTMLInputElement).value).toBe('17:30');
  expect((screen.getByTestId('tasks-form-time') as HTMLInputElement).type).toBe('time');
  expect(text('tasks-form-schedule-note')).toBe('Runs Fridays at 5:30 PM, while LocalAgent is open.');
  expect(text('tasks-form-folder')).toBe('~/Developer/local-agent/release-notes');
  expect(text('tasks-form-folder-note')).toContain('with its tools, servers and skills, in this folder.');
  expect(button('tasks-form-submit').disabled).toBe(false);
  expect(screen.queryByTestId('tasks-form-hint')).toBeNull();

  // A cadence with no time and no day.
  app.set(formWeekly({ form: form({ cadence: 'manual', time: undefined, day: undefined, hint: 'Enter a name.' }) }));
  await settle();
  expect(screen.queryByTestId('tasks-form-time')).toBeNull();
  expect(screen.queryByTestId('tasks-form-day')).toBeNull();
  expect(screen.queryByTestId('tasks-form-model-note')).toBeNull();
});

test('an agent in a folder of its own has no way to take the folder back; a plain chat has no folder at all', async () => {
  const { app } = await open(formAgentOwnFolder());
  expect(text('tasks-form-folder')).toBe('A folder of its own');
  expect(screen.queryByTestId('tasks-form-clear-folder')).toBeNull();
  expect(text('tasks-form-folder-note')).toContain('in a folder of its own.');

  app.set(formWeekly());
  await settle();
  expect(screen.getByTestId('tasks-form-clear-folder')).toBeTruthy();

  app.set(formChat());
  await settle();
  expect(screen.queryByTestId('tasks-form-folder')).toBeNull();
  expect(screen.queryByTestId('tasks-form-choose-folder')).toBeNull();
  expect(screen.queryByTestId('tasks-form-clear-folder')).toBeNull();
  expect(text('tasks-form-folder-note')).toBe('A plain chat: the model answers, and has no tools.');
});

test('the mode is chosen with the segmented control, by the ids the app gave', async () => {
  const { app } = await open(formAgentOwnFolder());
  const options = screen.getAllByTestId('tasks-form-mode-option');
  expect(options.map((node) => node.dataset.id)).toEqual(['agent', 'chat']);
  expect(options.map((node) => node.textContent)).toEqual(['Agent', 'Chat']);
  expect(options[0].getAttribute('aria-checked')).toBe('true');
  fireEvent.click(options[1]);
  await settle();
  expect(app.calls).toEqual([{ command: 'tasks.setDraftMode', args: { id: 'chat' } }]);
});

test('every few minutes, hourly and custom show their own field, and each sends what the app can take', async () => {
  const { app } = await open(formAgentOwnFolder());
  const interval = screen.getByTestId('tasks-form-interval') as HTMLInputElement;
  expect(interval.value).toBe('30');
  expect(screen.queryByTestId('tasks-form-time')).toBeNull();
  interval.focus();
  fireEvent.input(interval, { target: { value: '15' } });
  await settle();
  // Not a whole number, or out of range: nothing is sent.
  for (const typed of ['', '1.5', 'abc', '0', '1441', '-5']) {
    fireEvent.input(interval, { target: { value: typed } });
    await settle();
  }
  expect(app.calls).toEqual([{ command: 'tasks.setDraftInterval', args: { minutes: 15 } }]);
  // Leaving the field shows what the app holds again.
  interval.blur();
  await settle();
  expect(interval.value).toBe('30');

  app.set(formHourly());
  await settle();
  const minute = screen.getByTestId('tasks-form-minute') as HTMLInputElement;
  expect(minute.value).toBe('5');
  expect(screen.queryByTestId('tasks-form-interval')).toBeNull();
  app.calls.length = 0;
  minute.focus();
  fireEvent.input(minute, { target: { value: '59' } });
  await settle();
  fireEvent.input(minute, { target: { value: '60' } });
  await settle();
  fireEvent.input(minute, { target: { value: '0' } });
  await settle();
  expect(app.calls).toEqual([
    { command: 'tasks.setDraftMinute', args: { minute: 59 } },
    { command: 'tasks.setDraftMinute', args: { minute: 0 } },
  ]);
  expect(text('tasks-form-schedule-note')).toBe('Runs every hour, at :05, while LocalAgent is open.');
});

test('a custom schedule is a monospace field with the app’s example, and a problem stands in the note’s place', async () => {
  const { app } = await open(formCron());
  const cron = screen.getByTestId('tasks-form-cron') as HTMLInputElement;
  expect(cron.value).toBe('*/15 9-17 * * 1-5');
  expect(cron.placeholder).toBe('*/15 * * * *');
  expect(cron.className).toContain('font-mono');
  expect(cron.getAttribute('aria-invalid')).toBeNull();
  expect(text('tasks-form-schedule-note')).toContain('Next: Today 9:15 AM.');
  expect(screen.queryByTestId('tasks-form-schedule-problem')).toBeNull();
  cron.focus();
  fireEvent.input(cron, { target: { value: '0 * * * *' } });
  await settle();
  expect(app.calls).toEqual([{ command: 'tasks.setDraftCron', args: { text: '0 * * * *' } }]);

  app.set(formCronProblem());
  await settle();
  expect(text('tasks-form-schedule-problem')).toContain('A custom schedule is five fields');
  expect(screen.queryByTestId('tasks-form-schedule-note')).toBeNull();
  expect(screen.getByTestId('tasks-form-cron').getAttribute('aria-invalid')).toBe('true');
  expect(button('tasks-form-submit').disabled).toBe(true);
});

test('the form’s fields are the user’s while they are in them', async () => {
  const { app } = await open(formWeekly());
  const name = screen.getByTestId('tasks-form-name') as HTMLInputElement;
  name.focus();
  fireEvent.input(name, { target: { value: 'Mine' } });
  await settle();
  app.set(formWeekly({ form: form({ name: 'Older echo' }) }));
  await settle();
  expect(name.value).toBe('Mine');
});

test('the folder cannot be chosen again while the app’s chooser is open', async () => {
  await open(formWeekly({ choosing: 'taskFolder' }));
  expect(button('tasks-form-choose-folder').disabled).toBe(true);
});

test('a problem is said inside the form, which covers the page', async () => {
  await open(formWeekly({ problem: 'The task could not be saved.' }));
  expect(screen.getAllByTestId('tasks-problem')).toHaveLength(1);
  expect(screen.getByTestId('tasks-form').contains(screen.getByTestId('tasks-problem'))).toBe(true);
});

test('an edit form is titled and labelled as the app says', async () => {
  await open(several({ form: form({ title: 'Edit scheduled task', submitTitle: 'Save', canSubmit: true, hint: undefined, name: 'Daily briefing' }) }));
  expect(text('tasks-form-title')).toBe('Edit scheduled task');
  expect(button('tasks-form-submit').textContent).toBe('Save');
});

// --- The organizer's settings --------------------------------------------------------

test('the organizer’s settings are a dialog, closed with Done, with no switch of their own', async () => {
  const { app } = await open(organizerSettings());
  const dialog = screen.getByTestId('tasks-organizer');
  expect(within(dialog).getByTestId('tasks-organizer-title').textContent).toBe('Organize Screenshots');
  expect(within(dialog).queryByTestId('tasks-active')).toBeNull();
  expect(within(dialog).queryByTestId('tasks-run-now')).toBeNull();
  fireEvent.click(button('tasks-organizer-done'));
  await settle();
  expect(app.calls).toEqual([{ command: 'tasks.cancelEdit', args: {} }]);
  app.set(organizerOff());
  await settle();
  expect(screen.queryByTestId('tasks-organizer')).toBeNull();
});

test('each menu in the organizer’s settings sends the option chosen, by the id the app gave it', async () => {
  const { app } = await open(organizerSettings());
  await choose('tasks-trigger', '15');
  await choose('tasks-model', models[1].id);
  await choose('tasks-uncertain', 'leave');
  expect(app.calls).toEqual([
    { command: 'tasks.setTrigger', args: { id: '15' } },
    { command: 'tasks.setModel', args: { id: models[1].id } },
    { command: 'tasks.setUncertain', args: { id: 'leave' } },
  ]);
});

test('the organizer’s folder buttons ask the app to choose or to show, and never name a path', async () => {
  const { app } = await open(organizerSettings());
  fireEvent.click(button('tasks-watched-choose'));
  await settle();
  fireEvent.click(button('tasks-destination-choose'));
  await settle();
  fireEvent.click(button('tasks-destination-reveal'));
  await settle();
  expect(app.calls).toEqual([
    { command: 'tasks.chooseWatchedFolder', args: {} },
    { command: 'tasks.chooseDestinationFolder', args: {} },
    { command: 'tasks.revealDestination', args: {} },
  ]);
  expect(text('tasks-watched')).toBe('~/Desktop');
});

test('the organizer’s slider, switch and instructions send what they were set to', async () => {
  const { app } = await open(organizerSettings({ organizer: { instructions: 'Receipts by shop.' } }));
  const slider = within(screen.getByTestId('tasks-confidence')).getByRole('slider');
  expect(slider.getAttribute('aria-valuenow')).toBe('0.6');
  expect(text('tasks-confidence-label')).toBe('60%');
  fireEvent.keyDown(slider, { key: 'ArrowRight' });
  await settle();
  fireEvent.click(screen.getByTestId('tasks-any-name'));
  await settle();
  const field = screen.getByTestId('tasks-instructions') as HTMLTextAreaElement;
  expect(field.value).toBe('Receipts by shop.');
  field.focus();
  fireEvent.input(field, { target: { value: 'Receipts by shop. Code.' } });
  await settle();
  expect(app.calls.map((call) => call.command)).toEqual([
    'tasks.setMinimumConfidence',
    'tasks.setAcceptsAnyImageName',
    'tasks.setInstructions',
  ]);
  expect(app.calls[0].args.value).toBeCloseTo(0.65, 10);
  expect(app.calls[1].args).toEqual({ on: true });
  expect(app.calls[2].args).toEqual({ text: 'Receipts by shop. Code.' });
});

test('with no model that takes images the menu is shut and the app’s note is under it', async () => {
  await open(
    organizerSettings({
      organizer: { models: [], model: undefined, modelNote: 'No installed model takes images.' },
    })
  );
  expect(button('tasks-model').hasAttribute('disabled')).toBe(true);
  expect(text('tasks-model-note')).toBe('No installed model takes images.');
});

// --- Text is text ------------------------------------------------------------------

test('what the user, the model and the files say is drawn as text, never as markup', async () => {
  const markup = '<img src=x onerror=alert(1)><b>bold</b>';
  const base = organizerWatching();
  await open({
    ...base,
    problem: markup,
    tasks: [{ ...base.tasks[0], name: markup, schedule: markup }, ...base.tasks.slice(1)],
    detail: {
      ...(base.detail as NonNullable<typeof base.detail>),
      name: markup,
      status: { tone: 'ok', text: markup },
      summary: markup,
      facts: [{ label: markup, value: markup }],
      instructions: markup,
      runs: [
        shot('x', {
          title: markup,
          detail: markup,
          expanded: true,
          items: [{ source: markup, tone: 'ok', result: markup, details: [{ label: markup, value: markup }], canReveal: false }],
        }),
      ],
    },
  });
  const page = screen.getByTestId('tasks');
  expect(page.querySelector('img')).toBeNull();
  expect(page.querySelector('b')).toBeNull();
  for (const id of ['tasks-problem', 'tasks-title', 'tasks-status', 'tasks-summary', 'tasks-facts', 'tasks-run-title', 'tasks-run-detail', 'tasks-item-source', 'tasks-item-result'])
    expect(text(id)).toContain(markup);
  expect(list()[0].textContent).toContain(markup);
});

test('the instructions of a task are plain text that keeps its lines', async () => {
  await open(several());
  const block = screen.getByTestId('tasks-detail-instructions');
  expect(block.className).toContain('whitespace-pre-wrap');
  expect(block.className).toContain('overflow-y-auto');
  expect(block.textContent).toBe(several().detail?.instructions);
});

test('the window follows the appearance the app gives', async () => {
  const { app } = await open(several({ appearance: 'dark' }));
  expect(document.documentElement.classList.contains('dark')).toBe(true);
  app.set(several({ appearance: 'light' }));
  await settle();
  expect(document.documentElement.classList.contains('dark')).toBe(false);
});

test('a chat run built from the helpers has the shape the types say', () => {
  expect(chat('x').canOpen).toBe(true);
  expect(items.organized.canReveal).toBe(true);
});
