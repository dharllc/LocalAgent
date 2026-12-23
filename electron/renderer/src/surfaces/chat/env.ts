import { createContext, useContext, useEffect, useLayoutEffect, useRef, useState, type RefObject } from 'react';
import type { HTMLDisplay } from '@/lib/markdown';
import type { OverlayLayout } from './layout';
import type { Pictures } from './pictures';
import { useChatStore, useChatView } from './store';
import type { Videos } from './videos';

export type { HTMLDisplay };

/** A tab of the app's Settings window. */
export type SettingsTab = 'general' | 'models' | 'agent' | 'servers' | 'skills' | 'privacy';

// What the window keeps for itself, apart from the chat: where things are on
// screen. None of it re-renders anything; the functions and maps are stable.
export interface ChatEnvironment {
  overlays: OverlayLayout;
  /** How the user chose to see each HTML block, until the window shows another chat. */
  htmlChoices: Map<string, HTMLDisplay>;
  /** The tool rows the user opened, so one stays open however its row is drawn again. */
  openCalls: Set<string>;
  /** Whether each finished agent run is open or folded, by its turn. */
  openRuns: Map<string, boolean>;
  /** The generated pictures of the chat on screen, in full. */
  pictures: Pictures;
  /** The generated videos of the chat on screen, as object URLs of their bytes in memory. */
  videos: Videos;
  draft: RefObject<HTMLTextAreaElement | null>;
  scroll: RefObject<HTMLDivElement | null>;
  focusDraft: () => void;
  /** Follow the end of the transcript from now on. */
  pin: () => void;
  /** Whether the window follows the end of the transcript, or the user has scrolled up to read. */
  following: () => boolean;
  /** Something changed height: keep to the bottom if pinned, and place the native views again. */
  layout: () => void;
  /** Settings, on a tab. */
  openSettings: (tab?: SettingsTab) => void;
  /** Settings > MCP Servers, on a server if one is named. */
  openServerSettings: (id?: string) => void;
  /** Settings > Skills, on a skill if one is named. */
  openSkillSettings: (name?: string) => void;
  openChangelog: () => void;
}

export const EnvironmentContext = createContext<ChatEnvironment | null>(null);

export function useEnvironment(): ChatEnvironment {
  const environment = useContext(EnvironmentContext);
  if (!environment) throw new Error('No chat environment');
  return environment;
}

// Offscreen rows keep their height from plain text or from a stand-in. Only rows near
// the window do the expensive part: highlighting, table layout, a native page, a
// generated picture in full, a generated video.
export function useNearby(scroll: RefObject<HTMLElement | null>) {
  const node = useRef<HTMLDivElement>(null);
  const [near, setNear] = useState(typeof IntersectionObserver === 'undefined');
  useEffect(() => {
    if (!node.current || typeof IntersectionObserver === 'undefined') return;
    const observer = new IntersectionObserver(
      (entries) => setNear(entries[entries.length - 1].isIntersecting),
      { root: scroll.current, rootMargin: '700px' }
    );
    observer.observe(node.current);
    return () => observer.disconnect();
  }, [scroll]);
  return [node, near] as const;
}

// A text field belongs to the user while they type. What the app holds replaces it
// only when the window moves to another chat, or when the snapshot was read with no
// action of theirs in flight: an older answer must never undo a keystroke.
export function syncInput(
  field: HTMLTextAreaElement | HTMLInputElement | null,
  chatID: string,
  value: string | undefined,
  canSync: boolean
) {
  if (!field || value === undefined || (!canSync && field.dataset.chat === chatID)) return;
  field.dataset.chat = chatID;
  if (field.value !== value) field.value = value;
}

export function useSyncedField(field: RefObject<HTMLTextAreaElement | null>, value: string | undefined) {
  const store = useChatStore();
  // Every snapshot, not only one with another draft: the field may have moved on since.
  const snapshot = useChatView((view) => view.snapshot);
  useLayoutEffect(() => {
    if (snapshot) syncInput(field.current, snapshot.chatID, value, store.canSync());
  }, [field, snapshot, value, store]);
}
