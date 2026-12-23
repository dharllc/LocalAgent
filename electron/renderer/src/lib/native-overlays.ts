// One part of a chat window is a native view laid over the page: the page of an HTML
// block, shown by the app's isolated WebKit viewer. Nothing drawn by Chromium can appear
// in front of it, so it is hidden while a popover, menu or dialog is open.
//
// Radix portals everything it floats into <body>, beside #root. That is the test:
// any element in <body> other than the app is covering the window. No component has
// to announce itself, and one added later is counted without being named here.

const isTooltip = (node: Element) => node.querySelector('[role="tooltip"], [data-slot="tooltip-content"]');

function floating(document: Document): Element[] {
  return [...document.body.children].filter(
    (node) => node.id !== 'root' && !['SCRIPT', 'STYLE', 'LINK'].includes(node.tagName)
  );
}

/** A popover, menu or dialog is open, or is still animating out. */
export function hasBlockingOverlay(document: Document = window.document): boolean {
  return floating(document).some((node) => !isTooltip(node) && !node.hasAttribute('data-radix-focus-guard'));
}

/** Tooltips cover only what they touch: a native view is hidden just while one overlaps it. */
export function tooltipRects(document: Document = window.document): DOMRect[] {
  return floating(document)
    .filter(isTooltip)
    .map((node) => (node.firstElementChild ?? node).getBoundingClientRect());
}

/**
 * Parts of the app's own page that can come to lie over the transcript (the inspector, in
 * a window too narrow to hold it beside the conversation). They mark themselves with
 * `data-native-cover`; a native view is hidden while one of them overlaps it.
 */
export function coverRects(document: Document = window.document): DOMRect[] {
  return [...document.querySelectorAll('[data-native-cover]')]
    .map((node) => node.getBoundingClientRect())
    .filter((rect) => rect.width > 0 && rect.height > 0);
}

export function watchOverlays(onChange: () => void, document: Document = window.document) {
  const observer = new MutationObserver(onChange);
  observer.observe(document.body, { childList: true });
  return () => observer.disconnect();
}
