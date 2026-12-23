import { act, render } from '@testing-library/react';
import { createRef, type ReactNode } from 'react';
import { TooltipProvider } from '@/components/ui/tooltip';
import type { Bridge } from '@/lib/bridge';
import { EnvironmentContext, type ChatEnvironment } from '@/surfaces/chat/env';
import { createOverlayLayout } from '@/surfaces/chat/layout';
import { createPictures } from '@/surfaces/chat/pictures';
import { ChatContext, createChatStore } from '@/surfaces/chat/store';
import type { FullToolImage, FullToolVideo, Snapshot } from '@/surfaces/chat/types';
import { createVideos } from '@/surfaces/chat/videos';
import { htmlText, parse } from '../../scripts/gallery/markdown.cjs';

export interface Call {
  command: string;
  args: Record<string, unknown>;
}

// The app, as far as a window can tell: it answers `snapshot` with whatever the test
// last set, records every other command, and can be made to answer slowly or to fail.
export function fakeApp(initial: Snapshot) {
  let snapshot = initial;
  const calls: Call[] = [];
  const changeListeners = new Set<() => void>();
  const commandListeners = new Set<(name: string, args?: Record<string, unknown>) => void>();
  const handlers = new Map<string, (args: Record<string, unknown>) => unknown>();
  const api: Bridge = {
    async request<T>(command: string, args: Record<string, unknown> = {}) {
      if (!['snapshot', 'markdown', 'aux.pages'].includes(command)) calls.push({ command, args });
      const handler = handlers.get(command);
      if (handler) return (await handler(args)) as T;
      if (command === 'snapshot') return snapshot as T;
      if (command === 'markdown')
        return (args.html ? htmlText(String(args.text)) : parse(String(args.text), Boolean(args.streaming))) as T;
      return null as T;
    },
    attachFiles: async () => null,
    onChange(listener) {
      changeListeners.add(listener);
      return () => void changeListeners.delete(listener);
    },
    onCommand(listener) {
      commandListeners.add(listener);
      return () => void commandListeners.delete(listener);
    },
  };
  return {
    api,
    calls,
    /** The commands sent, by name. */
    sent: (command: string) => calls.filter((call) => call.command === command).map((call) => call.args),
    on: (command: string, handler: (args: Record<string, unknown>) => unknown) => handlers.set(command, handler),
    set(next: Snapshot) {
      snapshot = next;
      for (const listener of changeListeners) listener();
    },
    /** Changes part of what the app holds, as the app does when a command reaches it. */
    change(part: Partial<Snapshot>) {
      this.set({ ...snapshot, ...part });
    },
    command(name: string, args?: Record<string, unknown>) {
      for (const listener of commandListeners) listener(name, args);
    },
  };
}

/** Where the app is mounted, as in the window: everything else in <body> is floating over it. */
export function root() {
  document.getElementById('root')?.remove();
  return document.body.appendChild(Object.assign(document.createElement('div'), { id: 'root', className: 'h-full' }));
}

/** Lets every promise and scheduled read that is already due run. */
export const settle = () => act(async () => void (await new Promise((resolve) => setTimeout(resolve, 0))));

/** A store that reads at once instead of on the next frame, already holding its first snapshot. */
export async function loadedStore(app: ReturnType<typeof fakeApp>) {
  const store = createChatStore(app.api, (callback) => {
    queueMicrotask(callback);
    return 1;
  });
  store.start();
  await settle();
  return store;
}

/** `answers` are what the app answers for a command, from the first frame on: `{ toolVideo: (args) => … }`. */
export async function renderChat(
  ui: ReactNode,
  snapshot: Snapshot,
  answers: Record<string, (args: Record<string, unknown>) => unknown> = {}
) {
  const app = fakeApp(snapshot);
  for (const [command, answer] of Object.entries(answers)) app.on(command, answer);
  const store = await loadedStore(app);
  const overlays = createOverlayLayout({ request: store.request, obscured: () => false, followResize: () => {} });
  const env: ChatEnvironment = {
    overlays,
    htmlChoices: new Map(),
    openCalls: new Set(),
    openRuns: new Map(),
    pictures: createPictures((id) => store.request<FullToolImage | null>('toolImage', { id })),
    videos: createVideos((id) => store.request<FullToolVideo | null>('toolVideo', { id })),
    draft: createRef<HTMLTextAreaElement>(),
    scroll: createRef<HTMLDivElement>(),
    focusDraft: () => env.draft.current?.focus(),
    pin: () => {},
    following: () => true,
    layout: () => {},
    openSettings: (tab) => void store.openWindow('aux.settings', tab ? { tab } : {}),
    openServerSettings: (id) => void store.openWindow('aux.settings', { tab: 'servers', ...(id ? { serverID: id } : {}) }),
    openSkillSettings: (name) => {
      void store.act('skillSettings', name ? { name } : {});
      void store.openWindow('aux.settings', { tab: 'skills' });
    },
    openChangelog: () => {},
  };
  const view = render(
    <ChatContext value={store}>
      <EnvironmentContext value={env}>
        {/* No delay: a test that points at something sees its tooltip at once. */}
        <TooltipProvider delayDuration={0}>{ui}</TooltipProvider>
      </EnvironmentContext>
    </ChatContext>,
    { container: root() }
  );
  await settle();
  return { ...view, app, store, env };
}
