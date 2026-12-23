import { coverRects, hasBlockingOverlay, tooltipRects, watchOverlays } from '@/lib/native-overlays';

export interface PageGeometry {
  x: number;
  y: number;
  width: number;
  height: number;
  clipY: number;
  clipHeight: number;
}

type Rect = Pick<DOMRect, 'left' | 'right' | 'top' | 'bottom' | 'width' | 'height'>;

// Slots hold space in the Chromium document. Their contents are displayed by the
// already isolated native HTMLPageView, clipped to the scrolling transcript.
export function visiblePage(rect: Rect, viewport: Pick<Rect, 'left' | 'right' | 'top' | 'bottom'>): PageGeometry | null {
  const clipY = Math.max(rect.top, viewport.top);
  const bottom = Math.min(rect.bottom, viewport.bottom);
  if (bottom <= clipY || rect.width <= 0 || rect.right <= viewport.left || rect.left >= viewport.right)
    return null;
  return {
    x: rect.left,
    y: rect.top,
    width: rect.width,
    height: rect.height,
    clipY,
    clipHeight: bottom - clipY,
  };
}

const overlaps = (a: Rect, b: Rect) =>
  a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom;

export const defaultPageHeight = 240;

export type OverlayLayout = ReturnType<typeof createOverlayLayout>;

// Tells the app where its native views go: each visible HTML page's slot. With anything
// of the window's own in front of one, the answer is "nowhere", and the app hides it.
// Everything else in the window, the inspector included, is drawn by the window itself.
export function createOverlayLayout(options: {
  request: (command: string, args: Record<string, unknown>) => Promise<unknown>;
  /** The window is showing something over the whole chat (the changelog, the drop target). */
  obscured: () => boolean;
  followResize: () => void;
}) {
  const { request, obscured, followResize } = options;
  const heights = new Map<string, number>();
  const failed = new Set<string>();
  const sources = new Map<string, string>();
  const mounted = new Map<string, string>();
  const listeners = new Set<() => void>();
  let scroll: HTMLElement | undefined;
  let messages: HTMLElement | undefined;
  let frame = 0;
  let busy = false;
  let again = false;
  let previous = '';

  const notify = () => {
    for (const listener of [...listeners]) listener();
  };

  function schedule() {
    if (!frame) frame = requestAnimationFrame(sync);
  }

  function result(id: string, height: unknown, didFail: unknown) {
    if (!sources.has(id)) return;
    if (didFail && !failed.has(id)) {
      failed.add(id);
      notify();
    }
    const size = Math.max(24, Math.min(12000, didFail ? 52 : Number(height)));
    if (Number.isFinite(size) && size !== heights.get(id)) {
      heights.set(id, size);
      notify();
      followResize();
      schedule();
    }
  }

  async function sync() {
    frame = 0;
    if (busy) {
      again = true;
      return;
    }
    const pages: (PageGeometry & { id: string; html?: string })[] = [];
    const next = new Map<string, string>();
    if (scroll && messages && !obscured() && !hasBlockingOverlay()) {
      const covers = [...tooltipRects(), ...coverRects()];
      const covered = (rect: Rect) => covers.some((cover) => overlaps(cover, rect));
      const viewport = scroll.getBoundingClientRect();
      for (const node of messages.querySelectorAll<HTMLElement>('[data-page-id]')) {
        const id = node.dataset.pageId as string;
        const source = sources.get(id);
        const geometry = visiblePage(node.getBoundingClientRect(), viewport);
        if (!geometry || source === undefined) continue;
        if (covered({ ...geometry, left: geometry.x, right: geometry.x + geometry.width, top: geometry.clipY, bottom: geometry.clipY + geometry.clipHeight }))
          continue;
        next.set(id, source);
        pages.push({ id, ...geometry });
      }
    }
    const signature = JSON.stringify(pages);
    if (previous === signature && [...next].every(([id, html]) => mounted.get(id) === html)) return;
    for (const page of pages) {
      if (mounted.get(page.id) !== next.get(page.id)) page.html = next.get(page.id);
    }
    busy = true;
    try {
      const answer = (await request('aux.pages', { pages })) as
        | { heights?: Record<string, number>; failed?: string[] }
        | undefined;
      previous = signature;
      mounted.clear();
      for (const [id, html] of next) mounted.set(id, html);
      for (const [id, height] of Object.entries(answer?.heights || {})) result(id, height, false);
      for (const id of answer?.failed || []) result(id, 52, true);
    } catch {
      for (const { id } of pages) result(id, 52, true);
    } finally {
      busy = false;
      if (again) {
        again = false;
        schedule();
      }
    }
  }

  return {
    schedule,
    result,
    /** A page slot is in the document, showing this source. Returns how to take it out. */
    register(id: string, source: string) {
      sources.set(id, source);
      schedule();
      return () => {
        if (sources.get(id) !== source) return;
        sources.delete(id);
        if (failed.delete(id)) notify();
        schedule();
      };
    },
    height: (id: string) => heights.get(id) ?? defaultPageHeight,
    failed: (id: string) => failed.has(id),
    subscribe(listener: () => void) {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
    /** Another chat is on screen: its pages start at their default height. */
    reset() {
      heights.clear();
      failed.clear();
      notify();
    },
    attach(elements: { scroll: HTMLElement; messages: HTMLElement }) {
      ({ scroll, messages } = elements);
      const observer = new ResizeObserver(() => {
        followResize();
        schedule();
      });
      for (const node of [scroll, messages]) observer.observe(node);
      scroll.addEventListener('scroll', schedule, { passive: true });
      window.addEventListener('resize', schedule);
      const unwatch = watchOverlays(schedule);
      schedule();
      const attached = scroll;
      return () => {
        observer.disconnect();
        attached.removeEventListener('scroll', schedule);
        window.removeEventListener('resize', schedule);
        unwatch();
        scroll = messages = undefined;
      };
    },
  };
}
