'use strict';

// How the packaged tests find and work the chat window's controls. Every control
// has a stable data-testid; tests name those and never a styling class.
const at = (testid, rest = '') => '[data-testid="' + testid + '"]' + rest;
const one = (selector) => 'document.querySelector(' + JSON.stringify(selector) + ')';
const has = (selector) => 'Boolean(' + one(selector) + ')';
const click = (selector) => one(selector) + '.click()';
// A Radix menu opens when its button is pressed, not when it is clicked.
const openMenu = (selector) =>
  one(selector) +
  ".dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, button: 0, pointerType: 'mouse' }))";
const setText = (selector, text) =>
  `{ const field = ${one(selector)}; field.focus(); field.value = ${JSON.stringify(text)};
     field.dispatchEvent(new Event('input', { bubbles: true })); }`;
// The buttons in `selector` that are not whole inside it, by name.
const cutOff = (selector) =>
  `(() => { const box = ${one(selector)}.getBoundingClientRect();
     return [...${one(selector)}.querySelectorAll('button')].filter((node) => {
       const { left, right, width } = node.getBoundingClientRect();
       return left < box.left - 0.5 || right > box.right + 0.5 || width < 24;
     }).map((node) => node.dataset.testid); })()`;
const pressEscape = "document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }))";

module.exports = { at, one, has, click, openMenu, setText, cutOff, pressEscape };
