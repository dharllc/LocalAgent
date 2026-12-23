'use strict';

// An agent's turn as the app really sends it: one response for each step of the tool loop,
// most of them a call with no words, each with its own thinking and measurements, and the
// turn's summary under the last. Entries are as in scenarios.cjs.
const { agent, assistant, call, inspector, meter, permission, user } = require('./fixtures.cjs');
const { picture } = require('./picture.cjs');

const step = (text, thinking, calls, stats) =>
  assistant(text, { thinking, calls, stats, canCopy: Boolean(text) });

const work = [
  step('', 'The crash is probably a force-try. Look at the folder first.', [
    call('list_files', 'Sources/Importer', 'Done', {
      duration: '12 ms',
      output: 'Importer.swift\nReader.swift\nRow.swift',
      arguments: [{ name: 'path', value: 'Sources/Importer' }],
    }),
  ], '47.9 tok/s · 0.6 s to first token · 41 tokens'),
  step('I’ll look at how the reader opens files.', 'Reader.swift is the one.', [
    call('read_file', 'Sources/Importer/Reader.swift', 'Done', { duration: '9 ms' }),
    call('search', 'try!', 'Done', { duration: '0.2 s' }),
  ], '48.8 tok/s · 0.3 s to first token · 66 tokens'),
  step('', 'One force-try, on line 14. Replace it and add an error.', [
    call('write_file', 'Sources/Importer/ReaderError.swift', 'Done', { duration: '14 ms' }),
    call('edit_file', 'Sources/Importer/Reader.swift', 'Done', { duration: '11 ms' }),
  ], '48.1 tok/s · 0.4 s to first token · 204 tokens'),
  step('Now I’ll run the tests.', 'Run the whole suite.', [
    call('run_command', 'swift test', 'Error', {
      duration: '21 s',
      output: 'error: missing return in instance method expected to return \'[Row]\'',
      arguments: [{ name: 'command', value: 'swift test' }],
    }),
  ], '47.2 tok/s · 0.5 s to first token · 38 tokens'),
  step('', 'The guard needs a throw, not a return.', [
    call('edit_file', 'Sources/Importer/Reader.swift', 'Done', { duration: '10 ms' }),
    call('run_command', 'swift test', 'Done', {
      duration: '19 s',
      output: 'Test run with 42 tests passed after 0.61 seconds.',
      arguments: [{ name: 'command', value: 'swift test' }],
    }),
  ], '48.0 tok/s · 0.4 s to first token · 122 tokens'),
];

const question = 'Make the reader throw instead of crashing on a bad URL, then run the tests.';
const answer = [
  'The reader now throws `ReaderError.notAFile` for anything that is not a file URL, and all 42 tests pass.',
  '- `Reader.swift`: the force-try on line 14 is a plain `try`, behind a check that the URL is a file.\n- `ReaderError.swift`: new, with the one case.',
].join('\n\n');

const done = assistant(answer, {
  thinking: 'Say what changed and that the tests pass.',
  stats: '48.2 tok/s · 0.4 s to first token · 96 tokens',
  summary: '6 steps · 8 tool calls · 14 s generating · 40 s in tools',
  canRegenerate: true,
});

const changed = inspector([
  ['Sources/Importer/Reader.swift', 'modified'],
  ['Sources/Importer/ReaderError.swift', 'created'],
]);

const kite = picture('img-kite');

// The chat's own row in the sidebar says how its run stands: working, unless told otherwise.
const row = (mark) =>
  agent().groups.map((group) => ({
    ...group,
    chats: group.chats.map((chat) => (chat.id === 'c-2' ? { id: chat.id, title: chat.title, type: chat.type, ...mark } : chat)),
  }));
const over = row();
const asking = row({ mark: 'Needs permission', markKind: 'needsPermission' });

const scenarios = [
  {
    // The case the app is used for most: an agent has finished, and this is what is left.
    name: 'agent-run',
    snapshot: agent({ groups: over, messages: [user(question, { canEdit: true }), ...work, done], inspector: changed, context: meter(18400, 262144) }),
  },
  {
    // Opened again: every step is where it was, and the call that failed shows why.
    name: 'agent-run-open',
    size: [1120, 1000],
    snapshot: agent({ groups: over, messages: [user(question, { canEdit: true }), ...work, done], inspector: changed, context: meter(18400, 262144) }),
    steps: ["click('run-toggle')", "click('tool-call-toggle', 5)"],
  },
  {
    name: 'agent-run-live',
    snapshot: agent({
      busy: true,
      composerPrompt: 'Queue a message',
      messages: [
        user(question),
        ...work.slice(0, 3),
        assistant('Now I’ll run the tests.', {
          stats: undefined,
          thinking: 'Run the whole suite.',
          calls: [call('run_command', 'swift test', 'Running', { arguments: [{ name: 'command', value: 'swift test' }] })],
        }),
      ],
      inspector: changed,
      context: meter(12100, 262144),
    }),
  },
  {
    // The model asks in the middle of a run: the one thing on the page with a box round it.
    name: 'agent-run-permission',
    snapshot: agent({
      groups: asking,
      busy: true,
      notice: 'The model is waiting for your decision above.',
      composerPrompt: 'Queue a message',
      messages: [
        user(question),
        ...work.slice(0, 2),
        assistant('', {
          stats: undefined,
          canCopy: false,
          thinking: 'One force-try, on line 14.',
          calls: [
            call('edit_file', 'Sources/Importer/Reader.swift', 'Needs permission', {
              permission: permission('diff', {
                title: 'Change this file?',
                subject: 'Sources/Importer/Reader.swift',
                summary: '+2 −1 lines',
                explanation:
                  'The model will change files and run commands in ~/Developer/importer without asking. Commands are not confined to that folder.',
                alwaysLabel: 'Always Allow in This Folder',
                lines: [
                  { kind: 'fileHeader', text: '--- a/Sources/Importer/Reader.swift' },
                  { kind: 'fileHeader', text: '+++ b/Sources/Importer/Reader.swift' },
                  { kind: 'hunkHeader', text: '@@ -12,5 +12,6 @@' },
                  { kind: 'context', text: ' func read(_ url: URL) throws -> [Row] {' },
                  { kind: 'removed', text: '-    let data = try! Data(contentsOf: url)' },
                  { kind: 'added', text: '+    guard url.isFileURL else { throw ReaderError.notAFile(url) }' },
                  { kind: 'added', text: '+    let data = try Data(contentsOf: url)' },
                  { kind: 'context', text: '     return try decoder.decode([Row].self, from: data)' },
                  { kind: 'context', text: ' }' },
                ],
                truncated: false,
              }),
            }),
          ],
        }),
      ],
      context: meter(9800, 262144),
    }),
  },
  {
    // A finished run whose steps made a picture: the picture stays when the steps fold.
    name: 'agent-run-image',
    size: [1120, 900],
    snapshot: agent({
      groups: over,
      messages: [
        user('Draw a bright red diamond kite over a beach, wide, and save the prompt you used to prompts.md.'),
        assistant('', {
          stats: '16.0 tok/s · 0.5 s to first token · 58 tokens',
          thinking: 'Make the picture first.',
          canCopy: false,
          calls: [
            call('generate_image', 'A bright red diamond kite flying over a wide beach, low horizon, late afternoon light', 'Done', {
              duration: '24 s',
              images: [kite.row],
            }),
          ],
        }),
        assistant('', {
          stats: '16.2 tok/s · 0.4 s to first token · 44 tokens',
          canCopy: false,
          calls: [call('write_file', 'prompts.md', 'Done', { duration: '8 ms' })],
        }),
        assistant('Here is the kite. I kept the horizon low so the sky has room, and the prompt is in `prompts.md`.', {
          stats: '16.1 tok/s · 0.4 s to first token · 31 tokens',
          summary: '3 steps · 2 tool calls · 9.1 s generating · 24 s in tools',
          canRegenerate: true,
        }),
      ],
    }),
    answers: { toolImage: () => kite.full() },
  },
];

module.exports = { scenarios };
