import { expect, test } from 'vitest';
import { createSettingsStore } from '@/surfaces/settings/store';
import { settings } from '../../scripts/gallery/settings-fixtures.cjs';
import { settle } from './harness';
import { fakeSettings, loadedSettings } from './settings-harness';

function deferred<T = unknown>() {
  let resolve!: (value: T) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((yes, no) => {
    resolve = yes;
    reject = no;
  });
  return { promise, resolve, reject };
}

test('the window reads its state when it opens and whenever the app says it changed', async () => {
  const app = fakeSettings(settings({ selectedTab: 'models' }));
  const store = await loadedSettings(app);
  expect(store.getView().snapshot?.selectedTab).toBe('models');
  expect(store.getView().reads).toBe(1);
  app.change({ selectedTab: 'privacy' });
  await settle();
  expect(store.getView().snapshot?.selectedTab).toBe('privacy');
  expect(store.getView().reads).toBe(2);
  expect(app.calls).toEqual([]);
});

test('several changes announced before the next frame are read once', async () => {
  const app = fakeSettings();
  const frames: (() => void)[] = [];
  const store = createSettingsStore(app.api, (callback) => frames.push(callback));
  let reads = 0;
  app.on('settings.snapshot', () => {
    reads += 1;
    return settings();
  });
  store.start();
  app.change({ selectedTab: 'agent' });
  app.change({ selectedTab: 'privacy' });
  expect(frames).toHaveLength(1);
  frames.shift()?.();
  await settle();
  expect(reads).toBe(1);
});

test('a part of the snapshot that did not change keeps its identity', async () => {
  const app = fakeSettings();
  const store = await loadedSettings(app);
  const before = store.getView().snapshot;
  app.change({ general: { showStatsLine: false } });
  await settle();
  const after = store.getView().snapshot;
  expect(after?.general).not.toBe(before?.general);
  expect(after?.general.showStatsLine).toBe(false);
  expect(after?.servers).toBe(before?.servers);
  expect(after?.tabs).toBe(before?.tabs);
});

test('actions reach the app one at a time, in the order they were made, and the window reads afterwards', async () => {
  const app = fakeSettings();
  const store = await loadedSettings(app);
  const first = deferred();
  app.on('settings.servers.add', () => first.promise);
  const reads = store.getView().reads;
  void store.act('settings.servers.add');
  void store.act('settings.servers.editor.setName', { text: 'files' });
  void store.act('settings.servers.editor.save');
  await settle();
  expect(app.names()).toEqual(['settings.servers.add']);
  first.resolve(null);
  await settle();
  expect(app.names()).toEqual(['settings.servers.add', 'settings.servers.editor.setName', 'settings.servers.editor.save']);
  expect(store.getView().reads).toBeGreaterThan(reads);
});

test('only the newest of the actions waiting under one key is sent', async () => {
  const app = fakeSettings();
  const store = await loadedSettings(app);
  const first = deferred();
  app.on('settings.servers.add', () => first.promise);
  void store.act('settings.servers.add');
  const typed = ['f', 'fi', 'fil', 'file'].map((text) =>
    store.act('settings.servers.editor.setName', { text }, 'name')
  );
  // Another key, or no key, is never folded into the one before it.
  void store.act('settings.servers.editor.setCommand', { text: 'npx' }, 'command');
  void store.act('settings.servers.editor.setName', { text: 'files' }, 'name');
  void store.act('settings.servers.editor.addArgument');
  void store.act('settings.servers.editor.addArgument');
  first.resolve(null);
  await Promise.all(typed);
  await settle();
  expect(app.calls.slice(1)).toEqual([
    { command: 'settings.servers.editor.setName', args: { text: 'file' } },
    { command: 'settings.servers.editor.setCommand', args: { text: 'npx' } },
    { command: 'settings.servers.editor.setName', args: { text: 'files' } },
    { command: 'settings.servers.editor.addArgument', args: {} },
    { command: 'settings.servers.editor.addArgument', args: {} },
  ]);
});

test('a snapshot may replace what a field shows only when nothing the user did is on its way', async () => {
  const app = fakeSettings();
  const store = await loadedSettings(app);
  expect(store.canSync()).toBe(true);
  const sending = deferred();
  app.on('settings.generation.setSystemPrompt', () => sending.promise);
  void store.act('settings.generation.setSystemPrompt', { text: 'a' });
  expect(store.canSync()).toBe(false);
  // The app announces something else meanwhile. That read is older than the keystroke.
  app.change({ selectedTab: 'agent' });
  await settle();
  expect(store.getView().snapshot?.selectedTab).toBe('agent');
  expect(store.canSync()).toBe(false);
  sending.resolve(null);
  await settle();
  expect(store.canSync()).toBe(true);
});

test('an action the app refuses is reported once, and the ones after it still go', async () => {
  const app = fakeSettings();
  const store = await loadedSettings(app);
  app.on('settings.selectTab', () => {
    throw new Error('refused');
  });
  await store.act('settings.selectTab', { tab: 'nowhere' });
  await store.act('settings.general.setRenderHTML', { on: true });
  expect(store.getView().failed).toBe(true);
  expect(app.names()).toEqual(['settings.selectTab', 'settings.general.setRenderHTML']);
  store.dismissFailure();
  expect(store.getView().failed).toBe(false);
});

test('a state that cannot be read is a failure, and can be read again', async () => {
  const app = fakeSettings();
  let broken = true;
  app.on('settings.snapshot', () => {
    if (broken) throw new Error('closed');
    return settings();
  });
  const store = await loadedSettings(app);
  expect(store.getView()).toMatchObject({ snapshot: undefined, failed: true });
  broken = false;
  store.dismissFailure();
  store.refresh();
  await settle();
  expect(store.getView().failed).toBe(false);
  expect(store.getView().snapshot?.surface).toBe('settings');
});
