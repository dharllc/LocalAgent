import { fireEvent, screen, within } from '@testing-library/react';
import { expect, test } from 'vitest';
import { modelGeneration, setting, settings, videoToolOff } from '../../scripts/gallery/settings-fixtures.cjs';
import { settle } from './harness';
import { change, fold, hint, options, renderSettings, type } from './settings-harness';

const row = (id: string, testid = 'generation-setting') =>
  screen.getAllByTestId(testid).find((node) => node.dataset.id === id) as HTMLElement;

const models = settings().models;
/** A model's line in Settings > Models. */
const modelRow = (key: string) => row(key, 'models-row');
/** Settings > Models with a line open: what every model starts from, or one model. */
const openGeneration = async (overrides: Parameters<typeof renderSettings>[0] = {}) => {
  const view = await renderSettings({ selectedTab: 'models', ...overrides });
  const key = view.app.held().generation.model;
  await fold(key ? modelRow(key) : screen.getByTestId('models-defaults'));
  view.app.calls.length = 0;
  return view;
};

// The window

test('the sections are the ones the app lists, and only the chosen one is drawn', async () => {
  const { app } = await renderSettings({ selectedTab: 'models' });
  const tabs = screen.getAllByTestId('settings-tab');
  expect(tabs.map((tab) => tab.textContent)).toEqual([
    'General',
    'Models',
    'Agent',
    'MCP Servers2',
    'Skills',
    'Privacy',
  ]);
  expect(screen.getByRole('tablist').getAttribute('aria-orientation')).toBe('vertical');
  expect(tabs.filter((tab) => tab.getAttribute('aria-selected') === 'true').map((tab) => tab.dataset.id)).toEqual([
    'models',
  ]);
  expect(screen.getByTestId('settings-tab-badge').getAttribute('aria-label')).toBe('2 failed');
  expect(screen.getByTestId('settings-version').textContent).toBe('v' + settings().version);
  expect(screen.getByRole('heading', { level: 1 }).textContent).toBe('Models');
  expect(screen.getByTestId('settings-pane').dataset.id).toBe('models');
  expect(screen.queryByTestId('general')).toBeNull();
  expect(screen.queryByTestId('servers')).toBeNull();

  fireEvent.mouseDown(tabs[5], { button: 0 });
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.selectTab', args: { tab: 'privacy' } }]);
  // The page follows the app, not the click: nothing is drawn until the app has moved.
  expect(screen.getByTestId('settings-pane').dataset.id).toBe('models');
  await change(app, { selectedTab: 'privacy' });
  expect(screen.getByTestId('settings-pane').dataset.id).toBe('privacy');
  expect(screen.getByRole('heading', { level: 1 }).textContent).toBe('Privacy');
});

test('a section a chat asked for stays chosen when the keyboard comes back to another', async () => {
  const { app } = await renderSettings({ selectedTab: 'general' });
  const tabs = screen.getAllByTestId('settings-tab');
  tabs[0].focus();
  await change(app, { selectedTab: 'servers' });
  expect(screen.getByTestId('settings-pane').dataset.id).toBe('servers');
  // The window comes forward and its focus returns to where it was.
  fireEvent.blur(tabs[0]);
  fireEvent.focus(tabs[0]);
  await settle();
  expect(app.calls).toEqual([]);
  // The arrow keys move along the list; Return chooses.
  fireEvent.keyDown(tabs[0], { key: 'ArrowDown' });
  await settle();
  expect(document.activeElement).toBe(tabs[1]);
  expect(app.calls).toEqual([]);
  fireEvent.keyDown(tabs[1], { key: 'Enter' });
  await settle();
  expect(app.sent('settings.selectTab')).toEqual([{ tab: 'models' }]);
});

test('a copy of the app without skills has no Skills section, and no badge without a failed server', async () => {
  await renderSettings({ skills: null, servers: { rows: [] } });
  expect(screen.getAllByTestId('settings-tab').map((tab) => tab.dataset.id)).toEqual([
    'general',
    'models',
    'agent',
    'servers',
    'privacy',
  ]);
  expect(screen.queryByTestId('settings-tab-badge')).toBeNull();
});

test('the window wears the appearance the app is set to', async () => {
  const { app } = await renderSettings({ appearance: 'dark' });
  expect(document.documentElement.classList.contains('dark')).toBe(true);
  await change(app, { appearance: 'light' });
  expect(document.documentElement.classList.contains('dark')).toBe(false);
  expect(document.documentElement.dataset.appearance).toBe('light');
});

test('an action the app could not complete is said once, and can be dismissed', async () => {
  const { app } = await renderSettings();
  app.on('settings.general.setRenderHTML', () => {
    throw new Error('refused');
  });
  fireEvent.click(screen.getByTestId('general-render-html'));
  await settle();
  expect(screen.getByTestId('settings-failure').textContent).toContain('LocalAgent could not complete this action.');
  fireEvent.click(screen.getByRole('button', { name: 'Dismiss' }));
  expect(screen.queryByTestId('settings-failure')).toBeNull();
});

test('a window that cannot read its state says so and can try again', async () => {
  let closed = true;
  const { app } = await renderSettings({}, (unopened) =>
    unopened.on('settings.snapshot', () => {
      if (closed) throw new Error('closed');
      return settings({ selectedTab: 'privacy' });
    })
  );
  expect(screen.queryByTestId('settings')).toBeNull();
  expect(screen.getByTestId('settings-unavailable').textContent).toContain('Settings could not be read.');
  closed = false;
  fireEvent.click(screen.getByRole('button', { name: 'Try Again' }));
  await settle();
  expect(screen.queryByTestId('settings-unavailable')).toBeNull();
  expect(screen.getByTestId('settings-pane').dataset.id).toBe('privacy');
  expect(app.calls).toEqual([]);
});

// General

test('General: each row sends its own command', async () => {
  const { app } = await renderSettings({ selectedTab: 'general' });
  const pane = screen.getByTestId('general');
  expect(pane.textContent).toContain('It folds away when the answer starts, and opens again with a click.');
  expect(pane.textContent).toContain('Runs its scripts in a sandbox with no network. Otherwise it is shown as code.');
  const appearance = within(screen.getByRole('radiogroup', { name: 'Appearance' }));
  expect(appearance.getAllByRole('radio').map((option) => option.textContent)).toEqual(['System', 'Light', 'Dark']);
  expect(appearance.getByRole('radio', { name: 'System' }).getAttribute('aria-checked')).toBe('true');
  fireEvent.click(appearance.getByRole('radio', { name: 'Dark' }));
  // The one in effect stays in effect when it is clicked.
  fireEvent.click(appearance.getByRole('radio', { name: 'System' }));
  const mode = within(screen.getByRole('radiogroup', { name: 'New chats start as' }));
  expect(mode.getByRole('radio', { name: 'Chat' }).getAttribute('aria-checked')).toBe('true');
  fireEvent.click(mode.getByRole('radio', { name: 'Agent' }));
  expect(screen.getByRole('switch', { name: 'Show thinking as it arrives' }).getAttribute('aria-checked')).toBe('true');
  expect(screen.getByRole('switch', { name: 'Show HTML as a page' }).getAttribute('aria-checked')).toBe('false');
  fireEvent.click(screen.getByRole('switch', { name: 'Show LocalAgent in the menu bar' }));
  fireEvent.click(screen.getByRole('switch', { name: 'Show speed and token counts' }));
  fireEvent.click(screen.getByRole('switch', { name: 'Show thinking as it arrives' }));
  fireEvent.click(screen.getByRole('switch', { name: 'Show HTML as a page' }));
  await settle();
  expect(app.calls).toEqual([
    { command: 'settings.general.setAppearance', args: { value: 'dark' } },
    { command: 'settings.general.setDefaultSessionType', args: { value: 'agent' } },
    { command: 'settings.general.setShowMenuBarIcon', args: { on: false } },
    { command: 'settings.general.setShowStatsLine', args: { on: false } },
    { command: 'settings.general.setDisplayThinking', args: { on: false } },
    { command: 'settings.general.setRenderHTML', args: { on: true } },
  ]);
  // A switch shows what the app holds, once the app has it.
  expect(screen.getByRole('switch', { name: 'Show HTML as a page' }).getAttribute('aria-checked')).toBe('false');
  await change(app, { general: { renderHTML: true, appearance: 'dark', defaultSessionType: 'agent' } });
  expect(mode.getByRole('radio', { name: 'Agent' }).getAttribute('aria-checked')).toBe('true');
  expect(screen.getByRole('switch', { name: 'Show HTML as a page' }).getAttribute('aria-checked')).toBe('true');
  expect(appearance.getByRole('radio', { name: 'Dark' }).getAttribute('aria-checked')).toBe('true');
});

// Models

test('Models: the folders, and how long a model stays loaded', async () => {
  const { app } = await renderSettings({ selectedTab: 'models' });
  const folders = screen.getAllByTestId('models-folder');
  expect(folders.map((folder) => folder.dataset.id)).toEqual([
    '/Users/me/.cache/huggingface/hub',
    '/Volumes/External SSD/Machine Learning/Models/mlx-community/converted',
  ]);
  // A long path keeps both its ends on screen, and is one text: in order in the page, which
  // is what a screen reader reads, and whole to Copy, whatever part of it was selected.
  const longPath = '/Volumes/External SSD/Machine Learning/Models/mlx-community/converted';
  const shown = folders[1].querySelector<HTMLElement>('[data-slot="middle-truncate"]') as HTMLElement;
  expect(shown.textContent).toBe(longPath);
  const halves = [...shown.children];
  expect(halves.map((half) => half.textContent)).toEqual([longPath.slice(0, -24), longPath.slice(-24)]);
  const selection = document.getSelection() as Selection;
  selection.selectAllChildren(halves[0]);
  const copied = new Map<string, string>();
  fireEvent.copy(halves[0], { clipboardData: { setData: (type: string, text: string) => copied.set(type, text) } });
  expect(copied.get('text/plain')).toBe(longPath);
  selection.removeAllRanges();
  expect(await hint(shown)).toBe('/Volumes/External SSD/Machine Learning/Models/mlx-community/converted');
  expect(screen.getByTestId('models').textContent).toContain(
    'LocalAgent lists the MLX models it finds in these folders. It only reads them.'
  );
  fireEvent.click(within(folders[1]).getByRole('button', { name: 'Remove' }));
  fireEvent.click(screen.getByRole('button', { name: 'Add Folder…' }));
  fireEvent.click(screen.getByRole('button', { name: 'Reset to Default' }));
  await settle();
  expect(app.calls).toEqual([
    {
      command: 'settings.models.removeFolder',
      args: { path: '/Volumes/External SSD/Machine Learning/Models/mlx-community/converted' },
    },
    { command: 'settings.models.addFolder', args: {} },
    { command: 'settings.models.resetFolders', args: {} },
  ]);

  const idle = screen.getByRole('combobox', { name: 'Unload models when idle for' });
  expect(idle.textContent).toBe('15 minutes');
  fireEvent.click(idle);
  await settle();
  expect(options()).toEqual(['5 minutes', '15 minutes', '30 minutes', '1 hour', 'Never']);
  fireEvent.click(screen.getByRole('option', { name: 'Never' }));
  await settle();
  expect(app.sent('settings.models.setIdleUnload')).toEqual([{ minutes: 0 }]);
  await change(app, { models: { idleUnload: 0 } });
  expect(idle.textContent).toBe('Never');

  const atOnce = screen.getByRole('combobox', { name: 'Chats that answer at once' });
  expect(atOnce.textContent).toBe('3');
  fireEvent.click(atOnce);
  await settle();
  expect(options()).toEqual(['1', '2', '3', '4']);
  fireEvent.click(screen.getByRole('option', { name: '1' }));
  await settle();
  expect(app.sent('settings.models.setResponsesAtOnce')).toEqual([{ count: 1 }]);
  await change(app, { models: { responsesAtOnce: 1 } });
  expect(atOnce.textContent).toBe('1');
  expect(screen.getByText(/share this Mac’s speed/)).toBeTruthy();
});

test('Models: nothing can be changed before the folders are known, or reset when they are the defaults', async () => {
  const { app } = await renderSettings({
    selectedTab: 'models',
    models: { loaded: false, folders: [{ path: '/a', display: '/a' }] },
  });
  const disabled = (name: string) => (screen.getByRole('button', { name }) as HTMLButtonElement).disabled;
  expect(disabled('Add Folder…')).toBe(true);
  expect(screen.queryByRole('button', { name: 'Reset to Default' })).toBeNull();
  expect(disabled('Remove')).toBe(true);
  await change(app, { models: { loaded: true, usesDefaultFolders: true } });
  expect(disabled('Add Folder…')).toBe(false);
  expect(disabled('Remove')).toBe(false);
  // The way back is there once there is somewhere to go back from.
  expect(screen.queryByRole('button', { name: 'Reset to Default' })).toBeNull();
  // While the app's folder chooser is up, a second one is not asked for.
  await change(app, { choosing: 'modelFolder' });
  expect(disabled('Add Folder…')).toBe(true);
});

test('Models: a line for each installation, with its size and whether it is offered', async () => {
  const { app } = await renderSettings({ selectedTab: 'models' });
  const lines = within(screen.getByRole('region', { name: 'Chat models' })).getAllByTestId('models-row');
  expect(lines.map((line) => line.dataset.id)).toEqual(models.chatModels.map((model) => model.key));
  // An alias stands for the name, with the name beside it, so that two alike are told apart.
  expect(within(lines[0]).getByTestId('fold-name').textContent).toBe('Everyday chat');
  expect(within(lines[0]).getByTestId('fold-detail').textContent).toBe(models.chatModels[0].name);
  expect(within(lines[1]).getByTestId('fold-name').textContent).toBe(models.chatModels[1].name);
  expect(within(lines[1]).getByTestId('fold-detail').textContent).toBe('');
  expect(within(lines[1]).getByTestId('fold-aside').textContent).toBe('4bit · 19 GB');
  // One that has settings of its own says so, closed.
  expect(lines.map((line) => Boolean(within(line).queryByTestId('models-customized')))).toEqual([false, true, false]);
  const offered = (line: HTMLElement) => within(line).getByRole('switch').getAttribute('aria-checked');
  expect(lines.map(offered)).toEqual(['true', 'true', 'false']);
  fireEvent.click(within(lines[0]).getByRole('switch', { name: 'Offer ' + models.chatModels[0].name }));
  await settle();
  expect(app.calls).toEqual([
    { command: 'settings.models.setEnabled', args: { key: models.chatModels[0].key, on: false } },
  ]);
});

test('Models: two copies of a model are told apart by their folders, and the switch keeps its place', async () => {
  const [first] = models.chatModels;
  const copies = ['/Models', '/Users/me/Downloads/a-very-long-folder-name-for-models'].map((folder) => ({
    ...first,
    key: folder + '|' + first.name,
    detail: '4bit · 19 GB · ' + folder,
  }));
  await renderSettings({ selectedTab: 'models', models: { chatModels: copies } });
  for (const copy of copies) {
    const line = modelRow(copy.key);
    const detail = within(line).getByTestId('models-detail');
    // Cut in the middle when it is long, whole in its tooltip, and never beside the switch,
    // which it would push off the line.
    expect(detail.textContent).toBe(copy.detail);
    expect(detail.title).toBe(copy.detail);
    expect(within(line).getByTestId('fold-toggle').contains(detail)).toBe(true);
    expect(within(line).getByTestId('fold-toggle').contains(within(line).getByRole('switch'))).toBe(false);
  }
});

test('Models: a line opened before the app has the model’s settings gets them when they arrive', async () => {
  const { choices } = settings().generation;
  const chat = models.chatModels[0];
  const { app } = await renderSettings({ selectedTab: 'models', generation: { choices: [] } });
  await fold(modelRow(chat.key));
  expect(app.calls).toEqual([]);
  expect(screen.getByRole('textbox', { name: 'Alias' })).toBeTruthy();
  await change(app, { generation: { choices } });
  expect(app.calls).toEqual([{ command: 'settings.generation.setScope', args: { model: chat.key } }]);
  await change(app, { generation: { ...modelGeneration, model: chat.key } });
  expect(modelRow(chat.key).contains(screen.getByTestId('generation'))).toBe(true);
  // Asked for once, however often the list is read again.
  await change(app, { generation: { choices: structuredClone(choices) } });
  expect(app.calls).toHaveLength(1);
});

test('Models: settings that could not be saved are said in the open line, or over the list once it has gone', async () => {
  const chat = models.chatModels[0];
  const error = 'The settings could not be saved.';
  const { app } = await renderSettings({ selectedTab: 'models' });
  await fold(modelRow(chat.key));
  await change(app, { generation: { ...modelGeneration, model: chat.key, error } });
  expect(screen.getByTestId('generation-error').textContent).toBe(error);
  expect(screen.queryByTestId('models-error')).toBeNull();
  // Its folder is no longer one the app looks in.
  await change(app, {
    models: { chatModels: models.chatModels.slice(1) },
    generation: { ...settings().generation, choices: settings().generation.choices.slice(1), error },
  });
  expect(screen.queryByTestId('generation-error')).toBeNull();
  expect(screen.getByTestId('models-error').textContent).toBe(error);
  expect(screen.getByRole('alert')).toBe(screen.getByTestId('models-error'));
  await change(app, { generation: { error: undefined } });
  expect(screen.queryByTestId('models-error')).toBeNull();
});

test('Models: a line opens on the alias, and for a chat model on what is set for it alone', async () => {
  const { app } = await renderSettings({ selectedTab: 'models' });
  const chat = models.chatModels[0];
  expect(screen.queryByTestId('models-alias')).toBeNull();
  await fold(modelRow(chat.key));
  expect(app.calls).toEqual([{ command: 'settings.generation.setScope', args: { model: chat.key } }]);
  const alias = screen.getByRole('textbox', { name: 'Alias' }) as HTMLInputElement;
  expect(alias.value).toBe(chat.alias);
  // The app holds one model's settings at a time. Until they are this one's, none are drawn.
  expect(screen.queryByTestId('generation')).toBeNull();
  await change(app, { generation: { ...modelGeneration, model: chat.key } });
  expect(modelRow(chat.key).contains(screen.getByTestId('generation'))).toBe(true);
  alias.focus();
  type(alias, 'My local model');
  await settle();
  expect(app.sent('settings.models.setAlias')).toEqual([{ key: chat.key, text: 'My local model' }]);
  await change(app, { models: { chatModels: [{ ...chat, enabled: false }] } });
  expect(alias.value).toBe('My local model');

  // One line at a time: another one closes it, and a second click closes that.
  await fold(screen.getByTestId('models-defaults'));
  expect(app.sent('settings.generation.setScope')[1]).toEqual({});
  expect(screen.queryByTestId('models-alias')).toBeNull();
  await fold(screen.getByTestId('models-defaults'));
  expect(app.sent('settings.generation.setScope')).toHaveLength(2);

  // An image model has an alias and nothing else to set.
  await fold(modelRow(models.imageModels![0].key));
  expect((screen.getByRole('textbox', { name: 'Alias' }) as HTMLInputElement).value).toBe('Flux');
  expect(screen.queryByTestId('generation')).toBeNull();
  expect(app.sent('settings.generation.setScope')).toHaveLength(2);
});

test('Models: settings saved for a model whose files are gone can still be read and removed', async () => {
  const gone = settings().generation.choices.find((choice) => !choice.onDisk)!;
  const { app } = await renderSettings({ selectedTab: 'models' });
  const line = screen.getByTestId('models-missing');
  expect(line.textContent).toBe('local/Inkling-2-Mini-8bit (not on disk)');
  expect(within(line).queryByRole('switch')).toBeNull();
  await fold(line);
  expect(app.calls).toEqual([{ command: 'settings.generation.setScope', args: { model: gone.key } }]);
  await change(app, { generation: { ...modelGeneration, model: gone.key, modelDefaults: undefined } });
  fireEvent.click(within(line).getByRole('button', { name: 'Remove These Settings' }));
  await settle();
  expect(app.sent('settings.generation.resetAll')).toEqual([{}]);
  // With nothing kept for it, there is no line.
  const { choices } = app.held().generation;
  await change(app, { generation: { ...settings().generation, choices: choices.filter((choice) => choice.onDisk) } });
  expect(screen.queryByTestId('models-missing')).toBeNull();
});

test('Models: what pictures and videos are made with is chosen by key, when there is a choice', async () => {
  const { app } = await renderSettings({ selectedTab: 'models' });
  const image = screen.getByRole('combobox', { name: 'Default image model' });
  expect(image.textContent).toBe('Flux');
  fireEvent.click(image);
  await settle();
  expect(options()).toEqual(['Flux', 'Z-Image-Turbo']);
  fireEvent.click(screen.getByRole('option', { name: 'Z-Image-Turbo' }));
  await settle();
  expect(app.sent('settings.models.setImageModel')).toEqual([{ key: models.imageModels![1].key }]);

  const video = screen.getByRole('combobox', { name: 'Default video model' });
  expect(video.textContent).toBe('LTX');
  fireEvent.click(video);
  await settle();
  expect(options()).toEqual(['LTX', 'External LTX']);
  fireEvent.click(screen.getByRole('option', { name: 'External LTX' }));
  await settle();
  expect(app.sent('settings.models.setVideoModel')).toEqual([{ key: models.videoModels![1].key }]);

  await change(app, {
    models: { imageOptions: models.imageOptions!.slice(0, 1), videoOptions: models.videoOptions!.slice(0, 1) },
  });
  expect(screen.queryByRole('combobox', { name: 'Default image model' })).toBeNull();
  expect(screen.queryByRole('combobox', { name: 'Default video model' })).toBeNull();
  expect(within(screen.getByRole('region', { name: 'Image models' })).getAllByTestId('models-row')).toHaveLength(2);
  expect(within(screen.getByRole('region', { name: 'Video models' })).getAllByTestId('models-row')).toHaveLength(2);
});

test('Two quick clicks on a model’s switch reach the app in order while the first is saving', async () => {
  const { app } = await renderSettings({ selectedTab: 'models' });
  const first = models.chatModels[0];
  let release = () => {};
  app.on('settings.models.setEnabled', () => new Promise<void>((resolve) => { release = resolve; }));
  const offered = screen.getByRole('switch', { name: 'Offer ' + first.name });
  fireEvent.click(offered);
  expect(offered.getAttribute('aria-checked')).toBe('false');
  fireEvent.click(offered);
  expect(offered.getAttribute('aria-checked')).toBe('true');
  release();
  await settle();
  expect(app.sent('settings.models.setEnabled')).toEqual([{ key: first.key, on: false }, { key: first.key, on: true }]);
  release();
  await settle();
});

test('Models distinguishes loading, empty groups and an installation without an image engine', async () => {
  const { app } = await renderSettings({
    selectedTab: 'models', models: { chatModels: [], imageModels: [], imageOptions: [], videoModels: [], videoOptions: [], catalogLoaded: false },
  });
  expect(screen.getAllByText('Finding models…')).toHaveLength(3);
  await change(app, { models: { catalogLoaded: true, chatModels: [], imageModels: [], imageOptions: [] } });
  expect(screen.getByText('No chat models found in your model folders.')).toBeTruthy();
  expect(screen.getByText('No image models found in your model folders.')).toBeTruthy();
  expect(screen.getByText('No video models found in your model folders.')).toBeTruthy();
  await change(app, { models: { imageModels: undefined, videoModels: undefined } });
  expect(screen.queryByText('No video models found in your model folders.')).toBeNull();
  expect(screen.queryByRole('region', { name: 'Image models' })).toBeNull();
});

// Generation, inside the lines of Models

test('Generation: the form edits the defaults or one model', async () => {
  const { app } = await openGeneration();
  expect(screen.getByTestId('generation-explanation').textContent).toMatch(/^Used for every model\./);
  expect(screen.queryByTestId('generation-error')).toBeNull();
  expect(screen.queryByTestId('generation-model-defaults')).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Reset to App Defaults' }));
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.generation.resetAll', args: {} }]);
  // With nothing set, there is nothing to reset.
  await change(app, { generation: { canReset: false } });
  expect(screen.queryByTestId('generation-reset-all')).toBeNull();

  await change(app, { generation: { ...modelGeneration, error: 'The settings could not be saved.' } });
  // They are another line's now.
  expect(screen.queryByTestId('generation')).toBeNull();
  await fold(modelRow(modelGeneration.model!));
  expect(screen.getByTestId('generation-error').textContent).toBe('The settings could not be saved.');
  expect(screen.getByTestId('generation-reset-all').textContent).toBe('Remove These Settings');
  expect(screen.getByTestId('generation-model-defaults').textContent).toBe(
    'From the model’s filesTemperature 0.6Top-p 0.95Top-k 20Repetition penalty 1.05'
  );
  // A model whose files set nothing has nothing to say about them.
  await change(app, { generation: { modelDefaults: [] } });
  expect(screen.queryByTestId('generation-model-defaults')).toBeNull();
});

test('Generation: the system prompt is sent as it is typed, and the field is the user’s while they are in it', async () => {
  const { app } = await openGeneration({
    generation: {
      systemPrompt: {
        text: '',
        placeholder: 'No system prompt',
        status: 'No system prompt.',
        overridden: false,
        canTurnOff: false,
        off: false,
      },
    },
  });
  const field = screen.getByRole('textbox', { name: 'System prompt' }) as HTMLTextAreaElement;
  // An empty field says in its place what applies, and there is nothing more to say or to undo.
  expect(field.placeholder).toBe('No system prompt');
  expect(screen.queryByTestId('generation-prompt-status')).toBeNull();
  expect(screen.queryByTestId('generation-prompt-reset')).toBeNull();
  expect(screen.queryByTestId('generation-prompt-off')).toBeNull();

  type(field, 'Be');
  type(field, 'Be brief');
  await settle();
  expect(app.sent('settings.generation.setSystemPrompt').at(-1)).toEqual({ text: 'Be brief' });
  // An echo of an earlier keystroke arrives while they are still typing.
  type(field, 'Be brief.');
  app.change({
    generation: { systemPrompt: { ...settings().generation.systemPrompt, text: 'Be brief', overridden: true } },
  });
  await settle();
  expect(field.value).toBe('Be brief.');
  expect(screen.getByTestId('generation-prompt-status').textContent).toBe(
    'Used in every chat, unless the model or the chat has its own.'
  );
  const reset = screen.getByTestId('generation-prompt-reset');
  expect(reset.getAttribute('aria-label')).toBe('Reset');
  // Elsewhere, the field shows what the app holds.
  field.blur();
  await change(app, {
    generation: { systemPrompt: { ...settings().generation.systemPrompt, text: 'Be brief, always.' } },
  });
  expect(field.value).toBe('Be brief, always.');
  fireEvent.click(reset);
  await settle();
  expect(app.sent('settings.generation.resetSystemPrompt')).toEqual([{}]);
});

test('Generation: a model can be told to have no system prompt', async () => {
  const { app } = await openGeneration({ generation: modelGeneration });
  const field = screen.getByRole('textbox', { name: 'System prompt' }) as HTMLTextAreaElement;
  const off = screen.getByRole('checkbox', { name: 'No system prompt' });
  expect(off.getAttribute('aria-checked')).toBe('true');
  expect(field.disabled).toBe(true);
  fireEvent.click(off);
  await settle();
  expect(app.sent('settings.generation.setSystemPromptOff')).toEqual([{ on: false }]);
  await change(app, { generation: { systemPrompt: { ...modelGeneration.systemPrompt, off: false } } });
  expect(field.disabled).toBe(false);
});

test('Generation: a setting is a line with one control, and one set here can go back to inheriting', async () => {
  const { app } = await openGeneration();
  expect(screen.getAllByTestId('generation-setting').map((node) => node.dataset.id)).toEqual([
    'maxTokens',
    'temperature',
    'topP',
    'repetitionPenalty',
    'contextWindow',
    'seed',
  ]);
  const part = (id: string, testid: string) => within(row(id)).getByTestId(testid);
  expect(part('temperature', 'generation-value').textContent).toBe('0.70');
  expect(part('temperature', 'generation-source').textContent).toBe('App default');
  expect(within(row('temperature')).queryByTestId('generation-reset')).toBeNull();
  // Set here, the name is in bold with the way back beside it.
  expect(part('topP', 'generation-source').textContent).toBe('Your default');
  expect(part('topP', 'generation-source').parentElement?.className).toContain('font-semibold');
  expect(part('temperature', 'generation-source').parentElement?.className).not.toContain('font-semibold');
  fireEvent.click(part('topP', 'generation-reset'));
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.generation.reset', args: { setting: 'topP' } }]);
  // What it does and where its value comes from are the name's tooltip.
  const said = await hint(part('topP', 'generation-source').parentElement as HTMLElement);
  expect(said).toContain('Chooses only among the most likely words');
  expect(said).toContain('Your default');
});

test('Generation: an empty field is a number that is off, and typing one turns it on', async () => {
  const { app } = await openGeneration();
  const field = (id: string) => within(row(id)).getByTestId('generation-number') as HTMLInputElement;
  // Off, it says what that means where the number would be.
  expect([field('seed').value, field('seed').placeholder]).toEqual(['', 'Random']);
  expect([field('contextWindow').value, field('contextWindow').placeholder]).toEqual(['', 'Model maximum']);
  expect(row('contextWindow').textContent).toContain('tokens');
  type(field('seed'), '7');
  fireEvent.keyDown(field('seed'), { key: 'Enter' });
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.generation.setValue', args: { setting: 'seed', value: '7' } }]);
  expect(field('maxTokens').value).toBe('4096');
  type(field('maxTokens'), '');
  fireEvent.blur(field('maxTokens'));
  await settle();
  expect(app.sent('settings.generation.setEnabled')).toEqual([{ setting: 'maxTokens', on: false }]);
  // A model with nothing to lower cannot limit its window.
  await change(app, {
    generation: { settings: settings().generation.settings.map((item) => (item.id === 'contextWindow' ? { ...item, canTurnOn: false } : item)) },
  });
  expect(field('contextWindow').disabled).toBe(true);
});

test('Generation: a slider that can be off is off at its lowest value', async () => {
  const { app } = await openGeneration();
  const penalty = () => within(row('repetitionPenalty')).getByRole('slider');
  // The app keeps where it would start; the slider stands where off is.
  expect(settings().generation.settings.find((item) => item.id === 'repetitionPenalty')?.value).toBe(1.1);
  expect(penalty().getAttribute('aria-valuenow')).toBe('1');
  expect(within(row('repetitionPenalty')).getByTestId('generation-value').textContent).toBe('Off');
  fireEvent.keyDown(penalty(), { key: 'ArrowRight' });
  await settle();
  const on = { on: true, value: 1.01, valueLabel: '1.01', overridden: true, sourceLabel: 'Your default' };
  await change(app, {
    generation: {
      settings: app.held().generation.settings.map((item) => (item.id === 'repetitionPenalty' ? { ...item, ...on } : item)),
    },
  });
  expect(within(row('repetitionPenalty')).getByTestId('generation-value').textContent).toBe('1.01');
  fireEvent.keyDown(penalty(), { key: 'Home' });
  await settle();
  expect(app.calls).toEqual([
    { command: 'settings.generation.setValue', args: { setting: 'repetitionPenalty', value: 1.01 } },
    { command: 'settings.generation.setEnabled', args: { setting: 'repetitionPenalty', on: false } },
  ]);
});

test('Generation: a number is sent when it is committed, not while it is typed', async () => {
  const { app } = await openGeneration();
  const field = within(row('maxTokens')).getByTestId('generation-number') as HTMLInputElement;
  expect(field.value).toBe('4096');
  type(field, '81');
  type(field, '819x2');
  expect(field.value).toBe('8192');
  await settle();
  expect(app.calls).toEqual([]);
  fireEvent.keyDown(field, { key: 'Enter' });
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.generation.setValue', args: { setting: 'maxTokens', value: 8192 } }]);
  // The app keeps the value in range, and the field shows what it kept, focused or not.
  await change(app, {
    generation: {
      settings: settings().generation.settings.map((item) =>
        item.id === 'maxTokens' ? { ...item, value: 4000, valueLabel: '4,000' } : item
      ),
    },
  });
  expect(field.value).toBe('4000');
  // Leaving the field commits too. Nothing new sends nothing.
  type(field, '4000');
  fireEvent.blur(field);
  type(field, '12');
  fireEvent.keyDown(field, { key: 'Escape' });
  expect(field.value).toBe('4000');
  fireEvent.blur(field);
  await settle();
  expect(app.sent('settings.generation.setValue')).toHaveLength(1);
  type(field, '512');
  fireEvent.blur(field);
  await settle();
  expect(app.sent('settings.generation.setValue')[1]).toEqual({ setting: 'maxTokens', value: 512 });
});

test('Generation: a seed is sixty-four bits wide and stays digits', async () => {
  const { app } = await openGeneration({ generation: modelGeneration });
  const field = within(row('seed')).getByTestId('generation-number') as HTMLInputElement;
  expect(field.value).toBe('18446744073709551615');
  expect(row('seed').textContent).not.toContain('tokens');
  type(field, '18446744073709551614');
  fireEvent.keyDown(field, { key: 'Enter' });
  await settle();
  expect(app.sent('settings.generation.setValue')).toEqual([{ setting: 'seed', value: '18446744073709551614' }]);
  // One more than the largest seed is not a seed.
  type(field, '18446744073709551616');
  fireEvent.keyDown(field, { key: 'Enter' });
  await settle();
  expect(field.value).toBe('18446744073709551615');
  expect(app.sent('settings.generation.setValue')).toHaveLength(1);
});

test('Generation: a slider sends as it moves and shows where it was put, not the echo', async () => {
  const { app } = await openGeneration();
  const slider = within(row('temperature')).getByRole('slider');
  expect(slider.getAttribute('aria-valuenow')).toBe('0.7');
  expect(slider.getAttribute('aria-valuemin')).toBe('0');
  expect(slider.getAttribute('aria-valuemax')).toBe('2');
  const sending = new Promise(() => {});
  app.on('settings.generation.setValue', () => sending);
  fireEvent.keyDown(slider, { key: 'ArrowRight' });
  fireEvent.keyDown(slider, { key: 'ArrowRight' });
  await settle();
  expect(app.sent('settings.generation.setValue')[0]).toEqual({ setting: 'temperature', value: 0.71 });
  // The app has not answered: the thumb is where the user left it.
  expect(within(row('temperature')).getByRole('slider').getAttribute('aria-valuenow')).toBe('0.72');
  app.change({ selectedTab: 'models' });
  await settle();
  expect(within(row('temperature')).getByRole('slider').getAttribute('aria-valuenow')).toBe('0.72');
});

test('Generation: another line starts with fields of its own', async () => {
  const { app } = await openGeneration();
  const field = screen.getByRole('textbox', { name: 'System prompt' }) as HTMLTextAreaElement;
  type(field, 'Half a thought');
  await settle();
  await fold(modelRow(modelGeneration.model!));
  await change(app, { generation: modelGeneration });
  expect((screen.getByRole('textbox', { name: 'System prompt' }) as HTMLTextAreaElement).value).toBe('');
  expect(setting('seed').value).toBe('42');
});

// Agent

test('Agent: a tool is a line with a switch, and what it is set to is saved at once', async () => {
  const { app } = await renderSettings({ selectedTab: 'agent' });
  const tools = screen.getAllByTestId('agent-tool');
  expect(tools.map((tool) => tool.dataset.id)).toEqual([
    'list_files',
    'read_file',
    'search',
    'write_file',
    'edit_file',
    'run_command',
  ]);
  expect(tools.filter((tool) => tool.textContent?.includes('Asks unless allowed')).map((tool) => tool.dataset.id)).toEqual([
    'write_file',
    'edit_file',
    'run_command',
  ]);
  // What it does comes first, then the name a model calls it by.
  expect(tools[2].textContent).toBe('Find files by name, or text inside filessearch');
  const image = screen.getByTestId('agent-image-tool');
  expect(image.textContent).toBe('Make an image from a description the model writesgenerate_image');
  expect(await hint(within(image).getByText('generate_image').parentElement as HTMLElement)).toBe(
    'Choose the image model in Settings > Models. This tool works without a working folder.'
  );
  const search = screen.getByRole('switch', { name: /^Find files by name/ });
  expect(search.getAttribute('aria-checked')).toBe('false');
  fireEvent.click(search);
  expect(search.getAttribute('aria-checked')).toBe('true');
  fireEvent.click(screen.getByRole('switch', { name: /^Create a file/ }));
  fireEvent.click(within(image).getByRole('switch'));
  fireEvent.click(screen.getByRole('button', { name: 'Turn All On' }));
  await settle();
  expect(app.calls).toEqual([
    { command: 'settings.agent.setTool', args: { tool: 'search', on: true } },
    { command: 'settings.agent.setTool', args: { tool: 'write_file', on: false } },
    { command: 'settings.agent.setImageTool', args: { on: false } },
    { command: 'settings.agent.resetTools', args: {} },
  ]);
  expect(screen.queryByRole('button', { name: 'Save' })).toBeNull();
  // Said for as long as every one of them is off, in the app's words.
  expect(screen.queryByTestId('agent-tools-note')).toBeNull();
  await change(app, { agent: { toolsNote: 'An agent chat then answers like a plain chat.' } });
  expect(screen.getByTestId('agent-tools-note').textContent).toBe('An agent chat then answers like a plain chat.');

  await change(app, { agent: { toolsNote: undefined, canResetTools: false, imageTool: undefined } });
  expect(screen.queryByTestId('agent-tools-note')).toBeNull();
  expect(screen.queryByTestId('agent-reset-tools')).toBeNull();
  expect(screen.queryByTestId('agent-image-tool')).toBeNull();
});

test('Agent: generate_video says which model it uses, or stands out when there is none to use', async () => {
  const { app } = await renderSettings({ selectedTab: 'agent' });
  const video = () => screen.getByTestId('agent-video-tool');
  expect(video().dataset.id).toBe('generate_video');
  // Right after the image tool's row, under the six tools.
  expect(screen.getByTestId('agent-image-tool').nextElementSibling).toBe(video());
  expect(await hint(within(video()).getByText('generate_video').parentElement as HTMLElement)).toBe(
    'Uses Example/LTX-2.3-FP8 with mlx-community/gemma-3-12b-it-4bit. Works without a working folder and runs without asking.'
  );
  const offered = within(video()).getByRole('switch');
  expect(screen.getByRole('switch', { name: /^Make a video/ })).toBe(offered);
  expect(offered.getAttribute('aria-checked')).toBe('true');
  fireEvent.click(offered);
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.agent.setVideoTool', args: { on: false } }]);

  // Without an enabled pair, the row shows the model requirements.
  await change(app, { agent: videoToolOff });
  expect(within(video()).getByRole('switch').getAttribute('aria-checked')).toBe('false');
  expect(within(video()).getByTestId('agent-tool-needs-model').textContent).toBe(
    'Enable a compatible LTX-2.3 video model and an MLX Gemma 3 12B text encoder in Settings > Models.'
  );
  // A copy of the app that makes no videos has no row for the tool.
  await change(app, { agent: { videoTool: undefined } });
  expect(screen.queryByTestId('agent-video-tool')).toBeNull();
  expect(screen.getByTestId('agent-image-tool')).toBeTruthy();
});

test('Agent: folders set to always allow can be revoked', async () => {
  const { app } = await renderSettings({ selectedTab: 'agent' });
  const folders = screen.getAllByTestId('agent-folder');
  expect(folders).toHaveLength(2);
  expect(await hint(within(folders[0]).getByText('~/Developer/importer').parentElement as HTMLElement)).toBe(
    '/Users/me/Developer/importer'
  );
  expect(screen.queryByTestId('agent-folders-empty')).toBeNull();
  fireEvent.click(within(folders[0]).getByRole('button', { name: 'Revoke' }));
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.agent.revoke', args: { path: '/Users/me/Developer/importer' } }]);
  await change(app, {
    agent: { folders: [], foldersEmptyMessage: 'No folder is set to always allow.', foldersError: 'The folders could not be read.' },
  });
  expect(screen.getByTestId('agent-folders-empty').textContent).toBe('No folder is set to always allow.');
  expect(screen.getByTestId('agent-folders-error').textContent).toBe('The folders could not be read.');
  expect(screen.queryByTestId('agent-folder')).toBeNull();
});

test('Agent: a typed step limit is committed on Return or blur and kept within range', async () => {
  const { app } = await renderSettings({ selectedTab: 'agent' });
  const field = screen.getByRole('textbox', { name: 'Steps in one turn' }) as HTMLInputElement;
  expect(await hint(field.parentElement as HTMLElement)).toBe('1 to 10,000');
  type(field, '2,500');
  expect(app.calls).toEqual([]);
  fireEvent.keyDown(field, { key: 'Enter' });
  await settle();
  expect(app.sent('settings.agent.setStepLimit')).toEqual([{ value: 2500 }]);
  type(field, '10001');
  fireEvent.blur(field);
  await settle();
  expect(app.sent('settings.agent.setStepLimit').at(-1)).toEqual({ value: 10_000 });
  type(field, '');
  fireEvent.blur(field);
  expect(field.value).toBe('60');
  expect(app.calls).toHaveLength(2);
});

test('Agent: a step limit that was changed has the way back beside it', async () => {
  const { app } = await renderSettings({ selectedTab: 'agent' });
  fireEvent.click(screen.getByTestId('agent-reset-steps'));
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.agent.resetStepLimit', args: {} }]);
  await change(app, { agent: { stepLimit: { ...settings().agent.stepLimit, value: 100, canReset: false } } });
  expect((screen.getByTestId('agent-steps') as HTMLInputElement).value).toBe('100');
  expect(screen.queryByTestId('agent-reset-steps')).toBeNull();
});

// Privacy

test('Privacy: every deletion is asked about first', async () => {
  const { app } = await renderSettings({ selectedTab: 'privacy' });
  const actions = screen.getAllByTestId('privacy-action');
  expect(actions.map((action) => within(action).getByRole('button').textContent)).toEqual([
    'Delete All Chats…',
    'Delete All Analytics…',
    'Delete Everything…',
  ]);
  expect(actions[0].textContent).toContain('Removes every saved chat. Speed metrics are kept.');
  expect(screen.queryByTestId('privacy-status')).toBeNull();
  expect(screen.queryByRole('alertdialog')).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Delete Everything…' }));
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.privacy.request', args: { action: 'deleteEverything' } }]);
  // Nothing is asked until the app holds the question.
  expect(screen.queryByRole('alertdialog')).toBeNull();

  const confirmation = {
    action: 'deleteEverything',
    title: 'Delete everything?',
    message: "Removes saved chats, metrics, generation settings, system prompts, model aliases and choices, saved “always allow” folder permissions, the MCP servers with their tools' permissions, and your skills. This also deletes scheduled tasks, their runs and files in their own folders, plus screenshot organizer settings and history. External working folders, filed screenshots and phone pairings remain. This cannot be undone.",
    confirmLabel: 'Delete Everything',
  };
  await change(app, { privacy: { confirmation } });
  const dialog = screen.getByRole('alertdialog');
  expect(within(dialog).getByRole('heading').textContent).toBe('Delete everything?');
  expect(dialog.textContent).toContain('This cannot be undone.');
  expect(dialog.textContent).toContain('files in their own folders');
  expect(within(dialog).getAllByRole('button').map((button) => button.textContent)).toEqual([
    'Cancel',
    'Delete Everything',
  ]);
  // Escape answers Cancel.
  fireEvent.keyDown(dialog, { key: 'Escape' });
  await settle();
  expect(app.names()).toEqual(['settings.privacy.request', 'settings.privacy.cancel']);
  fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
  await settle();
  expect(app.names().at(-1)).toBe('settings.privacy.cancel');
  fireEvent.click(within(dialog).getByRole('button', { name: 'Delete Everything' }));
  await settle();
  expect(app.names().at(-1)).toBe('settings.privacy.confirm');

  // While it deletes, nothing else can be asked for; then it says how it ended.
  await change(app, { privacy: { confirmation: undefined, deleting: true } });
  expect(screen.getAllByTestId('privacy-delete').every((button) => (button as HTMLButtonElement).disabled)).toBe(true);
  await change(app, { privacy: { deleting: false, statusMessage: 'The listed data was deleted.' } });
  expect(screen.getByTestId('privacy-status').textContent).toBe('The listed data was deleted.');
  expect(screen.getAllByTestId('privacy-delete').some((button) => (button as HTMLButtonElement).disabled)).toBe(false);
});
