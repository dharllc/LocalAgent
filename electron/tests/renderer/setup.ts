import { cleanup } from '@testing-library/react';
import { afterEach } from 'vitest';

// What Radix asks of a browser that jsdom does not have.
class Observer {
  observe() {}
  unobserve() {}
  disconnect() {}
}
globalThis.ResizeObserver ??= Observer as unknown as typeof ResizeObserver;
Element.prototype.scrollIntoView ??= () => {};
Element.prototype.hasPointerCapture ??= () => false;
Element.prototype.setPointerCapture ??= () => {};
Element.prototype.releasePointerCapture ??= () => {};
// jsdom has no object URLs. A test that plays a video gives them a fake of its own
// (vi.spyOn), which is put back after it.
URL.createObjectURL ??= () => {
  throw new Error('jsdom makes no object URLs: give the test a fake one');
};
URL.revokeObjectURL ??= () => {};
globalThis.PointerEvent ??= class extends MouseEvent {
  pointerType: string;
  constructor(type: string, init: PointerEventInit = {}) {
    super(type, init);
    this.pointerType = init.pointerType ?? 'mouse';
  }
} as unknown as typeof PointerEvent;
(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

afterEach(() => {
  cleanup();
  document.getElementById('root')?.remove();
  document.documentElement.className = '';
});
