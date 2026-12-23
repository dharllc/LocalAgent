import { useEffect, useState, useSyncExternalStore, type RefObject } from 'react';

/** The width of an element as it is laid out, or `fallback` until that is known. */
export function useWidth(element: RefObject<HTMLElement | null>, fallback: number): number {
  const [width, setWidth] = useState(fallback);
  useEffect(() => {
    const node = element.current;
    if (!node) return;
    const measure = () => {
      const next = Math.round(node.getBoundingClientRect().width);
      if (next > 0) setWidth(next);
    };
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(node);
    return () => observer.disconnect();
  }, [element]);
  return width;
}

const reducedMotion = () =>
  typeof matchMedia === 'function' ? matchMedia('(prefers-reduced-motion: reduce)') : undefined;

function followReducedMotion(listener: () => void) {
  const query = reducedMotion();
  query?.addEventListener('change', listener);
  return () => query?.removeEventListener('change', listener);
}

/** The reader asked the system for less motion: charts are drawn in place, not grown. */
export function useReducedMotion(): boolean {
  return useSyncExternalStore(followReducedMotion, () => Boolean(reducedMotion()?.matches));
}
