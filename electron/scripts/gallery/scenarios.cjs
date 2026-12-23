'use strict';

// The screens the gallery draws. To add one, add an entry here:
//
//   name      the PNG's name (light and dark are both drawn unless `themes` says otherwise)
//   snapshot  what the window shows: chat({ ... }) or agent({ ... }) from fixtures.cjs
//   size      [width, height] of the window, 1120 by 740 if left out
//   steps     what to do once it has drawn, as page scripts. `click('testid')`,
//             `menu('testid')` (a Radix menu opens on pointer-down), `type('testid', text)`,
//             `hover('testid')`, `command('name')` (a menu command from the app) and
//             `key('Escape')` are there to use.
//   previews  (attachment id) => what `attachmentPreview` answers
//   fails     commands that fail, to show an error
//   answers   { command: (args) => what the app answers }, for anything not answered below
//   ready     the test id that says the window has drawn, if not the composer
//   settle    milliseconds to wait before the picture is taken, 350 if left out
const { agent, assistant, call, chat, file, inspector, meter, models, permission, thumbnail, user } = require('./fixtures.cjs');

const answer = [
  '## Comparing the measurements',
  'The three readings average **21**. Each successive reading increases by three, so the series is *linear* and the mean equals the middle value. See the [Swift documentation](https://docs.swift.org/) for `reduce`.',
  ['| Sample | Reading | Change |', '| :--- | ---: | ---: |', '| A | 18 | n/a |', '| B | 21 | +3 |', '| C | 24 | +3 |'].join('\n'),
  'In Swift, keep the samples as numbers and divide their sum by the sample count:',
  [
    '```swift',
    '// The mean of a list of readings.',
    'let readings = [18.0, 21.0, 24.0]',
    'let mean = readings.reduce(0, +) / Double(readings.count)',
    'print("Mean: \\(mean)")',
    '```',
  ].join('\n'),
  'A few things to keep in mind:',
  ['- An empty array divides by zero: guard against it.', '- Use `Double`, not `Int`, or the result is truncated.', '1. Sum the readings.', '2. Divide by the count.'].join('\n'),
  '> The median is a better summary when a sensor occasionally reports an outlier.',
].join('\n\n');

const diff = [
  { kind: 'fileHeader', text: '--- a/Sources/Importer/Reader.swift' },
  { kind: 'fileHeader', text: '+++ b/Sources/Importer/Reader.swift' },
  { kind: 'hunkHeader', text: '@@ -12,7 +12,9 @@' },
  { kind: 'context', text: ' func read(_ url: URL) throws -> [Row] {' },
  { kind: 'removed', text: '-    let data = try! Data(contentsOf: url)' },
  { kind: 'added', text: '+    guard url.isFileURL else { throw ReaderError.notAFile(url) }' },
  { kind: 'added', text: '+    let data = try Data(contentsOf: url)' },
  { kind: 'context', text: '     return try decoder.decode([Row].self, from: data)' },
  { kind: 'context', text: ' }' },
  { kind: 'note', text: '\\ No newline at end of file' },
];

const agentTurn = [
  user('Make the reader throw instead of crashing on a bad URL, then run the tests.', { canEdit: false }),
  assistant('I’ll look at how the reader opens files first.', {
    thinking: 'The crash is probably a force-try. Read the file, then propose an edit.',
    stats: undefined,
    canCopy: true,
    calls: [
      call('list_files', 'Sources/Importer', 'Done', {
        output: 'Reader.swift\nRow.swift\nImporter.swift',
        arguments: [{ name: 'path', value: 'Sources/Importer' }],
      }),
      call('read_file', 'Sources/Importer/Reader.swift', 'Done', { duration: '0.1 s' }),
      call('search', 'try!', 'Error', {
        arguments: [
          { name: 'pattern', value: 'try!' },
          { name: 'path', value: 'Sources' },
        ],
        output: 'The search timed out after 30 s.',
      }),
    ],
  }),
];

const manyModels = [
  ...models,
  ...Array.from({ length: 18 }, (_, index) => ({
    ...models[2],
    id: 'm-more-' + index,
    repoID: 'mlx-community/example-model-' + (index + 1) + '-4bit',
    name: 'Example Model ' + (index + 1),
  })),
];

// An agent in the middle of a turn, with something typed to queue.
const working = {
  busy: true,
  canQueue: true,
  composerPrompt: 'Queue a message',
  draft: 'Then add a test for it.',
  messages: [
    user('Which files in the importer still use a force-try?'),
    assistant('', {
      stats: undefined,
      canCopy: false,
      calls: [
        call('run_command', "grep -rn 'try!' Sources/Importer Sources/Exporter Tests | sort | head -50", 'Running', {
          arguments: [
            { name: 'command', value: "grep -rn 'try!' Sources/Importer Sources/Exporter Tests | sort | head -50" },
            { name: 'timeout', value: '30' },
          ],
        }),
      ],
    }),
  ],
};

const scenarios = [
  {
    name: 'empty-chat',
    snapshot: chat({ title: 'New Chat', chatID: 'c-new', canSend: false }),
  },
  {
    name: 'empty-agent',
    snapshot: agent({
      chatID: 'c-new',
      title: 'New Chat',
      context: meter(2300, 262144),
    }),
  },
  {
    name: 'no-models',
    snapshot: chat({
      chatID: 'c-new',
      title: 'New Chat',
      models: [],
      selectedModel: undefined,
      modelTitle: 'No Models',
      context: undefined,
      canAttach: false,
      composerPrompt: 'Add a model to start chatting',
      notice: 'No model is selected.',
      noModels: {
        folders: ['~/.cache/huggingface/hub', '~/Models'],
        exampleCommand: 'hf download mlx-community/Qwen3-4B-Instruct-2507-4bit',
      },
    }),
  },
  {
    name: 'models-disabled',
    snapshot: chat({
      emptyState: 'noModels', models: [], selectedModel: undefined, modelTitle: 'Choose Model',
      noModels: { folders: [], exampleCommand: '', disabledNotice: 'Enable a chat model in Settings > Models.' },
    }),
  },
  {
    name: 'transcript',
    size: [1120, 1500],
    snapshot: chat({
      canSend: true,
      draft: 'And the median?',
      hasChatSettings: true,
      messages: [
        user('Compare the readings 18, 21, and 24. Show me how to average them in Swift.', {
          attachments: [file('readings.csv', '412 bytes · about 103 tokens'), file('bench.png', '1.2 MB', { image: thumbnail })],
        }),
        assistant(answer, {
          thinking:
            'Three evenly spaced values, so the mean is the middle one: 21.\nShow the arithmetic, then a short Swift snippet with reduce.',
          showsThinking: true,
          contextMarkerHere: true,
        }),
        user('Now do the same for an empty list.', { canEdit: true }),
        assistant('', {
          stats: undefined,
          detail: [],
          canCopy: false,
          canRegenerate: true,
          error: 'The model ran out of memory while generating. Close other apps or choose a smaller model.',
        }),
      ],
      footer: { kind: 'error', text: 'The model could not be loaded: its weights file is incomplete.', label: 'Retry', action: 'retry' },
      context: meter(14100, 262144),
    }),
  },
  {
    name: 'streaming',
    snapshot: chat({
      busy: true,
      canQueue: false,
      composerPrompt: 'Queue a message',
      messages: [
        user('Explain actor reentrancy in two paragraphs.'),
        assistant(
          'An actor runs one piece of work at a time, but **it can be re-entered at every `await`**. While one call is suspended, another may run and change the actor’s state, so',
          {
            streaming: true,
            status: 'streaming',
            stats: undefined,
            speed: '51.3 tok/s',
            canCopy: false,
            thinking: 'Keep it to two paragraphs. Lead with the surprising part.',
          }
        ),
      ],
      context: meter(1830, 262144),
    }),
  },
  {
    // Sent, and the model has nothing to show yet: the line in the response's place.
    name: 'reading-prompt',
    snapshot: chat({
      busy: true,
      canQueue: false,
      composerPrompt: 'Queue a message',
      messages: [
        user('What is this a picture of?', {
          attachments: [file('Screenshot 2026-11-22 at 8.16.41 AM.png', '294 KB', { image: thumbnail })],
        }),
      ],
      footer: { kind: 'reading', text: 'Reading the prompt…', progressLabel: 'Reading the prompt' },
      context: meter(3171, 262144),
    }),
  },
  {
    // A later step of an agent's turn reading what its tool gave back, far enough in to
    // say how far it has got.
    name: 'reading-prompt-progress',
    snapshot: agent({
      busy: true,
      canQueue: false,
      composerPrompt: 'Queue a message',
      messages: [
        user('Summarize the product overview.'),
        assistant('', { stats: undefined, canCopy: false, calls: [call('read_file', 'docs/spec/overview.md', 'Done')] }),
      ],
      footer: { kind: 'reading', text: 'Reading the prompt… 45%', progress: 0.45, progressLabel: 'Reading the prompt' },
      context: meter(7402, 262144),
    }),
  },
  {
    name: 'agent-chat',
    size: [1280, 800],
    snapshot: agent({
      inspectorOpen: true,
      inspector: inspector([
        ['Sources/Importer/Reader.swift', 'modified'],
        ['Sources/Importer/ReaderError.swift', 'created'],
      ]),
      messages: [
        ...agentTurn,
        assistant('', {
          calls: [
            call('edit_file', 'Sources/Importer/Reader.swift', 'Done', { duration: '0.1 s' }),
            call('run_command', 'swift test', 'Done', { duration: '14.2 s', output: 'Test Suite passed: 42 tests, 0 failures' }),
            call('create_issue', '{"title":"Reader crashes on bad URL"}', 'Denied', { server: 'github' }),
          ],
        }),
        assistant('The reader now throws `ReaderError.notAFile` for anything that is not a file URL, and all 42 tests pass.', {
          summary: '3 steps · 6 tool calls · 12 s generating · 45 s in tools',
          canRegenerate: true,
        }),
      ],
      canSend: false,
      context: meter(201400, 262144, 'warning'),
      permissionMode: 'alwaysAllow',
      permissionLabel: 'Always Allow',
    }),
    steps: ["click('run-toggle')", "click('tool-call-toggle', 0)"],
  },
  {
    name: 'permission-diff',
    snapshot: agent({
      busy: true,
      notice: 'The model is waiting for your decision above.',
      composerPrompt: 'Queue a message',
      messages: [
        ...agentTurn,
        assistant('', {
          stats: undefined,
          canCopy: false,
          calls: [
            call('edit_file', 'Sources/Importer/Reader.swift', 'Needs permission', {
              permission: permission('diff', {
                title: 'Change this file?',
                subject: 'Sources/Importer/Reader.swift',
                summary: '+2 −1 lines',
                explanation: 'Changes and commands in this folder are no longer asked about. You can switch back to Ask at any time.',
                alwaysLabel: 'Always Allow in This Folder',
                lines: diff,
                truncated: false,
              }),
            }),
          ],
        }),
      ],
    }),
  },
  {
    name: 'permission-command',
    snapshot: agent({
      busy: true,
      notice: 'The model is waiting for your decision above.',
      composerPrompt: 'Queue a message',
      messages: [
        user('Clean the build folder and run the tests.'),
        assistant('I’ll remove the old build products first.', {
          stats: undefined,
          calls: [
            call('run_command', 'rm -rf .build && swift test', 'Needs permission', {
              arguments: [{ name: 'command', value: 'rm -rf .build && swift test' }],
              permission: permission('command', {
                title: 'Run this command?',
                subject: '~/Developer/importer',
                summary: 'Stops after 2 minutes',
                explanation: 'Changes and commands in this folder are no longer asked about. You can switch back to Ask at any time.',
                alwaysLabel: 'Always Allow in This Folder',
                detail: 'rm -rf .build && swift test',
              }),
            }),
          ],
        }),
      ],
    }),
  },
  {
    name: 'model-picker',
    snapshot: chat({ loadingProgress: 0.42, modelTitle: 'Qwen3.6 35B A3B' }),
    steps: ["command('chooseModel')"],
  },
  {
    name: 'model-picker-search',
    themes: ['light'],
    snapshot: chat(),
    steps: ["command('chooseModel')", "type('model-search', 'zzz')"],
  },
  // More models than fit, in a new chat, where the message box is in the middle of the window,
  // and in a window that is hardly taller than the list: the search and the footer stay.
  { name: 'model-picker-long', themes: ['light'], snapshot: chat({ models: manyModels }), steps: ["click('model-trigger')"] },
  {
    name: 'model-picker-long-short-window',
    themes: ['light'],
    size: [1120, 400],
    snapshot: chat({ models: manyModels }),
    steps: ["click('model-trigger')"],
  },
  { name: 'session-menu', snapshot: agent(), steps: ["menu('session-trigger')"] },
  {
    name: 'servers-menu',
    snapshot: agent({ hasFailedServer: true, serversLabel: '2 Servers' }),
    steps: ["menu('tools-trigger')"],
  },
  { name: 'permission-menu', snapshot: agent(), steps: ["menu('permission-trigger')"] },
  {
    name: 'queue-attachments',
    snapshot: chat({
      busy: true,
      canQueue: true,
      canSend: false,
      draft: 'One more thing: keep it under 200 words.',
      composerPrompt: 'Queue a message',
      queueTitle: '3 messages queued, paused',
      queuePaused: true,
      queue: [
        { id: 'q-1', text: 'Now make it rhyme.' },
        { id: 'q-2', text: 'Translate it into French, keeping the metre as close to the original as you can.', note: '2 files' },
        { id: 'q-3', text: 'Summarize all of that in five words.' },
      ],
      attachments: [
        file('notes.txt', '3 KB · about 760 tokens'),
        file('screenshot.png', '840 KB', { image: thumbnail }),
        file('a-very-long-file-name-that-needs-truncating-in-the-chip.pdf', '2.1 MB · about 18,400 tokens'),
      ],
      attachmentReading: true,
      // The app says a refused file in both: it is what the chat waits for, and can be put away.
      notice: 'archive.zip could not be attached: it is not a text file, a PDF or an image.',
      attachmentNotice: 'archive.zip could not be attached: it is not a text file, a PDF or an image.',
      messages: [
        user('Write a short poem about autumn.'),
        assistant('Leaves let go without complaint,\nthe year exhaling, slow and faint.', { stats: undefined, speed: '44.0 tok/s', streaming: true }),
      ],
      context: meter(238000, 262144, 'critical'),
    }),
  },
  {
    name: 'edit-mode',
    snapshot: (() => {
      const question = user('Compare the readings 18, 21, and 24.', { canEdit: true });
      const attached = file('readings.csv', '412 bytes · about 103 tokens');
      return chat({
        messages: [question, assistant('They average 21.', { canRegenerate: true })],
        editingID: question.id,
        editDraft: 'Compare the readings 18, 21, 24 and 90, and say which one looks wrong.',
        editAttachments: [attached],
        editNotice: 'Resending replaces the response below.',
        canCommitEdit: true,
        context: meter(1200, 262144),
      });
    })(),
  },
  {
    name: 'banners',
    snapshot: agent({
      storageError: 'This chat could not be saved. The disk may be full.',
      toolError: 'The working folder is no longer in place.',
      offersFolderChoice: true,
      serverProblems: [{ id: 's-2', text: 'github is not available. The server exited with status 1.' }],
      messages: [user('Carry on.'), assistant('I can’t reach the working folder any more.')],
    }),
    fails: ['aux.analytics'],
    steps: ["click('analytics-button')"],
  },
  {
    name: 'confirm-dialog',
    snapshot: agent({
      alwaysTitle: 'Always allow changes in this folder?',
      alwaysConfirm:
        'The model will change files and run commands in ~/Developer/importer without asking. You can switch back to Ask at any time.',
      messages: agentTurn,
    }),
  },
  {
    name: 'attachment-preview',
    themes: ['light'],
    snapshot: chat({
      messages: [
        user('What is in this file?', { attachments: [file('readings.csv', '412 bytes · about 103 tokens')] }),
        assistant('Three readings: 18, 21 and 24.'),
      ],
    }),
    steps: ["click('attachment-open')"],
    previews: (id) => ({ id, name: 'readings.csv', detail: '412 bytes', kind: 'text', text: 'sample,reading\nA,18\nB,21\nC,24\n' }),
  },
  {
    // A file still being read, with the button that stops reading it.
    name: 'attachments-reading',
    snapshot: chat({
      messages: [user('Compare the readings 18, 21, and 24.'), assistant('They average 21.')],
      attachments: [file('readings.csv', '412 bytes · about 103 tokens')],
      attachmentReading: true,
      canSend: false,
      draft: 'And what does this report say?',
    }),
    steps: ["hover('attachments-stop-reading')"],
  },
  {
    name: 'context-meter',
    themes: ['dark'],
    snapshot: chat({ messages: [user('Hello'), assistant('Hello! How can I help?')], context: meter(201400, 262144, 'warning') }),
    steps: ["click('context-meter')"],
  },
  {
    // Typing paused, and the model counted the prompt the next message would be sent with.
    name: 'context-meter-counted',
    snapshot: chat({
      messages: [user('Hello'), assistant('Hello! How can I help?')],
      draft: 'Summarize the attached report in three bullet points.',
      context: meter(18432, 262144, 'normal', { next: true }),
    }),
    steps: ["click('context-meter')"],
  },
  {
    name: 'stats-and-tooltip',
    themes: ['light'],
    snapshot: chat({ messages: [user('Hello'), assistant('Hello! How can I help?', { canRegenerate: true })] }),
    steps: ["click('message-stats')"],
  },
  {
    // The pointer over the user's own message: its edit and copy buttons show.
    name: 'user-message-actions',
    snapshot: chat({
      messages: [
        user(
          'Compare the readings 18, 21, and 24, and show me how to average them in Swift. Keep the example short enough to paste into a playground.',
          { canEdit: true }
        ),
        assistant('They average **21**. Each reading is three more than the one before, so the mean is the middle value.', {
          canRegenerate: true,
        }),
      ],
    }),
    steps: ["hover('message-copy')"],
  },
  {
    name: 'anonymous',
    themes: ['dark'],
    size: [760, 740],
    snapshot: chat({
      anonymous: true,
      title: 'Zero Retention Chat',
      groups: [],
      chatID: 'c-anon',
      explanation: 'Closing this window discards the conversation. Local usage metrics remain.',
      messages: [user('Draft a resignation letter. Keep it kind.'), assistant('Here is a short, warm draft you can adapt:\n\n> Dear Sam,\n> After a lot of thought, I have decided to move on…')],
    }),
  },
  {
    name: 'anonymous-empty',
    themes: ['dark'],
    size: [760, 740],
    snapshot: chat({
      anonymous: true,
      title: 'Zero Retention Chat',
      groups: [],
      chatID: 'c-anon',
      explanation: 'Closing this window discards the conversation. Local usage metrics remain.',
    }),
  },
  { name: 'changelog', snapshot: chat(), steps: ["click('sidebar-version')"] },
  {
    name: 'narrow',
    size: [520, 620],
    snapshot: agent({
      messages: [...agentTurn],
      canSend: true,
      draft: 'Looks good.',
    }),
  },
  // The most the message box's line ever holds, in the smallest window: every button is whole.
  {
    name: 'narrow-working',
    size: [520, 540],
    snapshot: agent({ ...working, context: meter(238000, 262144, 'critical') }),
    steps: ["click('tool-call-toggle')"],
  },
  {
    // A model that does not say how long its context window is: the meter is words.
    name: 'narrow-working-no-limit',
    themes: ['light'],
    size: [520, 540],
    snapshot: agent({
      ...working,
      permissionMode: 'alwaysAllow',
      permissionLabel: 'Always Allow',
      context: {
        label: 'about 123,456 tokens',
        level: 'normal',
        detail: [{ label: 'In use', value: 'about 123,456 tokens' }],
        notes: ['The size of this model’s context window is not known.'],
      },
    }),
  },
  {
    name: 'sidebar-collapsed',
    snapshot: chat({
      messages: [user('Compare the readings 18, 21, and 24.'), assistant(answer)],
      contextMarker: undefined,
    }),
    steps: ["command('toggleSidebar')"],
  },
  {
    name: 'sidebar-states',
    themes: ['light'],
    snapshot: chat({ groups: [], sidebarEmpty: 'No chats match “zebra”.', sidebarError: 'The chat list could not be read.' }),
  },
];

// Skills, generated images, the inspector and the chat's own settings (scenarios-parity.cjs).
scenarios.push(...require('./scenarios-parity.cjs').scenarios);
// Generated videos (scenarios-video.cjs).
scenarios.push(...require('./scenarios-video.cjs').scenarios);
// Whole turns of an agent, step by step (scenarios-runs.cjs).
scenarios.push(...require('./scenarios-runs.cjs').scenarios);
// Copy Trace (scenarios-trace.cjs).
scenarios.push(...require('./scenarios-trace.cjs').scenarios);

// A context marker sits above the first message the model is still sent.
for (const scenario of scenarios) {
  const marked = scenario.snapshot.messages.find((message) => message.contextMarkerHere);
  if (marked) scenario.snapshot.contextMarker = marked.id;
}

module.exports = { scenarios };
