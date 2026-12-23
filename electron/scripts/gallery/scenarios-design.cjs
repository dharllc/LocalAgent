'use strict';

// Screens for the design pass across the three windows: each window at the smallest size
// it can be made, and the states that only exist since the windows share their parts (a
// menu's button pressed while its menu is open, a skill's link and its code's copy button
// in Settings). Entries are as in scenarios.cjs.
const { origin } = require('../../main/policy.cjs');
const { agent, assistant, call, chat, user } = require('./fixtures.cjs');
const { settings } = require('./settings-fixtures.cjs');
const { dashboard } = require('./analytics-fixtures.cjs');

// The pointer resting on the first link of a skill's instructions, once it is in view.
const pointAtLink = `{ const link = document.querySelector('[data-link]');
  link.scrollIntoView({ block: 'center' });
  link.dispatchEvent(new PointerEvent('pointermove', { bubbles: true, pointerType: 'mouse' })); }`;

const scenarios = [
  // The chat window at its minimum size: the toolbar's last items are in More, the
  // sidebar is narrow and the composer keeps its line.
  {
    name: 'chat-minimum',
    size: [520, 400],
    snapshot: agent({
      messages: [
        user('Make the reader throw instead of crashing on a bad URL.', { canEdit: false }),
        assistant('', {
          calls: [call('edit_file', 'Sources/Importer/Reader.swift', 'Done', { duration: '0.1 s' })],
        }),
        assistant('Done: the reader throws now.', { summary: '2 steps · 1 tool call · 3.1 s generating · 0.1 s in tools' }),
      ],
    }),
  },
  // A long folder name gives way before the model's name, which keeps both its ends:
  // with the inspector open, every toolbar item still has its words.
  {
    name: 'chat-toolbar-long-names',
    size: [1120, 560],
    snapshot: agent({
      modelTitle: 'Qwen3.6-35B-A3B-Instruct-2611-4bit-DWQ',
      folderName: 'quarterly-report-drafts-northwind-traders',
      inspectorOpen: true,
      messages: [user('Hello')],
    }),
  },
  {
    name: 'chat-toolbar-long-folder',
    size: [1120, 560],
    snapshot: agent({
      modelTitle: 'Parity-Beta-4bit',
      folderName: 'screens-work-LUhuov-quarterly-report-drafts',
      inspectorOpen: true,
      messages: [user('Hello')],
    }),
  },
  // Settings at its minimum size, on what has the most in a row.
  {
    name: 'settings-minimum-generation',
    surface: 'settings',
    size: [700, 440],
    snapshot: settings({ selectedTab: 'models' }),
    steps: ["click('fold-toggle', 0)", "document.querySelector('main').scrollTop = 160"],
  },
  // A skill's link says where it goes, and that a link opens from a chat.
  {
    name: 'settings-skill-link',
    surface: 'settings',
    size: [860, 660],
    snapshot: settings({ selectedTab: 'skills' }),
    // Two more beats after the pointer arrives: the tooltip waits half a second, then fades in.
    steps: ["document.querySelector('[data-testid=\"skill-detail\"]').scrollIntoView({ block: 'start' })", pointAtLink, '0', '0'],
  },
  // The skills folder's own menu: its button is pressed while the menu is open.
  {
    name: 'settings-skill-menu-open',
    surface: 'settings',
    size: [860, 420],
    snapshot: settings({ selectedTab: 'skills' }),
    steps: ["menu('skills-more')"],
  },
  // The chat window's plain chat with a model that is still loading, and its picker open.
  {
    name: 'chat-picker-open-loading',
    size: [900, 560],
    snapshot: chat({ loadingProgress: 0.42, messages: [user('Hello')] }),
    steps: ["click('model-trigger')"],
  },
  // Analytics at its minimum size with the select of the speed chart open.
  {
    name: 'analytics-minimum-select-open',
    entry: origin + '/analytics.html',
    ready: 'analytics',
    size: [800, 460],
    snapshot: dashboard(),
    answer: (command, _args, shown) => (command === 'analytics.snapshot' ? shown : null),
    steps: ["find('section-speed').scrollIntoView({ block: 'start' })", "menu('speed-model')"],
  },
];

module.exports = { scenarios };
