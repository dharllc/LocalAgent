'use strict';

// Copy Trace (docs/spec/trace-export.md): the item in a sidebar row's menus, which copies at
// once, and the line across the conversation that says how the last copy went. The shape
// of an entry is described in scenarios.cjs.
const { assistant, chat, user } = require('./fixtures.cjs');

const messages = [
  user('Compare the readings 18, 21, and 24.'),
  assistant('The mean of the three readings is **21**, and they rise by 3 each time.'),
];
const told = (tone, text) => ({ busy: false, notice: { tone, text } });
const rightClick = (id, index = 0) =>
  `{ const node = find('${id}', ${index}); const box = node.getBoundingClientRect();
     node.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true, button: 2,
       clientX: box.left + box.width / 2, clientY: box.top + box.height / 2 })); }`;

const scenarios = [
  {
    name: 'trace-row-menu',
    snapshot: chat({ messages }),
    steps: ["hover('chat-row', 1)", "menu('chat-row-menu', 1)"],
  },
  {
    name: 'trace-context-menu',
    snapshot: chat({ messages }),
    steps: [rightClick('chat-row', 4)],
  },
  {
    name: 'trace-copied',
    snapshot: chat({
      messages,
      trace: told('info', 'Copied the trace of “Averaging sensor readings in Swift”: 412 messages, 3.4 MB.'),
    }),
  },
  {
    name: 'trace-nothing-saved',
    snapshot: chat({
      messages,
      trace: told(
        'warning',
        'There is no saved conversation to make a trace of: the chat has no messages yet, or it was deleted.'
      ),
    }),
  },
  {
    name: 'trace-failed',
    snapshot: chat({ messages, trace: told('error', 'The chat could not be read, so its trace was not made.') }),
  },
  {
    // While a trace is made, the window's trace items are off.
    name: 'trace-busy',
    snapshot: chat({ messages, trace: { busy: true, notice: { tone: 'info', text: 'Preparing the trace…' } } }),
    steps: ["hover('chat-row', 0)", "menu('chat-row-menu', 0)"],
  },
];

module.exports = { scenarios };
