'use strict';

// Building blocks for fixtures of the Settings window. A fixture is the object
// electron/Bridge/SettingsSnapshot.swift sends the window; `settings({ ... })` fills in
// every tab, and a scenario or a test names only the parts it is about. The words are
// the app's own, so a screenshot reads as the window does.

const { parse } = require('./markdown.cjs');

const tabs = [
  { id: 'general', title: 'General', systemImage: 'gearshape' },
  { id: 'models', title: 'Models', systemImage: 'shippingbox' },
  { id: 'agent', title: 'Agent', systemImage: 'wrench.and.screwdriver' },
  { id: 'servers', title: 'MCP Servers', systemImage: 'puzzlepiece.extension' },
  { id: 'skills', title: 'Skills', systemImage: 'book.closed' },
  { id: 'privacy', title: 'Privacy', systemImage: 'hand.raised' },
];

const general = {
  appearance: 'system',
  appearanceOptions: [
    { id: 'system', label: 'System' },
    { id: 'light', label: 'Light' },
    { id: 'dark', label: 'Dark' },
  ],
  defaultSessionType: 'chat',
  sessionTypeOptions: [
    { id: 'chat', label: 'Chat' },
    { id: 'agent', label: 'Agent' },
  ],
  showMenuBarIcon: true,
  showStatsLine: true,
  displayThinking: true,
  renderHTML: false,
};

const hub = '/Users/me/.cache/huggingface/hub';
const model = (name, detail, alias = '', enabled = true, folder = hub) => ({
  key: folder + '|' + name, name, detail, alias, enabled,
});
const flux = model('black-forest-labs/FLUX.2-klein-4B', '15 GB', 'Flux');
const zImage = model('Z-Image-Turbo', '20.8 GB', '', true, '/Users/me/Models');

const ltx = model('Example/LTX-2.3-FP8', '30.2 GB', 'LTX');
const externalLtx = model(ltx.name, '30.2 GB', 'External LTX', true, '/Users/me/Models');

const models = {
  catalogLoaded: true,
  chatModels: [
    model('mlx-community/Inkling-2-Mini-oQ4e-mtp', '4bit · 5.8 GB', 'Everyday chat'),
    model('mlx-community/Qwen3.6-35B-A3B-4bit', '4bit · 19 GB'),
    model('mlx-community/DeepSeek-Prover-V2-7B-8bit', '8bit · 7.1 GB', '', false),
  ],
  imageModels: [flux, zImage],
  imageOptions: [{ key: flux.key, label: 'Flux' }, { key: zImage.key, label: zImage.name }],
  defaultImageKey: flux.key,
  videoModels: [ltx, externalLtx],
  videoOptions: [ltx, externalLtx].map(({ key, alias }) => ({ key, label: alias })),
  defaultVideoKey: ltx.key,
  loaded: true,
  folders: [
    { path: '/Users/me/.cache/huggingface/hub', display: '~/.cache/huggingface/hub' },
    {
      path: '/Volumes/External SSD/Machine Learning/Models/mlx-community/converted',
      display: '/Volumes/External SSD/Machine Learning/Models/mlx-community/converted',
    },
  ],
  usesDefaultFolders: false,
  idleUnload: 15,
  idleUnloadOptions: [
    { minutes: 5, label: '5 minutes' },
    { minutes: 15, label: '15 minutes' },
    { minutes: 30, label: '30 minutes' },
    { minutes: 60, label: '1 hour' },
    { minutes: 0, label: 'Never' },
  ],
  responsesAtOnce: 3,
  responsesAtOnceOptions: [
    { count: 1, label: '1' },
    { count: 2, label: '2' },
    { count: 3, label: '3' },
    { count: 4, label: '4' },
  ],
};

const qwen = '/Users/me/.cache/huggingface/hub|mlx-community/Qwen3.6-35B-A3B-4bit';

/** One generation setting, as the defaults show it. */
function setting(id, extra = {}) {
  const rows = {
    maxTokens: {
      title: 'Max response tokens',
      help: 'Stops a response after this many tokens. With no limit, a response ends when the model ends it or the context window is full.',
      valueLabel: 'No limit',
      control: 'integer',
      value: 2048,
      min: 1,
      optional: true,
      on: false,
      canTurnOn: true,
    },
    temperature: {
      title: 'Temperature',
      help: 'How much chance is in each word choice. 0 always takes the most likely word; higher values vary more.',
      valueLabel: '0.70',
      control: 'slider',
      value: 0.7,
      min: 0,
      max: 2,
      step: 0.01,
    },
    topP: {
      title: 'Top-p',
      help: 'Chooses only among the most likely words whose chances add up to this much. 1 considers every word.',
      valueLabel: '0.95',
      control: 'slider',
      value: 0.95,
      min: 0,
      max: 1,
      step: 0.01,
    },
    repetitionPenalty: {
      title: 'Repetition penalty',
      help: 'Makes words that were just used less likely. 1 changes nothing.',
      valueLabel: 'Off',
      control: 'slider',
      value: 1.1,
      min: 1,
      max: 2,
      step: 0.01,
      optional: true,
      on: false,
      canTurnOn: true,
    },
    contextWindow: {
      title: 'Context window',
      help: 'How much of the conversation the model keeps in memory. A smaller window uses less memory; the oldest messages are left out first.',
      valueLabel: 'Model maximum',
      control: 'integer',
      value: 4096,
      min: 512,
      optional: true,
      on: false,
      canTurnOn: true,
    },
    seed: {
      title: 'Seed',
      help: 'A fixed seed gives the same response to the same conversation. Random picks a new one each time.',
      valueLabel: 'Random',
      control: 'seed',
      value: '42',
      optional: true,
      on: false,
      canTurnOn: true,
    },
  };
  return { id, sourceLabel: 'App default', overridden: false, ...rows[id], ...extra };
}

const generation = {
  choices: [
    // Every chat model there is, and one that settings are kept for after its files went.
    ...models.chatModels.map(({ key, name }) => ({ key, name, customized: key === qwen, onDisk: true })),
    {
      key: '/Users/me/Models|local/Inkling-2-Mini-8bit',
      name: 'local/Inkling-2-Mini-8bit (not on disk)',
      customized: true,
      onDisk: false,
    },
  ],
  explanation:
    "Used for every model. A model's own recommended values, and anything you set for a model or in a chat, take precedence.",
  systemPrompt: {
    text: 'Answer plainly. Prefer short paragraphs to lists, and say when you are not sure.',
    placeholder: 'No system prompt',
    status: 'Used in every chat, unless the model or the chat has its own.',
    overridden: true,
    canTurnOff: false,
    off: false,
  },
  settings: [
    setting('maxTokens', { valueLabel: '4,096', value: 4096, on: true, overridden: true, sourceLabel: 'Your default' }),
    setting('temperature'),
    setting('topP', { valueLabel: '0.90', value: 0.9, overridden: true, sourceLabel: 'Your default' }),
    setting('repetitionPenalty'),
    setting('contextWindow'),
    setting('seed'),
  ],
  canReset: true,
};

/** The form as it is for one model that is on disk. */
const modelGeneration = {
  ...generation,
  model: qwen,
  explanation:
    'Used in every chat with this model, on top of its own recommended values and your defaults. A chat can still set its own.',
  systemPrompt: {
    text: '',
    placeholder: 'Answer plainly. Prefer short paragraphs to lists, and say when you are not sure.',
    status: 'No system prompt is sent to this model.',
    overridden: true,
    canTurnOff: true,
    off: true,
    offLabel: 'No system prompt',
  },
  settings: [
    setting('maxTokens', { valueLabel: '4,096', value: 4096, on: true, sourceLabel: 'Your default' }),
    setting('temperature', { valueLabel: '0.60', value: 0.6, sourceLabel: "Model's default" }),
    setting('topP', { valueLabel: '0.90', value: 0.9, sourceLabel: 'Your default' }),
    setting('repetitionPenalty', {
      valueLabel: '1.05',
      value: 1.05,
      on: true,
      overridden: true,
      sourceLabel: 'Your model setting',
    }),
    setting('contextWindow', {
      valueLabel: '32,768',
      value: 32768,
      max: 262144,
      on: true,
      overridden: true,
      sourceLabel: 'Your model setting',
    }),
    setting('seed', {
      valueLabel: '18446744073709551615',
      value: '18446744073709551615',
      on: true,
      overridden: true,
      sourceLabel: 'Your model setting',
    }),
  ],
  modelDefaults: [
    { title: 'Temperature', value: '0.6' },
    { title: 'Top-p', value: '0.95' },
    { title: 'Top-k', value: '20' },
    { title: 'Repetition penalty', value: '1.05' },
  ],
};

const agent = {
  tools: [
    { id: 'list_files', summary: 'See what is in a folder', on: true },
    { id: 'read_file', summary: 'Read a file', on: true },
    { id: 'search', summary: 'Find files by name, or text inside files', on: false },
    { id: 'write_file', summary: 'Create a file, or replace a whole one', note: 'Asks unless allowed', on: true },
    { id: 'edit_file', summary: 'Change part of a file', note: 'Asks unless allowed', on: true },
    { id: 'run_command', summary: 'Run a shell command in the working folder', note: 'Asks unless allowed', on: true },
  ],
  imageTool: {
    id: 'generate_image',
    summary: 'Make an image from a description the model writes',
    note: 'Choose the image model in Settings > Models. This tool works without a working folder.',
    on: true,
  },
  videoTool: {
    id: 'generate_video',
    summary: 'Make a video from a description the model writes',
    note: 'Uses Example/LTX-2.3-FP8 with mlx-community/gemma-3-12b-it-4bit. Works without a working folder and runs without asking.',
    on: true,
  },
  canResetTools: true,
  folders: [
    { path: '/Users/me/Developer/importer', display: '~/Developer/importer' },
    {
      path: '/Users/me/Documents/Clients/Northwind Traders/2026/Quarterly report drafts',
      display: '~/Documents/Clients/Northwind Traders/2026/Quarterly report drafts',
    },
  ],
  stepLimit: { value: 60, rangeLabel: '1 to 10,000', min: 1, max: 10_000, canReset: true },
};

/** The video tool turned off, on a Mac with no video model: its line says what to download. */
const videoToolOff = {
  ...agent,
  videoTool: {
    ...agent.videoTool,
    needsModel: true,
    note: 'Enable a compatible LTX-2.3 video model and an MLX Gemma 3 12B text encoder in Settings > Models.',
    on: false,
  },
};

const serverStrings = {
  explanation:
    'A server is a program on this Mac that LocalAgent starts. What that program does, including using the network, is up to the program. The built-in MCP client uses local processes only.',
  emptyMessage: 'No servers yet.',
  setupNote:
    'Three ways to add a server: paste what its README gives you, hand the job to a coding agent, or fill in the form. Servers are kept in the file mcp.json, which you or a coding agent can also edit directly; LocalAgent follows the file as it changes.',
  fileProblemTitle: 'mcp.json could not be read',
  fileProblemAdvice:
    'The servers from the last good read stay in use, and LocalAgent does not write the file until it reads again. Fix the file, or hand the message to a coding agent.',
  toolsNote:
    'A tool that is switched off is never offered to a model. A call asks first unless its tool is set to Always Allow.',
  secretsNote:
    'Values are stored unencrypted in the file mcp.json, beside the app\'s database. "Delete everything" in Privacy removes the file.',
  commandExample: 'npx -y @example/server /path',
  commandNote:
    'The command is one program. If you enter a whole command line, it is split into the program and its arguments when you save.',
  argumentsNote: 'Each row is one argument, passed to the program exactly as written. It may contain spaces.',
  importNote:
    'Paste what you copied: the JSON other apps keep their MCP servers in, one server\'s settings, or a command line such as npx -y @example/server /path. Only servers that are local programs are added.',
  importExample: '{"mcpServers": {"files": {"command": "npx", "args": ["-y", "@example/server", "/path"]}}}',
};

const filesystemID = '5BA87903-895D-8AB2-96A7-6BE92055A331';
const githubID = '0C8D2A66-4F0B-4D0E-9B7B-0B8E0D3F2A11';
const sqliteID = '77E1B0A2-1C59-4E5F-8E0A-3D0C5B1F9C42';
const weatherID = 'D2A9C7F4-6B3E-4A1D-9C8F-5E7B2A4D6F10';

const serverRows = [
  {
    id: filesystemID,
    name: 'filesystem',
    usable: true,
    enabled: true,
    state: 'running',
    systemImage: 'checkmark.circle.fill',
    statusText: 'Running · 3 tools',
    selected: true,
  },
  {
    id: githubID,
    name: 'github',
    usable: true,
    enabled: true,
    state: 'failed',
    systemImage: 'xmark.octagon.fill',
    statusText: 'Failed',
    selected: false,
    failureReason: 'The server stopped before it answered (exit code 1).',
    changeNotice: 'Its tools ask again, because what it starts was changed.',
    errorOutput:
      'npm error code E404\nnpm error 404 Not Found - GET https://registry.npmjs.org/@example%2fgithub-mcp\nnpm error A complete log of this run can be found in: ~/.npm/_logs/2026-11-22T09_14_02_113Z-debug-0.log',
  },
  {
    id: sqliteID,
    name: 'sqlite',
    usable: true,
    enabled: true,
    state: 'starting',
    systemImage: 'clock.fill',
    statusText: 'Starting…',
    selected: false,
  },
  {
    id: weatherID,
    name: 'weather',
    usable: true,
    enabled: false,
    state: 'off',
    systemImage: 'pause.circle',
    statusText: 'Switched off',
    selected: false,
  },
  {
    id: 'A1B2C3D4-0000-4000-8000-000000000005',
    name: 'remote-search',
    usable: false,
    enabled: false,
    state: 'failed',
    systemImage: 'xmark.octagon.fill',
    statusText: 'Not supported',
    selected: false,
    failureReason: 'LocalAgent starts servers as local programs and does not connect to web addresses.',
  },
];

const selectedServer = {
  id: filesystemID,
  name: 'filesystem',
  command: 'npx',
  arguments: ['-y', '@modelcontextprotocol/server-filesystem', '/Users/me/Documents'],
  variableNames: ['API_TOKEN', 'LOG_LEVEL'],
  splitNote: 'The command line was split into a program and 3 arguments.',
  testLabel: 'Restart',
  canTest: true,
  testing: false,
  tools: [
    {
      name: 'read_file',
      title: 'Read File',
      description: 'Read the complete contents of a file from disk. Handles text in several encodings and says so when a file cannot be read.',
      offered: true,
      permission: 'alwaysAllow',
    },
    { name: 'list_directory', description: 'List a folder.', offered: true, permission: 'ask' },
    {
      name: 'write_file',
      title: 'Write File',
      description: 'Create a new file or completely overwrite an existing one. Use with caution.',
      offered: false,
      permission: 'ask',
    },
  ],
  contextCost: 'About 214 tokens in every prompt (approximate)',
  unlisted: ['move_file'],
  unlistedHeading: 'Set to always allow, no longer offered by the server',
  statistics: '12 calls since the app was launched, 2 failed. Median duration 1.2 s.',
};

const servers = {
  isEmpty: false,
  filePath: '~/Library/Application Support/LocalAgent Electron/mcp.json',
  rows: serverRows,
  selected: selectedServer,
  permissionOptions: [
    { id: 'ask', label: 'Ask First' },
    { id: 'alwaysAllow', label: 'Always Allow' },
  ],
  strings: serverStrings,
};

const noServers = {
  ...servers,
  isEmpty: true,
  rows: [],
  selected: undefined,
};

const serverEditor = {
  title: 'Edit Server',
  isNew: false,
  name: 'filesystem',
  command: 'npx',
  arguments: [
    { id: '06D1F41B-3E0B-4EA6-8F0D-7566A22F561D', text: '-y' },
    { id: '16D1F41B-3E0B-4EA6-8F0D-7566A22F561D', text: '@modelcontextprotocol/server-filesystem' },
    { id: '26D1F41B-3E0B-4EA6-8F0D-7566A22F561D', text: '/Users/me/Documents' },
  ],
  variables: [
    { id: 'CEF03F82-CC77-4725-A0B5-BEE06360241B', name: 'API_TOKEN', value: 'example-token-value' },
    { id: 'DEF03F82-CC77-4725-A0B5-BEE06360241B', name: 'LOG_LEVEL', value: 'debug' },
  ],
};

const serverImport = {
  text: JSON.stringify(
    {
      mcpServers: {
        files: { command: 'npx', args: ['-y', '@example/server', '/path'], env: { API_TOKEN: 'example' } },
        remote: { url: 'https://example.com/mcp' },
      },
    },
    null,
    2
  ),
  importing: false,
  canAdd: true,
  preview: {
    summary: '2 servers understood, 1 skipped',
    understood: true,
    servers: [
      {
        name: 'files',
        nameDerived: false,
        command: 'npx',
        arguments: ['-y', '@example/server', '/path'],
        variableNames: ['API_TOKEN'],
      },
      {
        name: 'server-filesystem',
        nameDerived: true,
        command: 'npx',
        arguments: ['-y', '@modelcontextprotocol/server-filesystem', '/Users/me/Documents'],
        variableNames: [],
        remark: 'Replaces the server of the same name.',
      },
    ],
    skipped: [
      {
        name: 'remote',
        message: 'remote: LocalAgent starts servers as local programs and does not connect to web addresses.',
      },
    ],
  },
};

const skillStrings = {
  emptyMessage: 'No skills yet.',
  setupNote:
    'A skill is instructions for one kind of task, which the agent reads when a task calls for them. Write one here, paste a SKILL.md, or add a folder that holds one.',
  footer:
    "A skill is a folder with a SKILL.md file: a name, a description, and instructions in Markdown. In an agent chat with a working folder the model sees each skill's name and description, and reads the instructions when a task calls for them. A skill only tells the model what to do: what it then does still asks first, as always. LocalAgent itself downloads nothing.",
  agentNote:
    'Or ask the agent, in a chat with a working folder: “Create a skill for writing release notes”, “Run npx skills add … and add the skill it installs”, or “Remove the release-notes skill”. It shows what it would do and asks first.',
  agentToggleTitle: 'Let the agent add and remove skills',
  agentToggleNote:
    'Offers the model the save_skill and remove_skill tools in saved agent chats. Each asks every time, showing the skill first. A zero retention chat never changes a skill.',
};

const fence = String.fromCharCode(96).repeat(3);
const skillSource = [
  '# Release notes',
  'Write the notes for a release from the commits since the last tag. Keep to **what a reader can now do**, not what changed in the code.',
  '## Steps',
  ['1. Find the last tag.', '2. Read the commits since then.', '3. Group them: new, changed, fixed.'].join('\n'),
  [fence + 'sh', 'git describe --tags --abbrev=0', 'git log --oneline v0.7.0..HEAD', fence].join('\n'),
  ['| Heading | For |', '| :--- | :--- |', '| New | Something the app could not do before |', '| Fixed | Something that was wrong |'].join('\n'),
  '> Leave out refactors and test changes unless they are the point of the release.',
  'See the [style guide](https://example.org/style) for the wording, and `CHANGELOG.md` for the last entries.',
].join('\n\n');

const skillRows = [
  {
    name: 'release-notes',
    description: 'Write release notes from the commits since the last tag.',
    on: true,
    status: 'On',
    systemImage: 'checkmark.circle.fill',
    selected: true,
  },
  {
    name: 'code-review',
    description: 'Review a diff for correctness, clarity and tests, the way this team does it.',
    on: false,
    status: 'Switched off',
    systemImage: 'pause.circle',
    selected: false,
  },
  {
    name: 'Broken Skill',
    description: '',
    on: false,
    problem: 'The name in SKILL.md ("broken") is not the folder\'s name. A skill\'s name is its folder\'s name.',
    status: 'Not valid',
    systemImage: 'xmark.octagon.fill',
    selected: false,
  },
];

const skills = {
  isEmpty: false,
  rows: skillRows,
  statusMessage: 'Added the skill "release-notes", with 1 other file.',
  costNote:
    'About 612 tokens in every prompt of an agent chat (approximate): the names and descriptions of the skills that are on.',
  folderPath: '~/Library/Application Support/LocalAgent Electron/skills/',
  agentSavesSkills: true,
  selected: {
    name: 'release-notes',
    usable: true,
    blocks: parse(skillSource, false),
    files: 'templates/notes.md\nscripts/commits.sh',
  },
  strings: skillStrings,
};

const noSkills = { ...skills, isEmpty: true, rows: [], statusMessage: undefined, selected: undefined };

const skillEditor = {
  id: '8CE54E1A-00A0-40B5-B559-C4A85FD12155',
  title: 'Edit release-notes',
  editing: 'release-notes',
  text: [
    '---',
    'name: release-notes',
    'description: Write release notes from the commits since the last tag.',
    '---',
    '',
    skillSource,
    '',
  ].join('\n'),
};

const privacy = {
  actions: [
    { id: 'deleteAllChats', buttonTitle: 'Delete All Chats…', explanation: 'Removes every saved chat. Speed metrics are kept.' },
    {
      id: 'deleteAllAnalytics',
      buttonTitle: 'Delete All Analytics…',
      explanation: 'Removes the speed metrics recorded for every response. Chats are kept.',
    },
    {
      id: 'deleteEverything',
      buttonTitle: 'Delete Everything…',
      explanation:
        "Removes saved chats, metrics, generation settings, system prompts, model aliases and choices, saved “always allow” folder permissions, the MCP servers with their tools' permissions, and your skills. This also deletes scheduled tasks, their runs and files in their own folders, plus screenshot organizer settings and history. External working folders, filed screenshots and phone pairings remain.",
    },
  ],
  deleting: false,
};

const sections = { general, models, generation, agent, servers, skills, privacy };

/**
 * A whole snapshot. A section named in `overrides` is laid over the standard one, so
 * `settings({ selectedTab: 'privacy', privacy: { deleting: true } })` changes one field.
 * `skills: null` is a copy of the app that has no skills.
 */
function settings(overrides = {}) {
  const snapshot = {
    surface: 'settings',
    version: '0.17.0',
    appearance: 'system',
    selectedTab: 'general',
    tabs,
    ...structuredClone(sections),
  };
  for (const [key, value] of Object.entries(overrides)) {
    if (key in sections && value && typeof value === 'object') snapshot[key] = { ...snapshot[key], ...value };
    else if (value === null) delete snapshot[key];
    else snapshot[key] = value;
  }
  if (!snapshot.skills) snapshot.tabs = snapshot.tabs.filter((tab) => tab.id !== 'skills');
  const failed = snapshot.servers.rows.filter((row) => row.state === 'failed').length;
  snapshot.tabs = snapshot.tabs.map((tab) =>
    tab.id === 'servers' && failed ? { ...tab, badge: failed } : { ...tab, badge: undefined }
  );
  return JSON.parse(JSON.stringify(snapshot));
}

module.exports = {
  settings,
  setting,
  modelGeneration,
  videoToolOff,
  noServers,
  serverEditor,
  serverImport,
  serverRows,
  selectedServer,
  noSkills,
  skillEditor,
  skillRows,
  skillSource,
  filesystemID,
  githubID,
};
