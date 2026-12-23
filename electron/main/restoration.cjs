'use strict';
const fs = require('node:fs');
const path = require('node:path');

const isID = (value) =>
  typeof value === 'string' && /^[a-f\d]{8}(?:-[a-f\d]{4}){3}-[a-f\d]{12}$/i.test(value);

// Where a window was and how large, in screen points. Nothing else about it is kept.
const isFrame = (value) =>
  value !== null &&
  typeof value === 'object' &&
  ['x', 'y', 'width', 'height'].every((key) => Number.isFinite(value[key])) &&
  value.width > 0 &&
  value.height > 0;

const frameOf = (value) =>
  isFrame(value) ? { x: value.x, y: value.y, width: value.width, height: value.height } : undefined;

/**
 * Where a saved frame can go now. A window that would no longer be seen on any display
 * (one was unplugged, or arranged differently) keeps its size and is placed by the
 * system; one that is still visible, if only in part, goes back where it was.
 * `areas` are the displays' work areas, in the same coordinates.
 */
function placeFrame(frame, areas) {
  if (!isFrame(frame)) return undefined;
  const seen = areas.some((area) => {
    const width = Math.min(frame.x + frame.width, area.x + area.width) - Math.max(frame.x, area.x);
    const height = Math.min(frame.y + frame.height, area.y + area.height) - Math.max(frame.y, area.y);
    return width >= 100 && height >= 50;
  });
  return seen ? frameOf(frame) : { width: frame.width, height: frame.height };
}

// The windows open when the app last saved them: their chats, which of them were tabs of one
// window, and that window's frame. Read back as [{ ids, frame? }], in order.
class SavedWindows {
  #file;
  #last;

  constructor(directory) {
    this.#file = path.join(directory, 'windows.json');
  }

  read() {
    try {
      const items = JSON.parse(fs.readFileSync(this.#file, 'utf8'));
      if (!Array.isArray(items)) return [];
      const seen = new Set();
      return items
        .map((item) => {
          // A chat on its own, the chats of one window's tabs, or either with its frame.
          const saved = item !== null && typeof item === 'object' && !Array.isArray(item) ? item : { chats: item };
          const ids = (Array.isArray(saved.chats) ? saved.chats : [saved.chats]).filter((id) => {
            if (!isID(id) || seen.has(id.toLowerCase())) return false;
            seen.add(id.toLowerCase());
            return true;
          });
          const frame = frameOf(saved.frame);
          return frame ? { ids, frame } : { ids };
        })
        .filter((group) => group.ids.length);
    } catch {
      return [];
    }
  }

  // Each entry is a window: its chat, its tab group, and its frame, if it has one.
  write(windows) {
    const groups = new Map();
    for (const entry of windows) {
      if (entry.anonymous || entry.closing || !isID(entry.chatID)) continue;
      const key = entry.tabGroup ?? entry.chatID;
      if (!groups.has(key)) groups.set(key, { chats: new Set(), frame: undefined });
      const group = groups.get(key);
      group.chats.add(entry.chatID);
      group.frame ??= frameOf(entry.frame);
    }
    const items = Array.from(groups.values(), ({ chats, frame }) => {
      const ids = chats.size === 1 ? [...chats][0] : [...chats];
      return frame ? { chats: ids, frame } : ids;
    });
    const contents = JSON.stringify(items);
    if (contents === this.#last) return;
    // An anonymous-only launch needs no restoration file at all.
    if (!items.length) fs.rmSync(this.#file, { force: true });
    else {
      fs.writeFileSync(this.#file + '.tmp', contents, { mode: 0o600 });
      fs.renameSync(this.#file + '.tmp', this.#file);
    }
    this.#last = contents;
  }
}

module.exports = { SavedWindows, isID, placeFrame };
