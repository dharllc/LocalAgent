'use strict';

// The Settings window's screens: every tab, and each sheet and question that can be
// over one. `surface: 'settings'` loads the Settings page; the rest is as in
// scenarios.cjs. A tab that is longer than the window is drawn in a taller one, so
// that the whole of it can be reviewed.
const {
  settings,
  modelGeneration,
  videoToolOff,
  noServers,
  serverEditor,
  serverImport,
  serverRows,
  noSkills,
  skillEditor,
  skillRows,
  filesystemID,
  githubID,
  selectedServer,
} = require('./settings-fixtures.cjs');

/** Opens the menu a right click on something does. */
const rightClick = (id, index = 0) =>
  `const node = find('${id}', ${index}); const box = node.getBoundingClientRect();
   node.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true, button: 2,
     clientX: box.left + 180, clientY: box.top + 20 }))`;

const { tools: agentTools, imageTool, videoTool } = settings().agent;

const size = [860, 660];
const tall = (height) => [860, height];
const tab = (name, selectedTab, extra = {}, more = {}) => ({
  name: 'settings-' + name,
  surface: 'settings',
  size,
  snapshot: settings({ selectedTab, ...extra }),
  ...more,
});

const scenarios = [
  tab('general', 'general'),
  tab('general-agent-default', 'general', { general: { defaultSessionType: 'agent', showMenuBarIcon: false } }),
  tab('models', 'models', {}, { size: tall(900) }),
  tab('models-empty', 'models', { models: { chatModels: [], imageModels: [], imageOptions: [], defaultImageKey: undefined, videoModels: [], videoOptions: [], defaultVideoKey: undefined } }),
  tab('models-video-default', 'models', {}, { size: tall(900), steps: ["click('models-default-video')"] }),
  tab('models-image-default', 'models', {}, { steps: ["click('models-default-image')"] }),
  // How many chats answer at once, its choices open, at the foot of the tab.
  tab('models-at-once', 'models', {}, { size: tall(900), steps: ["click('models-responses-at-once')"] }),
  // Two copies of a model, told apart by their folders; the settings of one that has gone
  // could not be saved.
  tab('models-copies', 'models', {
    models: {
      chatModels: ['Models/mlx', '.cache/huggingface/hub/a-second-download-kept-for-comparison'].map((folder, index) => ({
        key: '/Users/me/' + folder + '|mlx-community/Qwen3.6-35B-A3B-4bit',
        name: 'mlx-community/Qwen3.6-35B-A3B-4bit',
        alias: index ? 'Everyday chat' : '',
        detail: '4bit · 19 GB · ~/' + folder,
        enabled: true,
      })),
    },
    generation: { error: 'The settings could not be saved.' },
  }),
  // The first line of the chat models opens on what every model starts from; a model's own
  // line, on its alias and what is set for it alone.
  tab('generation', 'models', {}, { size: tall(900), steps: ["click('fold-toggle', 0)"] }),
  tab('generation-model', 'models', { generation: modelGeneration }, { size: tall(1010), steps: ["click('fold-toggle', 2)"] }),
  tab('generation-window', 'models', { generation: { error: 'The settings could not be saved.' } }, { steps: ["click('fold-toggle', 0)"] }),
  tab('agent', 'agent', {}, { size: tall(760) }),
  tab(
    'agent-defaults',
    'agent',
    {
      agent: {
        tools: agentTools.map((tool) => ({ ...tool, on: true })),
        canResetTools: false,
        folders: [],
        foldersEmptyMessage: 'No folder is set to always allow.',
        stepLimit: { value: 10_000, rangeLabel: '1 to 10,000', min: 1, max: 10_000, canReset: false },
      },
    },
    { size: tall(660) }
  ),
  // Every tool off, and what an agent chat is then.
  tab(
    'agent-all-off',
    'agent',
    {
      agent: {
        tools: agentTools.map((tool) => ({ ...tool, on: false })),
        imageTool: { ...imageTool, on: false },
        videoTool: { ...videoTool, on: false },
        toolsNote: 'With every tool off, an agent chat that uses no MCP server answers like a plain chat.',
      },
    },
    { size: tall(800) }
  ),
  // The video tool turned off, with no video model to use.
  tab('agent-video-off', 'agent', { agent: videoToolOff }, { size: tall(800) }),
  tab('servers', 'servers', {}, { size: tall(760) }),
  // A server that failed, open: why, what it wrote, and what can be done.
  tab('servers-failed', 'servers', {
    servers: {
      rows: serverRows.map((row) => ({ ...row, selected: row.name === 'github' })),
      selected: { ...selectedServer, id: githubID, name: 'github', arguments: ['-y', '@example/github-mcp'], variableNames: ['GITHUB_TOKEN'], splitNote: undefined, testLabel: 'Test', tools: [], toolsMessage: 'Test the server to see its tools.', contextCost: undefined, unlisted: [], statistics: undefined },
    },
  }),
  // A program given by its whole path, which has no spaces to break at and is longer than a line.
  tab(
    'servers-long-command',
    'servers',
    {
      servers: {
        selected: {
          ...selectedServer,
          command:
            '/Users/me/Developer/a-long-folder-name-for-local-servers/filesystem-server/.build/arm64-apple-macosx/release/filesystem-server',
          arguments: ['/Users/me/Documents'],
          splitNote: undefined,
        },
      },
    },
    { size: tall(760) }
  ),
  // The ways to add a server, in the menu at the top of the page.
  tab('servers-add', 'servers', {}, { steps: ["menu('servers-add-menu')"] }),
  tab('servers-window', 'servers', {
    servers: {
      rows: [serverRows[0], serverRows[3]],
      notice: 'Copied. Paste it into your coding agent and say which server you want on its first line.',
    },
  }),
  tab('servers-empty', 'servers', { servers: noServers }),
  tab(
    'servers-file-problem',
    'servers',
    {
      servers: {
        fileProblem: 'The file is not valid JSON: unexpected character "}" at line 14, column 3.',
        selected: undefined,
        error: 'The server could not be saved.',
        rows: serverRows.slice(0, 2).map((row) => ({ ...row, selected: false })),
      },
    },
    { size: tall(900) }
  ),
  tab('server-form', 'servers', { servers: { editor: serverEditor } }, { size: tall(760) }),
  tab('server-form-new', 'servers', {
    servers: {
      ...noServers,
      editor: {
        title: 'Add Server',
        isNew: true,
        name: '',
        command: '',
        arguments: [],
        variables: [],
        message: 'Give the server a name.',
      },
    },
  }),
  tab('server-paste', 'servers', { servers: { import: serverImport } }, { size: tall(760) }),
  tab('server-paste-report', 'servers', {
    servers: {
      import: {
        text: '',
        importing: false,
        canAdd: false,
        preview: { summary: 'Paste a server to see what it is understood as.', understood: false, servers: [], skipped: [] },
        report: {
          summary: 'Added 1 server: files.',
          notes: ['remote: LocalAgent starts servers as local programs and does not connect to web addresses.'],
        },
      },
    },
  }),
  tab('server-removal', 'servers', {
    servers: {
      removal: {
        id: filesystemID,
        name: 'filesystem',
        title: 'Remove "filesystem"?',
        message: "Its tools' permissions are removed with it. This cannot be undone.",
      },
    },
  }),
  tab('skills', 'skills', {}, { size: tall(760) }),
  tab('skills-add', 'skills', {}, { steps: ["menu('skills-add-menu')"] }),
  tab('skills-window', 'skills'),
  tab('skills-empty', 'skills', { skills: noSkills }),
  tab(
    'skill-not-valid',
    'skills',
    {
      skills: {
        rows: skillRows.map((row) => ({ ...row, selected: row.name === 'Broken Skill' })),
        statusMessage: undefined,
        selected: {
          name: 'Broken Skill',
          usable: false,
          text: '---\nname: broken\ndescription: A skill whose name is not its folder\'s.\n---\n\n# Steps\n\nDo it.\n',
        },
      },
    },
    { size: tall(900) }
  ),
  tab('skill-editor', 'skills', { skills: { editor: skillEditor } }, { size: tall(720) }),
  tab('skill-editor-error', 'skills', {
    skills: {
      editor: {
        ...skillEditor,
        title: 'New Skill',
        editing: undefined,
        text: 'not a skill',
        error: 'The file does not begin with a line of three hyphens (---). Start with the name and the description between two such lines.',
      },
    },
  }),
  tab('skill-menu', 'skills', {}, { steps: [rightClick('skill-row', 1)] }),
  tab('skill-removal', 'skills', { skills: { removal: { name: 'release-notes' } } }),
  tab('privacy', 'privacy', { privacy: { statusMessage: 'All analytics were deleted.' } }),
  tab('privacy-delete-everything', 'privacy', {
    privacy: {
      confirmation: {
        action: 'deleteEverything',
        title: 'Delete everything?',
        message: "Removes saved chats, metrics, generation settings, system prompts, model aliases and choices, saved “always allow” folder permissions, the MCP servers with their tools' permissions, and your skills. This also deletes scheduled tasks, their runs and files in their own folders, plus screenshot organizer settings and history. External working folders, filed screenshots and phone pairings remain. This cannot be undone.",
        confirmLabel: 'Delete Everything',
      },
    },
  }),
  // The smallest the window goes: a long path keeps both its ends.
  tab('narrow', 'servers', {}, { size: [700, 440] }),
  tab('narrow-models', 'models', {}, { size: [700, 440] }),
  tab('select-open', 'models', {}, { steps: ["click('models-idle-unload')"] }),
];

module.exports = { scenarios };
