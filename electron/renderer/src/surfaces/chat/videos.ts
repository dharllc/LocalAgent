import type { FullToolVideo } from './types';

export type Clip = { state: 'loading' } | { state: 'ready'; source: string } | { state: 'failed' };

const failed: Clip = { state: 'failed' };

export type Videos = ReturnType<typeof createVideos>;

/**
 * The bytes of the MP4 `toolVideo` answers with, as a Blob a <video> can play from an
 * object URL. Anything but the app's own MP4 bytes, base64 in a data URL, is not a video.
 */
export function videoBlob(value: unknown): Blob | null {
  const base64 = typeof value === 'string' ? /^data:video\/mp4;base64,([A-Za-z0-9+/]+={0,2})$/.exec(value)?.[1] : null;
  if (!base64) return null;
  let text: string;
  try {
    text = atob(base64);
  } catch {
    return null;
  }
  const bytes = new Uint8Array(text.length);
  for (let index = 0; index < text.length; index++) bytes[index] = text.charCodeAt(index);
  return new Blob([bytes], { type: 'video/mp4' });
}

// The videos the video tool made, in full. A snapshot carries none of their bytes; a video
// is asked for once, when its row is first drawn near the window, and played from an
// object URL of a Blob held in memory, for as long as the window shows its chat and the
// row is there. In memory only: an anonymous chat's videos must never reach a file, a
// cache or any storage of the browser's. Each URL is revoked when its video goes.
export function createVideos(ask: (id: string) => Promise<FullToolVideo | null | undefined>) {
  const clips = new Map<string, Clip>();
  // How many rows on the page show each video.
  const holds = new Map<string, number>();
  const listeners = new Set<() => void>();

  const notify = () => {
    for (const listener of [...listeners]) listener();
  };
  const forget = (id: string) => {
    const clip = clips.get(id);
    if (clip?.state === 'ready') URL.revokeObjectURL(clip.source);
    clips.delete(id);
  };

  return {
    get: (id: string) => clips.get(id),
    /** Asks for a video, unless it has been asked for already. */
    load(id: string) {
      if (clips.has(id)) return;
      // This request's own mark: if the entry is anything else when the answer comes, the
      // chat or the row has gone in the meantime, and the answer is dropped.
      const pending: Clip = { state: 'loading' };
      clips.set(id, pending);
      const settle = (clip: Clip | undefined) => {
        if (clips.get(id) !== pending) return;
        if (clip) clips.set(id, clip);
        else clips.delete(id);
        notify();
      };
      ask(id).then(
        (answer) => {
          // No answer: the window moved to another chat while this was on its way.
          if (answer == null) return settle(undefined);
          const blob = clips.get(id) === pending ? videoBlob(answer.video) : null;
          settle(blob ? { state: 'ready', source: URL.createObjectURL(blob) } : failed);
        },
        () => settle(failed)
      );
    },
    /** The <video> could not play what it was given. Its URL is let go at once. */
    fail(id: string) {
      if (clips.get(id)?.state !== 'ready') return;
      forget(id);
      clips.set(id, failed);
      notify();
    },
    /**
     * A row shows the video from now on. Returns how to say it no longer does; when no row
     * does, the video is let go. Not at once: a row that is drawn afresh holds it again in
     * the same frame, and the video is neither let go nor asked for again.
     */
    hold(id: string) {
      holds.set(id, (holds.get(id) ?? 0) + 1);
      let held = true;
      return () => {
        if (!held) return;
        held = false;
        const count = (holds.get(id) ?? 1) - 1;
        if (count > 0) return void holds.set(id, count);
        holds.delete(id);
        setTimeout(() => {
          if (!holds.has(id)) forget(id);
        }, 0);
      };
    },
    subscribe(listener: () => void) {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
    /** Another chat is on screen: its predecessor's videos are let go. */
    clear() {
      for (const id of [...clips.keys()]) forget(id);
    },
  };
}
