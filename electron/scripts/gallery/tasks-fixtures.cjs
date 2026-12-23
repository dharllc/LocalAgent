'use strict';

// What the Tasks window is given, in the shape the bridge sends it (Bridge/TasksBridge.swift):
// every word here is one the app would have written. A value the app leaves out is left
// out, never null. The unit tests build their snapshots from the same helpers.

const models = [
  { id: 'hub|mlx-community/gemma-3-12b-it-4bit', label: 'gemma-3-12b-it-4bit' },
  { id: 'hub|mlx-community/Qwen2.5-VL-7B-Instruct-8bit', label: 'Qwen2.5-VL-7B-Instruct-8bit' },
];

const triggers = [
  { id: 'save', label: 'As each screenshot is saved' },
  { id: '5', label: 'Every 5 minutes' },
  { id: '15', label: 'Every 15 minutes' },
  { id: '60', label: 'Every hour' },
  { id: '1440', label: 'Every day' },
];

const uncertainOptions = [
  { id: 'review', label: 'Move to “Needs Review”' },
  { id: 'leave', label: 'Leave where it is' },
];

const summary =
  'Shows each new screenshot to a local vision model, gives it a descriptive name and files it in a ' +
  'folder for its category. Everything runs on this Mac, and nothing is sent anywhere.';

const items = {
  organized: {
    source: 'Screenshot 2026-12-18 at 09.41.07.png',
    tone: 'ok',
    result: 'Receipts / Coffee Shop Receipt.png',
    details: [
      { label: 'Category', value: 'Receipts' },
      { label: 'Name', value: 'Coffee Shop Receipt' },
      { label: 'Confidence', value: '94%' },
      { label: 'Reason', value: 'A till receipt with a total and a card payment.' },
      { label: 'Moved to', value: '~/Desktop/Screenshots/Receipts/Coffee Shop Receipt.png' },
      { label: 'Took', value: '3.8 s' },
    ],
    canReveal: true,
  },
  review: {
    source: 'Screenshot 2026-12-18 at 09.44.52.png',
    tone: 'warning',
    result: 'Needs Review / Blurred Chart.png',
    details: [
      { label: 'Category', value: 'Charts' },
      { label: 'Name', value: 'Blurred Chart' },
      { label: 'Confidence', value: '41%' },
      { label: 'Reason', value: 'Looks like a chart, but too little of it is legible to say of what.' },
      { label: 'Moved to', value: '~/Desktop/Screenshots/Needs Review/Blurred Chart.png' },
      { label: 'Took', value: '4.1 s' },
    ],
    canReveal: true,
  },
  left: {
    source: 'Screenshot 2026-12-18 at 09.47.30.png',
    tone: 'warning',
    result: 'Left where it is: the model was not sure',
    details: [
      { label: 'Category', value: 'Unsorted Image' },
      { label: 'Name', value: 'Dark Window' },
      { label: 'Confidence', value: '22%' },
      { label: 'Reason', value: 'Mostly black, with no text to go by.' },
      { label: 'Took', value: '3.2 s' },
    ],
    canReveal: false,
  },
  planned: {
    source: 'Screenshot 2026-12-17 at 18.02.11.png',
    tone: 'ok',
    result: 'Would be Code / Swift Build Error.png',
    details: [
      { label: 'Category', value: 'Code' },
      { label: 'Name', value: 'Swift Build Error' },
      { label: 'Confidence', value: '88%' },
      { label: 'Reason', value: 'A terminal showing a compiler error in a Swift file.' },
      { label: 'Would move to', value: '~/Desktop/Screenshots/Code/Swift Build Error.png' },
      { label: 'Took', value: '3.5 s' },
    ],
    canReveal: false,
  },
  failed: {
    source: 'Screenshot 2026-12-18 at 09.50.03.png',
    tone: 'error',
    result: 'It could not be opened as an image. It may be damaged.',
    details: [],
    canReveal: false,
  },
};


// What the window offers under its New button until the organizer is in the list.
const organizerOffer = 'Add the screenshot organizer';

const agentWords = 'An agent, with tools and skills';
const chatWords = 'A plain chat, with no tools';
const ownFolderWords = 'A folder of its own';

const asksFirst =
  'File changes and commands ask unless the folder is set to always allow. MCP tools have separate grants. Answer any prompt in the run’s chat.';
const ownFolderNote = 'The task runs as an agent, with its tools, servers and skills, in a folder of its own. ' + asksFirst;
const folderNote = 'The task runs as an agent, with its tools, servers and skills, in this folder. ' + asksFirst;
const chatNote = 'A plain chat: the model answers, and has no tools.';

const heading = 'Scheduled tasks';
const whileOpen = 'Tasks run while LocalAgent is open. A missed time is made up once.';
const empty = { title: 'Put tasks on repeat', detail: 'LocalAgent runs them and leaves the results here.' };

// --- Screenshot organizer runs ------------------------------------------------------

const shot = (id, overrides = {}) => ({
  id,
  title: 'Receipts / Coffee Shop Receipt.png',
  detail: 'Today 9:41 AM · On save · gemma-3-12b-it-4bit',
  tone: 'ok',
  canOpen: false,
  expanded: false,
  items: [items.organized],
  ...overrides,
});

// Newest first, as the app lists them: one of each way a run can end.
const shotRuns = [
  shot('7A1F0C52-3B7E-4E0A-9C11-000000000001', {
    title: '4 screenshots: 2 organized, 1 to review, 1 failed',
    detail: 'Today 9:50 AM · From the app · gemma-3-12b-it-4bit',
    tone: 'error',
    expanded: true,
    items: [
      items.organized,
      {
        ...items.organized,
        source: 'Screenshot 2026-12-18 at 09.43.20.png',
        result: 'Messages / Dinner Plans Thread.png',
        details: [
          { label: 'Category', value: 'Messages' },
          { label: 'Name', value: 'Dinner Plans Thread' },
          { label: 'Confidence', value: '91%' },
          { label: 'Reason', value: 'A chat thread about where to eat on Friday.' },
          { label: 'Moved to', value: '~/Desktop/Screenshots/Messages/Dinner Plans Thread.png' },
          { label: 'Took', value: '3.6 s' },
        ],
      },
      items.review,
      items.failed,
    ],
  }),
  shot('7A1F0C52-3B7E-4E0A-9C11-000000000002', {
    title: 'Needs Review / Blurred Chart.png',
    detail: 'Today 9:44 AM · On save · gemma-3-12b-it-4bit',
    tone: 'warning',
    items: [items.review],
  }),
  shot('7A1F0C52-3B7E-4E0A-9C11-000000000003'),
  shot('7A1F0C52-3B7E-4E0A-9C11-000000000004', {
    title: 'Nothing was organized',
    detail: 'Today 08:15 · On schedule · 6 times in a row',
    items: [],
  }),
  shot('7A1F0C52-3B7E-4E0A-9C11-000000000005', {
    title: 'The model could not be loaded: gemma-3-12b-it-4bit is not installed any more.',
    detail: 'Yesterday 18:40 · On save',
    tone: 'error',
    items: [],
  }),
  shot('7A1F0C52-3B7E-4E0A-9C11-000000000006', {
    title: 'Would be Code / Swift Build Error.png',
    detail: 'Dec 17, 18:02 · From the terminal · gemma-3-12b-it-4bit',
    items: [items.planned],
  }),
];

// --- A scheduled task's runs ---------------------------------------------------------

const chat = (id, overrides = {}) => ({
  id,
  title: 'Completed',
  detail: 'Today 9:00 AM · On schedule · 1 min 12 s',
  tone: 'ok',
  canOpen: true,
  expanded: false,
  items: [],
  ...overrides,
});

// One of each way a run can end, newest first, in the words the app uses.
const chatRuns = [
  chat('5B2E1D63-4C8F-4F1B-8D22-000000000001'),
  chat('5B2E1D63-4C8F-4F1B-8D22-000000000002', {
    detail: 'Yesterday 4:12 PM · Run now · 48 s',
  }),
  chat('5B2E1D63-4C8F-4F1B-8D22-000000000003', {
    detail: 'Yesterday 9:00 AM · On schedule · 1 min 31 s',
  }),
  chat('5B2E1D63-4C8F-4F1B-8D22-000000000004', {
    title: 'The task’s model is not installed, or is switched off in Settings > Models.',
    detail: 'Dec 18, 9:00 AM · On schedule',
    tone: 'error',
    canOpen: false,
  }),
  chat('5B2E1D63-4C8F-4F1B-8D22-000000000005', {
    title: 'Skipped: The run before it was still under way.',
    detail: 'Dec 17, 9:00 AM · On schedule',
    tone: 'off',
    canOpen: false,
  }),
  chat('5B2E1D63-4C8F-4F1B-8D22-000000000006', {
    title: 'Interrupted',
    detail: 'Dec 16, 11:40 AM · Late: was due Dec 16, 9:00 AM · 4 s',
    tone: 'warning',
  }),
  // Its chat was deleted since: the run stays, and cannot be opened.
  chat('5B2E1D63-4C8F-4F1B-8D22-000000000007', {
    detail: 'Dec 15, 9:00 AM · On schedule · 58 s',
    canOpen: false,
  }),
];

// A run under way, and one waiting for an answer in its chat.
const runningRun = chat('5B2E1D63-4C8F-4F1B-8D22-000000000008', {
  title: 'Running',
  detail: 'Today 9:52 AM · Run now',
  tone: 'running',
});
const waitingRun = chat('5B2E1D63-4C8F-4F1B-8D22-000000000009', {
  title: 'Waiting for your permission',
  detail: 'Today 5:30 PM · On schedule',
  tone: 'warning',
});

// --- Pages ------------------------------------------------------------------------------

const rows = {
  briefing: { id: 'daily-briefing', name: 'Daily briefing', schedule: 'Daily at 9:00 AM', tone: 'ok', status: 'Active' },
  organizer: {
    id: 'screenshot-organizer',
    name: 'Organize Screenshots',
    schedule: 'As each screenshot is saved',
    tone: 'ok',
    status: 'Active',
  },
  sweep: { id: 'to-do-sweep', name: 'To-do sweep', schedule: 'Mondays at 9:00 AM', tone: 'off', status: 'Paused' },
  broken: { id: 'old-report', name: 'old-report', schedule: 'Manual', tone: 'error', status: 'Cannot run' },
};

const briefingInstructions =
  'Look at my calendar notes in the working folder and tell me what is on today, what I should prepare for, ' +
  'and anything that clashes.\n\nKeep it to ten lines. Put the most urgent thing first.\nDo not change any file.';

const briefing = {
  id: 'daily-briefing',
  kind: 'instructions',
  name: 'Daily briefing',
  active: true,
  canToggle: true,
  status: { tone: 'ok', text: 'Next run: Tomorrow 9:00 AM' },
  facts: [
    { label: 'Schedule', value: 'Daily at 9:00 AM' },
    { label: 'Model', value: 'Default · gemma-3-12b-it-4bit' },
    { label: 'Runs as', value: agentWords },
    { label: 'Folder', value: '~/Notes/Calendar' },
    { label: 'Changes', value: 'Ask first: a run waits in its chat for your answer' },
  ],
  instructions: briefingInstructions,
  running: false,
  canRun: true,
  canEdit: true,
  deleteMessage:
    '“Daily briefing” and the list of its runs will be deleted. The chats its runs made are kept.',
  noRuns: 'A run is listed here each time the task runs.',
  runs: chatRuns,
};

/** An agent in a folder of its own: deleting it takes the folder too. */
const ownFolderDetail = {
  ...briefing,
  id: 'inbox-digest',
  name: 'Inbox digest',
  facts: [
    { label: 'Schedule', value: 'Every 30 minutes' },
    { label: 'Model', value: 'Default · gemma-3-12b-it-4bit' },
    { label: 'Runs as', value: agentWords },
    { label: 'Folder', value: ownFolderWords },
    { label: 'Changes', value: 'Ask first: a run waits in its chat for your answer' },
  ],
  instructions: 'Write a short digest of what changed in my notes since the last run, and keep a running list in a file.',
  deleteMessage:
    '“Inbox digest”, the list of its runs and its own folder, with the files in it, will be deleted. The chats its runs made are kept.',
};

/** A plain chat: no folder, no tools. */
const chatDetail = {
  ...briefing,
  id: 'question-of-the-day',
  name: 'Question of the day',
  facts: [
    { label: 'Schedule', value: 'Daily at 8:00 AM' },
    { label: 'Model', value: 'Default · gemma-3-12b-it-4bit' },
    { label: 'Runs as', value: chatWords },
  ],
  instructions: 'Give me one question worth thinking about today, and one sentence on why it matters.',
  deleteMessage: '“Question of the day” and the list of its runs will be deleted. The chats its runs made are kept.',
};

const organizerDetail = {
  id: 'screenshot-organizer',
  kind: 'screenshots',
  name: 'Organize Screenshots',
  summary,
  active: false,
  canToggle: true,
  status: { tone: 'off', text: 'Off' },
  facts: [
    { label: 'Watches', value: '~/Desktop' },
    { label: 'Files in', value: '~/Desktop/Screenshots' },
    { label: 'Model', value: 'gemma-3-12b-it-4bit' },
    { label: 'Runs', value: 'As each screenshot is saved' },
  ],
  running: false,
  canRun: true,
  canEdit: true,
  deleteMessage:
    'Organize Screenshots will be turned off, and its settings, what it remembers and the list of its runs will be deleted. Screenshots already filed stay where they are.',
  noRuns: 'A run is listed here each time screenshots are organized.',
  runs: [],
};

/** The window as the app sends it: `tasks` is every row, `detail` the selected one's page. */
function snapshot(overrides = {}) {
  return {
    surface: 'tasks',
    version: '0.24.0',
    appearance: 'system',
    heading,
    whileOpen,
    empty,
    tasks: [],
    organizerOffer,
    ...overrides,
  };
}

const withTasks = (list, detail, overrides = {}) =>
  snapshot({
    tasks: list,
    ...(list.some((row) => row.id === 'screenshot-organizer') ? { organizerOffer: undefined } : {}),
    selected: detail.id,
    detail,
    ...overrides,
  });

/** No task yet: the whole window is the invitation. */
const none = (overrides) => snapshot(overrides);

/** Several tasks, an instructions task selected, with a history of every kind of run. */
const several = (overrides = {}) => {
  const { detail, ...rest } = overrides;
  return withTasks([rows.briefing, rows.organizer, rows.sweep, rows.broken], { ...briefing, ...detail }, rest);
};

/** A run under way: the row and the page say so, and Run now waits. */
const underWay = (overrides = {}) => {
  const { detail, ...rest } = overrides;
  return withTasks(
    [{ ...rows.briefing, tone: 'running', status: 'Running' }, rows.organizer, rows.sweep, rows.broken],
    {
      ...briefing,
      status: { tone: 'running', text: 'Running' },
      running: true,
      canRun: false,
      runs: [runningRun, ...chatRuns],
      ...detail,
    },
    rest
  );
};

/** Paused: the switch is off, nothing is running, the next run is not planned. */
const paused = (overrides = {}) => {
  const { detail, ...rest } = overrides;
  return withTasks(
    [rows.briefing, rows.organizer, rows.sweep, rows.broken],
    {
      ...briefing,
      id: 'to-do-sweep',
      name: 'To-do sweep',
      active: false,
      running: false,
      canRun: true,
      status: { tone: 'off', text: 'Paused' },
      facts: [
        { label: 'Schedule', value: 'Mondays at 9:00 AM' },
        { label: 'Model', value: 'Default · gemma-3-12b-it-4bit' },
        { label: 'Runs as', value: agentWords },
        { label: 'Folder', value: '~/Developer/local-agent' },
        { label: 'Changes', value: 'Always allowed in this folder' },
      ],
      instructions:
        'Search the working folder for the notes TODO and FIXME. List what you find by file, with the line each is on, then say which three look most important and why. Do not change any file.',
      runs: [chat('5B2E1D63-4C8F-4F1B-8D22-000000000011', { detail: 'Dec 14, 9:00 AM · On schedule · 2 min 3 s' })],
      ...detail,
    },
    { selected: 'to-do-sweep', ...rest }
  );
};

/** A task whose file cannot be used: no facts, nothing to edit or run. */
const unusable = (overrides = {}) =>
  withTasks(
    [rows.briefing, rows.organizer, rows.sweep, rows.broken],
    {
      id: 'old-report',
      kind: 'instructions',
      name: 'old-report',
      active: false,
      canToggle: false,
      status: { tone: 'error', text: 'TASK.md has no name. Add a line “name: …” at its top, or delete the task.' },
      facts: [],
      running: false,
      canRun: false,
      canEdit: false,
      deleteMessage: '“old-report” and the list of its runs will be deleted. The chats its runs made are kept.',
      noRuns: 'A run is listed here each time the task runs.',
      runs: [],
    },
    overrides
  );

/** The screenshot organizer, added and off: nothing run yet. */
const organizerOff = (overrides = {}) =>
  withTasks([rows.organizer], organizerDetail, overrides);

/** The screenshot organizer, watching, with every kind of run and the newest open. */
const organizerWatching = (overrides = {}) =>
  withTasks(
    [rows.briefing, rows.organizer, rows.sweep],
    {
      ...organizerDetail,
      active: true,
      status: { tone: 'ok', text: 'On: organizes ~/Desktop as each screenshot is saved' },
      runs: shotRuns,
    },
    { selected: 'screenshot-organizer', ...overrides }
  );

const form = (overrides = {}) => ({
  title: 'New scheduled task',
  submitTitle: 'Create',
  canSubmit: false,
  hint: 'Enter a name.',
  name: '',
  namePlaceholder: 'Daily briefing',
  instructions: '',
  instructionsPlaceholder: 'Give instructions for how you want this task to go',
  model: 'default',
  models: [
    { id: 'default', label: 'Default · gemma-3-12b-it-4bit' },
    { id: 'hub|mlx-community/gemma-3-12b-it-4bit', label: 'gemma-3-12b-it-4bit' },
    { id: 'hub|mlx-community/Qwen3-30B-A3B-4bit', label: 'Qwen3-30B-A3B-4bit' },
  ],
  mode: 'agent',
  modes: [
    { id: 'agent', label: 'Agent' },
    { id: 'chat', label: 'Chat' },
  ],
  cadence: 'daily',
  cadences: [
    { id: 'minutes', label: 'Every few minutes' },
    { id: 'hourly', label: 'Hourly' },
    { id: 'daily', label: 'Daily' },
    { id: 'weekdays', label: 'Weekdays' },
    { id: 'weekly', label: 'Weekly' },
    { id: 'custom', label: 'Custom' },
    { id: 'manual', label: 'Manual' },
  ],
  time: '09:00',
  days: ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'].map((label, index) => ({
    id: String(index + 1),
    label,
  })),
  scheduleNote: 'Runs daily at 9:00 AM, while LocalAgent is open.',
  cronPlaceholder: '*/15 * * * *',
  folder: ownFolderWords,
  canClearFolder: false,
  folderNote: ownFolderNote,
  ...overrides,
});

/** The form opened blank: it cannot be saved, and says what it needs. */
const formBlank = (overrides = {}) => several({ form: form(), ...overrides });

/** Weekly, with a folder and a model that cannot use tools. */
const formWeekly = (overrides = {}) =>
  several({
    form: form({
      name: 'Release notes check',
      instructions: 'Read the release-notes folder and tell me which notes are missing a sentence or a name.',
      model: 'hub|mlx-community/Qwen3-30B-A3B-4bit',
      modelNote: 'This model cannot use tools, so it cannot work as an agent. Choose another, or run as a chat.',
      cadence: 'weekly',
      time: '17:30',
      day: '6',
      scheduleNote: 'Runs Fridays at 5:30 PM, while LocalAgent is open.',
      folder: '~/Developer/local-agent/release-notes',
      canClearFolder: true,
      folderNote,
      canSubmit: true,
      hint: undefined,
    }),
    ...overrides,
  });

const readyForm = (overrides) =>
  form({
    name: 'Inbox digest',
    instructions: 'Write a short digest of what changed in my notes since the last run.',
    canSubmit: true,
    hint: undefined,
    ...overrides,
  });

/** The form as it opens: an agent in a folder of its own, every few minutes. */
const formAgentOwnFolder = (overrides = {}) =>
  several({
    form: readyForm({
      cadence: 'minutes',
      time: undefined,
      interval: 30,
      scheduleNote: 'Runs every 30 minutes, while LocalAgent is open.',
    }),
    ...overrides,
  });

/** A plain chat: no folder row, and the note says what that means. */
const formChat = (overrides = {}) =>
  several({
    form: readyForm({
      name: 'Question of the day',
      instructions: 'Give me one question worth thinking about today.',
      mode: 'chat',
      folder: undefined,
      folderNote: chatNote,
      time: '08:00',
      scheduleNote: 'Runs daily at 8:00 AM, while LocalAgent is open.',
    }),
    ...overrides,
  });

/** Hourly at a minute past the hour. */
const formHourly = (overrides = {}) =>
  several({
    form: readyForm({
      cadence: 'hourly',
      time: undefined,
      minute: 5,
      scheduleNote: 'Runs every hour, at :05, while LocalAgent is open.',
    }),
    ...overrides,
  });

/** A custom schedule that can be read, with when it runs next. */
const formCron = (overrides = {}) =>
  several({
    form: readyForm({
      cadence: 'custom',
      time: undefined,
      cron: '*/15 9-17 * * 1-5',
      scheduleNote:
        'Five fields: minute, hour, day of the month, month, day of the week. Runs while LocalAgent is open. Next: Today 9:15 AM.',
    }),
    ...overrides,
  });

/** A custom schedule that cannot be used: the problem stands in the note's place. */
const formCronProblem = (overrides = {}) =>
  several({
    form: readyForm({
      cadence: 'custom',
      time: undefined,
      cron: '*/15 9-17 * *',
      scheduleProblem:
        'A custom schedule is five fields: minute, hour, day of the month, month and day of the week. “*/15 * * * *” is every 15 minutes.',
      canSubmit: false,
      hint: 'Correct the schedule.',
    }),
    ...overrides,
  });

/** An agent in a folder of its own, selected: its facts and what deleting it takes. */
const ownFolder = (overrides = {}) => {
  const { detail, ...rest } = overrides;
  return withTasks(
    [rows.briefing, { id: 'inbox-digest', name: 'Inbox digest', schedule: 'Every 30 minutes', tone: 'ok', status: 'Active' }, rows.organizer],
    { ...ownFolderDetail, ...detail },
    rest
  );
};

/** A plain chat, selected: no folder among its facts. */
const chatTask = (overrides = {}) => {
  const { detail, ...rest } = overrides;
  return withTasks(
    [rows.briefing, { id: 'question-of-the-day', name: 'Question of the day', schedule: 'Daily at 8:00 AM', tone: 'ok', status: 'Active' }],
    { ...chatDetail, ...detail },
    rest
  );
};

/** The screenshot organizer's settings, in their dialog. */
const organizerSettings = (overrides = {}) => {
  const { organizer, ...rest } = overrides;
  return organizerOff({
    organizer: {
      title: 'Organize Screenshots',
      watchedFolder: '~/Desktop',
      destinationFolder: '~/Desktop/Screenshots',
      model: models[0].id,
      models,
      trigger: 'save',
      triggers,
      minimumConfidence: 0.6,
      confidenceLabel: '60%',
      uncertain: 'review',
      uncertainOptions,
      acceptsAnyImageName: false,
      instructions: '',
      ...organizer,
    },
    ...rest,
  });
};

// Names and paths as long as a person's can be, to draw at the smallest window.
const longFolder = '/Volumes/Archive Disk 02/Work Files/Clients and Projects 2026/Quarterly Reports';
const longName = 'Quarterly revenue dashboard check with regional breakdown and forecast notes';
const longRow = {
  id: 'long',
  name: longName,
  schedule: 'Weekdays at 5:30 PM',
  tone: 'warning',
  status: 'Waiting for your permission',
};
const long = (overrides = {}) => {
  const { detail, ...rest } = overrides;
  return withTasks(
    [longRow, rows.briefing, rows.organizer],
    {
      ...briefing,
      id: 'long',
      name: longName,
      running: true,
      canRun: false,
      status: { tone: 'warning', text: 'Waiting for your permission' },
      facts: [
        { label: 'Schedule', value: 'Weekdays at 5:30 PM' },
        { label: 'Model', value: 'Qwen2.5-VL-72B-Instruct-experimental-8bit-mlx (not installed)' },
        { label: 'Runs as', value: agentWords },
        { label: 'Folder', value: longFolder },
        { label: 'Changes', value: 'Ask first: a run waits in its chat for your answer' },
      ],
      instructions:
        Array.from({ length: 14 }, (_, i) => 'Step ' + (i + 1) + ': read the next report and note anything that changed.').join('\n') +
        '\nAVeryLongWordWithNoSpacesInItAtAllSoThatItCannotWrapAtAWordBoundaryAnywhereInTheBlock_0123456789',
      deleteMessage: '“' + longName + '” and the list of its runs will be deleted. The chats its runs made are kept.',
      runs: [
        waitingRun,
        chat('5B2E1D63-4C8F-4F1B-8D22-000000000021', {
          title:
            'The model could not be loaded: Qwen2.5-VL-72B-Instruct-experimental-8bit-mlx needs more memory than this Mac has free. Quit other apps or choose a smaller model.',
          detail: 'Yesterday 7:05 PM · Late: was due Yesterday 5:30 PM',
          tone: 'error',
          canOpen: false,
        }),
        chat('5B2E1D63-4C8F-4F1B-8D22-000000000022', {
          title: 'Completed',
          detail: 'Dec 17, 5:30 PM · On schedule · 3 min 41 s',
        }),
      ],
      ...detail,
    },
    {
      problem:
        'macOS did not allow reading the folder. Allow LocalAgent under System Settings > Privacy & Security > Files and Folders, then try again.',
      ...rest,
    }
  );
};

/** The longest names in the form. */
const longForm = (overrides = {}) =>
  long({
    form: form({
      name: longName,
      instructions: 'Read ' + longFolder + ' and compare each report with the last.',
      model: 'hub|mlx-community/Qwen2.5-VL-72B-Instruct-experimental-8bit-mlx',
      models: [
        { id: 'default', label: 'Default · Qwen2.5-VL-72B-Instruct-experimental-8bit-mlx' },
        { id: 'hub|mlx-community/Qwen2.5-VL-72B-Instruct-experimental-8bit-mlx', label: 'Qwen2.5-VL-72B-Instruct-experimental-8bit-mlx' },
      ],
      cadence: 'weekly',
      time: '17:30',
      day: '2',
      scheduleNote: 'Runs Mondays at 5:30 PM, while LocalAgent is open.',
      folder: longFolder,
      canClearFolder: true,
      folderNote,
      canSubmit: true,
      hint: undefined,
    }),
    ...overrides,
  });

module.exports = {
  none,
  several,
  paused,
  unusable,
  organizerOff,
  organizerWatching,
  formBlank,
  formWeekly,
  formAgentOwnFolder,
  formChat,
  formHourly,
  formCron,
  formCronProblem,
  ownFolder,
  chatTask,
  organizerSettings,
  underWay,
  long,
  longForm,
  form,
  snapshot,
  rows,
  chat,
  shot,
  chatRuns,
  shotRuns,
  items,
  models,
};
