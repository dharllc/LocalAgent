import { imageSource } from './state';
import type { FullToolImage } from './types';

export type Picture = { state: 'loading' } | { state: 'ready'; source: string } | { state: 'failed' };

const loading: Picture = { state: 'loading' };
const failed: Picture = { state: 'failed' };

export type Pictures = ReturnType<typeof createPictures>;

// The pictures the image tool made, in full. A snapshot carries only a small stand-in;
// the picture itself is asked for once, when its row is first drawn, and kept here for
// as long as the window shows its chat. In memory only: an anonymous chat's pictures
// must never reach a file, a cache or any storage of the browser's.
export function createPictures(ask: (id: string) => Promise<FullToolImage | null | undefined>) {
  const pictures = new Map<string, Picture>();
  const listeners = new Set<() => void>();
  let chat = 0;

  const settle = (asked: number, id: string, picture: Picture | undefined) => {
    if (asked !== chat) return;
    if (picture) pictures.set(id, picture);
    else pictures.delete(id);
    for (const listener of [...listeners]) listener();
  };

  return {
    get: (id: string) => pictures.get(id),
    /** Asks for a picture, unless it has been asked for already. */
    load(id: string) {
      if (pictures.has(id)) return;
      const asked = chat;
      pictures.set(id, loading);
      ask(id).then(
        (answer) => {
          // No answer: the window moved to another chat while this was on its way.
          if (answer == null) return settle(asked, id, undefined);
          // Only the app's own PNG or JPEG bytes ever become an image.
          const source = imageSource(answer.image);
          settle(asked, id, source ? { state: 'ready', source } : failed);
        },
        () => settle(asked, id, failed)
      );
    },
    subscribe(listener: () => void) {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
    /** Another chat is on screen: its predecessor's pictures are let go. */
    clear() {
      chat += 1;
      pictures.clear();
    },
  };
}
