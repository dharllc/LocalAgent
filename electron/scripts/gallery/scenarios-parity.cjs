'use strict';

// The screens that came with parity with the former SwiftUI chat window: skills,
// generated images, the inspector, this chat's generation settings, and the fields the
// window draws one by one (tool icons, picker capsules, server marks, start pages). The shape
// of an entry is described in scenarios.cjs. One more key is used here:
//
//   answers   { command: (args) => what the app answers }, for a command a scenario needs
const { agent, assistant, call, chat, file, inspector, meter, model, models, permission, skills, thumbnail, user } = require('./fixtures.cjs');
const { chatSettings, own } = require('./parity-fixtures.cjs');
const { picture } = require('./picture.cjs');

const kite = picture('img-kite');
const pictures = { toolImage: () => kite.full() };
const rightClick = (id, index = 0) =>
  `{ const node = find('${id}', ${index}); const box = node.getBoundingClientRect();
     node.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true, button: 2,
       clientX: box.left + Math.min(box.width / 2, 180), clientY: box.top + Math.min(box.height / 2, 90) })); }`;

const skillFile = [
  '---',
  'name: release-notes',
  'description: Writes release notes from the commits since the last tag.',
  '---',
  '',
  '# Release notes',
  '',
  '1. Run `scripts/collect.sh` to list the commits since the last tag.',
  '2. Group them under Added, Changed and Fixed.',
  '3. Write one line a reader would understand for each. Leave out refactors.',
  '4. Fill in `templates/notes.md` and show it before saving anything.',
];

const imageTurn = [
  user('Draw a bright red diamond kite over a beach, wide.'),
  assistant('Here is the kite. I kept the horizon low so the sky has room.', {
    stats: undefined,
    calls: [
      call('generate_image', 'A bright red diamond kite flying over a wide beach, low horizon, late afternoon light', 'Done', {
        duration: '24 s',
        arguments: [
          { name: 'prompt', value: 'A bright red diamond kite flying over a wide beach, low horizon, late afternoon light' },
          { name: 'shape', value: 'landscape' },
        ],
        output:
          'One landscape image (1344 by 768 pixels) was made from your prompt and is shown to the user in the chat.',
        images: [kite.row],
      }),
    ],
  }),
];

// The same turn with its picture hidden.
const hiddenTurn = [
  imageTurn[0],
  {
    ...imageTurn[1],
    calls: imageTurn[1].calls.map((made) => ({
      ...made,
      images: made.images.map(({ thumbnail: _thumbnail, ...image }) => ({ ...image, hidden: true })),
    })),
  },
];

const pickerModels = [
  models[0],
  model({
    id: 'm-inkling',
    repoID: 'local/Inkling-2-Mini-8bit',
    name: 'Inkling 2 Mini',
    detail: '8-bit · 4.1 GB',
    badges: ['Images'],
  }),
  model({
    id: 'm-base',
    repoID: 'mlx-community/Mistral-Small-Base-4bit',
    name: 'Mistral Small Base',
    detail: '4-bit · 13.2 GB',
    badges: ['Completion only', 'No tools'],
    sessionNotice: 'Cannot be used in this chat: its chat template has no tool support.',
  }),
  model({
    id: 'm-tight',
    repoID: 'mlx-community/Qwen3.6-72B-4bit',
    name: 'Qwen3.6 72B',
    detail: '4-bit · 41.8 GB',
    memoryWarning: { fit: 'tight', summary: 'A tight fit: about 44 GB of this Mac’s 64 GB.' },
  }),
  model({
    id: 'm-big',
    repoID: 'mlx-community/Llama-4-90B-8bit',
    name: 'Llama 4 90B',
    detail: '8-bit · 96 GB',
    badges: ['Images'],
    memoryWarning: { fit: 'tooLarge', summary: 'Too large: needs about 99 GB, and this Mac has 64 GB.' },
  }),
  model({
    id: 'm-flux',
    repoID: 'black-forest-labs/FLUX.2-klein-4B',
    name: 'black-forest-labs/FLUX.2-klein-4B',
    detail: '16 GB',
    imageModel: true,
    unavailableReason: 'An image model. The agent’s generate_image tool uses it.',
  }),
  model({
    id: 'm-partial',
    repoID: 'mlx-community/gemma-4-27b-it-8bit',
    name: 'Gemma 4 27B',
    detail: '9.3 GB',
    unavailableReason: 'Download incomplete',
  }),
];

const everyRow = [
  call('list_files', 'Sources/Importer', 'Done'),
  call('read_file', 'Sources/Importer/Reader.swift', 'Done', { duration: '0.1 s' }),
  call('search', 'try!', 'Error', { output: 'The search timed out after 30 s.' }),
  call('write_file', 'Sources/Importer/ReaderError.swift', 'Denied'),
  call('edit_file', 'Sources/Importer/Reader.swift', 'Stopped'),
  call('run_command', 'swift test --filter ImporterTests', 'Running'),
  call('use_skill', 'release-notes: templates/notes.md', 'Done', { duration: '0.1 s' }),
  call('save_skill', 'tools/release-notes', 'Waiting'),
  call('remove_skill', 'old-notes', 'No result'),
  call('create_issue', '{"title":"Reader crashes on a bad URL","labels":["bug"]}', 'Done', { server: 'github', duration: '1.4 s' }),
  call('summon', 'whatever this is', 'Error', { output: 'The model asked for a tool this app does not have.' }),
];

const scenarios = [
  {
    name: 'skills-menu',
    snapshot: agent({ messages: [user('Write the release notes for 0.8.'), assistant('I’ll follow the release-notes skill.')] }),
    steps: ["menu('tools-trigger')"],
  },
  {
    name: 'skills-menu-no-folder',
    themes: ['light'],
    snapshot: agent({ folder: undefined, chatID: 'c-new', title: 'New Chat' }),
    steps: ["menu('tools-trigger')"],
  },
  {
    name: 'skill-prompt',
    size: [1120, 900],
    snapshot: agent({
      busy: true,
      composerPrompt: 'Queue a message',
      notice: 'The model is waiting for your decision above.',
      messages: [
        user('Turn tools/release-notes into a skill.'),
        assistant('I’ll add it from that folder, with its script and its template.', {
          stats: undefined,
          canCopy: false,
          calls: [
            call('list_files', 'tools/release-notes', 'Done'),
            call('save_skill', 'tools/release-notes', 'Needs permission', {
              arguments: [{ name: 'folder', value: 'tools/release-notes' }],
              permission: permission('diff', {
                title: 'Add this skill?',
                subject: 'release-notes',
                summary: '+11 −0 lines in SKILL.md · copied from tools/release-notes with 2 other files',
                lines: skillFile.map((text) => ({ kind: 'added', text: '+' + text })),
                files: ['scripts/collect.sh', 'templates/notes.md'],
                caution: 'A skill is offered to the model in every agent chat from then on. Saving one always asks.',
              }),
            }),
          ],
        }),
      ],
    }),
  },
  {
    name: 'permission-server',
    themes: ['light'],
    snapshot: agent({
      busy: true,
      composerPrompt: 'Queue a message',
      messages: [
        user('File an issue for the crash.'),
        assistant('', {
          stats: undefined,
          canCopy: false,
          calls: [
            call('create_issue', '{"title":"Reader crashes on a bad URL"}', 'Needs permission', {
              server: 'github',
              permission: permission('serverCall', {
                title: 'Call this tool?',
                server: 'github',
                subject: 'create_issue',
                summary: 'Stops after 2 minutes',
                detail: JSON.stringify({ title: 'Reader crashes on a bad URL', labels: ['bug'], body: 'A force-try in Reader.read(_:).' }, null, 2),
                caution: 'What this tool does is up to the server. LocalAgent cannot show it beforehand or undo it.',
                alwaysLabel: 'Always Allow This Tool',
                explanation: 'This tool of this server is no longer asked about in this chat.',
              }),
            }),
          ],
        }),
      ],
    }),
  },
  {
    name: 'tool-image',
    size: [1120, 980],
    snapshot: agent({
      busy: true,
      composerPrompt: 'Queue a message',
      imageTool: { supported: true, enabled: true, installed: true, offered: true, model: 'black-forest-labs/FLUX.2-klein-4B' },
      messages: [
        ...imageTurn,
        user('Now the same at dusk, upright.'),
        assistant('', {
          stats: undefined,
          canCopy: false,
          calls: [
            call('generate_image', 'The same red diamond kite over the beach at dusk, upright', 'Making the image, step 2 of 4', {
              arguments: [
                { name: 'prompt', value: 'The same red diamond kite over the beach at dusk, upright' },
                { name: 'shape', value: 'portrait' },
              ],
              imageProgress: { stage: 'denoising', step: 2, total: 4 },
            }),
          ],
        }),
      ],
    }),
    answers: pictures,
  },
  {
    // The model has begun the call: the row is there at once, and its prompt fills in as
    // the model writes it, with the bar pulsing until the image itself is under way.
    name: 'tool-image-writing',
    size: [1120, 760],
    snapshot: agent({
      busy: true,
      composerPrompt: 'Queue a message',
      imageTool: { supported: true, enabled: true, installed: true, offered: true, model: 'black-forest-labs/FLUX.2-klein-4B' },
      messages: [
        user('Draw a bright red diamond kite over a beach, wide.'),
        assistant('Here is the kite.', {
          stats: undefined,
          canCopy: false,
          streaming: true,
          speed: '16.0 tok/s',
          calls: [
            call('generate_image', 'A bright red diamond kite flying over a wide beach, low horizon, late after', 'Writing the prompt', {
              arguments: [{ name: 'prompt', value: 'A bright red diamond kite flying over a wide beach, low horizon, late after' }],
              imageProgress: { stage: 'writing' },
            }),
          ],
        }),
      ],
    }),
  },
  {
    // The model changes the picture the user attached: the call names it as `image`, and
    // the row says the image model is reading it before the steps begin.
    name: 'tool-image-editing',
    size: [1120, 760],
    snapshot: agent({
      busy: true,
      composerPrompt: 'Queue a message',
      imageTool: { supported: true, enabled: true, installed: true, offered: true, model: 'black-forest-labs/FLUX.2-klein-4B' },
      messages: [
        user('Make his hair fully gray, otherwise keep the picture the same.', {
          attachments: [file('portrait.jpg', '294 KB', { image: thumbnail })],
        }),
        assistant('Changing the picture you attached.', {
          stats: undefined,
          canCopy: false,
          calls: [
            call('generate_image', 'Make his hair fully gray. Keep everything else the same.', 'Reading the picture', {
              arguments: [
                { name: 'prompt', value: 'Make his hair fully gray. Keep everything else the same.' },
                { name: 'image', value: 'latest' },
              ],
              imageProgress: { stage: 'encodingImages' },
            }),
          ],
        }),
      ],
    }),
  },
  {
    name: 'tool-image-menu',
    themes: ['dark'],
    size: [1120, 760],
    snapshot: agent({ messages: imageTurn }),
    answers: pictures,
    steps: [rightClick('tool-image')],
  },
  {
    // The user hid the picture: a gray box of its size in its place, and the eye on the
    // header struck through. The app sends no small picture of a hidden one.
    name: 'tool-image-hidden',
    size: [1120, 760],
    snapshot: agent({ messages: hiddenTurn }),
    answers: pictures,
  },
  {
    name: 'tool-image-hidden-menu',
    themes: ['light'],
    size: [1120, 760],
    snapshot: agent({ messages: hiddenTurn }),
    answers: pictures,
    steps: [rightClick('tool-image-hidden')],
  },
  {
    name: 'tool-image-eye',
    themes: ['dark'],
    size: [1120, 760],
    snapshot: agent({ messages: imageTurn }),
    answers: pictures,
    steps: ["hover('tool-call-visibility')"],
  },
  {
    name: 'tool-image-missing',
    themes: ['light'],
    snapshot: agent({
      messages: [
        imageTurn[0],
        assistant('The picture was made, but this copy of the app cannot read it back.', {
          stats: undefined,
          calls: [
            call('generate_image', 'A bright red diamond kite over a beach', 'Done', {
              duration: '24 s',
              images: [{ id: 'img-broken', label: 'Generated image' }],
            }),
            call('generate_image', 'A bright red diamond kite over a beach', 'Loading the image model', {
              imageProgress: { stage: 'loading', fraction: 0.4 },
            }),
          ],
        }),
      ],
    }),
  },
  {
    name: 'image-viewer',
    snapshot: agent({ messages: imageTurn }),
    answers: pictures,
    steps: ["click('tool-image')"],
  },
  {
    name: 'inspector',
    size: [1280, 800],
    snapshot: agent({
      inspectorOpen: true,
      inspector: inspector([
        ['Sources/Importer/Reader.swift', 'modified'],
        ['Sources/Importer/ReaderError.swift', 'created'],
        ['Tests/ImporterTests/Fixtures/a-rather-long-fixture-name-for-bad-urls.json', 'created'],
      ]),
      messages: [
        user('Make the reader throw instead of crashing on a bad URL, then run the tests.'),
        assistant('', {
          calls: [
            call('use_skill', 'release-notes', 'Done', { duration: '0.1 s' }),
            call('edit_file', 'Sources/Importer/Reader.swift', 'Done', { duration: '0.1 s' }),
            call('write_file', 'Sources/Importer/ReaderError.swift', 'Done', { duration: '0.1 s' }),
            call('run_command', 'swift test', 'Done', { duration: '14.2 s', output: 'Test Suite passed: 42 tests, 0 failures' }),
          ],
        }),
        assistant('The reader now throws `ReaderError.notAFile` for anything that is not a file URL, and all 42 tests pass.', {
          summary: '2 steps · 4 tool calls · 12 s generating · 15 s in tools',
          canRegenerate: true,
        }),
      ],
      context: meter(18400, 262144),
    }),
  },
  {
    name: 'inspector-empty',
    themes: ['light'],
    snapshot: agent({
      folder: undefined,
      chatID: 'c-new',
      title: 'New Chat',
      inspectorOpen: true,
      servers: [],
      serversLabel: 'No Servers',
      toolError: 'The permission setting for this folder could not be saved.',
    }),
  },
  {
    name: 'inspector-narrow',
    themes: ['dark'],
    size: [560, 640],
    snapshot: agent({
      inspectorOpen: true,
      inspector: inspector([['Sources/Importer/Reader.swift', 'modified']]),
      messages: [user('Fix the reader.'), assistant('Done: the reader throws now.')],
    }),
    steps: ["command('toggleSidebar')"],
  },
  {
    name: 'generation-popover',
    size: [1120, 760],
    snapshot: chat({
      hasChatSettings: true,
      chatSettingsOpen: true,
      chatSettings: chatSettings(
        {
          maxTokens: { ...own, on: true, valueLabel: '2,048', value: 2048 },
          temperature: { ...own, valueLabel: '0.30', value: 0.3 },
          topP: { sourceLabel: 'Model’s default', valueLabel: '0.80', value: 0.8 },
          contextWindow: { valueLabel: '262,144 (maximum)', value: 262144, max: 262144 },
          seed: { ...own, on: true, valueLabel: '42' },
        },
        {
          text: 'Answer briefly. Show the arithmetic before the result.',
          placeholder: 'You are a careful assistant.',
          overridden: true,
          status: 'Used in this chat only.',
        }
      ),
      messages: [user('Compare the readings 18, 21, and 24.'), assistant('They average **21**: (18 + 21 + 24) / 3.')],
    }),
  },
  {
    name: 'generation-popover-inherited',
    themes: ['dark'],
    snapshot: chat({
      chatSettingsOpen: true,
      chatSettings: chatSettings({}, { placeholder: 'You are a careful assistant.', status: 'Using your default prompt.' }),
      messages: [user('Hello'), assistant('Hello! How can I help?')],
    }),
  },
  {
    name: 'agent-start',
    snapshot: agent({ chatID: 'c-new', title: 'New Chat', context: meter(2300, 262144) }),
  },
  {
    name: 'agent-start-no-folder',
    snapshot: agent({
      chatID: 'c-new',
      title: 'New Chat',
      folder: undefined,
      servers: [],
      serversLabel: 'No Servers',
      notice: 'Choose a working folder before sending.',
      offersFolderChoice: true,
      skills: skills([], 'Skills are offered in a chat that has a working folder.'),
    }),
  },
  {
    name: 'model-picker-badges',
    snapshot: agent({ models: pickerModels, messages: [user('Hello'), assistant('Hello! How can I help?')] }),
    steps: ["command('chooseModel')"],
  },
  {
    name: 'tool-rows',
    size: [1120, 900],
    snapshot: agent({
      busy: true,
      composerPrompt: 'Queue a message',
      messages: [user('Show me every kind of row.'), assistant('', { stats: undefined, canCopy: false, calls: everyRow })],
      footer: { kind: 'startingServers', text: 'Starting github and filesystem…' },
    }),
    steps: ["click('tool-call-toggle', 2)"],
  },
  {
    name: 'footer-loading',
    themes: ['light'],
    snapshot: chat({
      busy: true,
      loadingProgress: 0.42,
      messages: [user('Hello')],
      footer: { kind: 'loadingModel', text: 'Loading model… 42%', progress: 0.42, progressLabel: 'Loading model' },
    }),
  },
  {
    name: 'footer-turn',
    themes: ['dark'],
    snapshot: agent({
      messages: [
        user('Tidy the docs folder.'),
        assistant('', { stats: undefined, canCopy: false, calls: [call('list_files', 'docs', 'Done'), call('read_file', 'docs/README.md', 'Done')] }),
      ],
      footer: { kind: 'turn', text: 'The model used 25 tool steps without answering.', label: 'Continue', action: 'continueTurn' },
    }),
  },
  {
    name: 'queue-menu',
    themes: ['light'],
    snapshot: chat({
      busy: true,
      canQueue: true,
      composerPrompt: 'Queue a message',
      queueTitle: '3 messages queued',
      queue: [
        { id: 'q-1', text: 'Now make it rhyme.' },
        { id: 'q-2', text: 'Translate it into French, keeping the metre.', note: '2 files' },
        { id: 'q-3', text: 'Summarize all of that in five words.' },
      ],
      messages: [user('Write a short poem about autumn.'), assistant('Leaves let go without complaint,', { stats: undefined, speed: '44.0 tok/s', streaming: true })],
    }),
    steps: [rightClick('queue-row', 1)],
  },
  {
    // Above the composer, not a dialog: the rest of the window stays usable.
    name: 'memory-prompt',
    snapshot: chat({
      memory: {
        title: 'This model is too large for this Mac',
        message:
          'Llama 4 90B needs about 99 GB of memory with a full context, and this Mac has 64 GB. Loading it is likely to slow the whole Mac down or fail.',
        confirm: 'Load Anyway',
        cancel: 'Cancel',
        fit: 'tooLarge',
      },
      messages: [user('Hello')],
    }),
  },
];

module.exports = { scenarios };
