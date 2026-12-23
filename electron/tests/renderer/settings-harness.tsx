import { act, fireEvent, render, screen, within } from '@testing-library/react';
import { expect } from 'vitest';
import type { Bridge } from '@/lib/bridge';
import { App } from '@/surfaces/settings/app';
import { createSettingsStore } from '@/surfaces/settings/store';
import type { SettingsSnapshot } from '@/surfaces/settings/types';
import { settings, type SettingsOverrides } from '../../scripts/gallery/settings-fixtures.cjs';
import { root, settle, type Call } from './harness';

// The app, as far as the Settings window can tell: it answers `settings.snapshot` with
// whatever the test last set, records every other command, and can be made to answer
// slowly or to fail.
export function fakeSettings(initial: SettingsSnapshot = settings()) {
  let snapshot = initial;
  const calls: Call[] = [];
  const changeListeners = new Set<() => void>();
  const handlers = new Map<string, (args: Record<string, unknown>) => unknown>();
  const api: Bridge = {
    async request<T>(command: string, args: Record<string, unknown> = {}) {
      if (command !== 'settings.snapshot') calls.push({ command, args });
      const handler = handlers.get(command);
      if (handler) return (await handler(args)) as T;
      // Every read is a new object, as one that crossed from the app is.
      if (command === 'settings.snapshot') return structuredClone(snapshot) as T;
      return null as T;
    },
    attachFiles: async () => null,
    onChange(listener) {
      changeListeners.add(listener);
      return () => void changeListeners.delete(listener);
    },
    onCommand: () => () => {},
  };
  return {
    api,
    calls,
    /** The arguments of each time a command was sent. */
    sent: (command: string) => calls.filter((call) => call.command === command).map((call) => call.args),
    /** The commands sent, in order, without those that only read. */
    names: () => calls.map((call) => call.command),
    on: (command: string, handler: (args: Record<string, unknown>) => unknown) => handlers.set(command, handler),
    /** What the app holds now. */
    held: () => snapshot,
    /** Changes all of what the app holds. It says so, as it does after any change. */
    set(next: SettingsSnapshot) {
      snapshot = next;
      for (const listener of changeListeners) listener();
    },
    /** Changes part of what the app holds: a section named here is laid over the one it has. */
    change(overrides: SettingsOverrides) {
      const next = { ...snapshot } as Record<string, unknown>;
      for (const [key, value] of Object.entries(overrides)) {
        const before = next[key];
        next[key] =
          value && before && typeof value === 'object' && !Array.isArray(value) ? { ...before, ...value } : value;
      }
      this.set(next as unknown as SettingsSnapshot);
    },
  };
}

export type FakeSettings = ReturnType<typeof fakeSettings>;

/** A store that reads at once instead of on the next frame, already holding its first snapshot. */
export async function loadedSettings(app: FakeSettings) {
  const store = createSettingsStore(app.api, (callback) => {
    queueMicrotask(callback);
    return 1;
  });
  store.start();
  await settle();
  return store;
}

/** The whole window, on the tab the snapshot names. `prepare` sets the app up before the window reads it. */
export async function renderSettings(overrides: SettingsOverrides = {}, prepare?: (app: FakeSettings) => void) {
  const app = fakeSettings(settings(overrides));
  prepare?.(app);
  const store = createSettingsStore(app.api, (callback) => {
    queueMicrotask(callback);
    return 1;
  });
  const view = render(<App store={store} />, { container: root() });
  await settle();
  return { ...view, app, store };
}

/** Changes what the app holds, and waits for the window to have drawn it. */
export async function change(app: FakeSettings, overrides: SettingsOverrides) {
  app.change(overrides);
  await settle();
}

/** Types into a field as a person does: the field has the keyboard, and each change is an input event. */
export function type(field: HTMLElement, text: string) {
  field.focus();
  fireEvent.input(field, { target: { value: text } });
}

/** The items of the menu a button opens. They are read, and the menu stays open. */
export async function openMenuOf(button: HTMLElement) {
  pointerDown(button);
  await settle();
  return within(screen.getByRole('menu')).getAllByRole('menuitem');
}

/** Chooses an item of the menu a button opens. */
export async function choose(button: HTMLElement, item: string | RegExp) {
  await openMenuOf(button);
  fireEvent.click(within(screen.getByRole('menu')).getByRole('menuitem', { name: item }));
  await settle();
}

/** Opens or closes a line of a list that has more to it: a model, a server, a skill. */
export async function fold(line: HTMLElement) {
  fireEvent.click(within(line).getByTestId('fold-toggle'));
  await settle();
}

export const options = () => within(screen.getByRole('listbox')).getAllByRole('option').map((node) => node.textContent);

export const pointerDown = (node: Element) =>
  fireEvent.pointerDown(node, { button: 0, ctrlKey: false, pointerType: 'mouse' });

/**
 * What something's tooltip says: the pointer rests on it for longer than the window's
 * delay, and the tooltip is read and put away (Escape closes it, as it does a menu).
 */
export async function hint(node: Element) {
  fireEvent.pointerMove(node);
  await act(() => new Promise((resolve) => setTimeout(resolve, 600)));
  const text = screen.queryAllByRole('tooltip').at(-1)?.textContent;
  fireEvent.keyDown(document, { key: 'Escape' });
  await settle();
  expect(screen.queryAllByRole('tooltip')).toEqual([]);
  return text;
}
