'use strict';

const library = {
  models: [{ id: 'a', name: 'Qwen4-35B-A3B', tools: true, selected: true }],
  folder: '~/Projects/Trailguide',
  groups: [
    {
      title: 'Today',
      chats: [
        {
          id: 'a',
          type: 'agent',
          title: 'Fix the trail search filters',
          status: 'needsPermission',
          mark: 'Waiting for your permission',
        },
        { id: 'b', type: 'chat', title: 'Weekend trip to Big Sur', status: 'running', mark: 'Working' },
        { id: 'c', type: 'agent', title: 'Review the offline map cache', status: 'unread', mark: 'New response' },
      ],
    },
    {
      title: 'Yesterday',
      chats: [
        { id: 'd', type: 'chat', title: 'Field notes from Point Lobos' },
        { id: 'e', type: 'agent', title: 'Simplify the elevation chart' },
        { id: 'f', type: 'chat', title: 'A guide to coastal wildflowers' },
      ],
    },
  ],
  tasks: [
    { id: 'tests', name: 'Run the test suite', type: 'agent', chat: 'a' },
    { id: 'review', name: 'Review recent changes', type: 'agent' },
    { id: 'writing', name: 'Morning writing prompt', type: 'chat' },
  ],
};
const chat = {
  id: 'a',
  type: 'agent',
  title: library.groups[0].chats[0].title,
  model: library.models[0].name,
  folder: library.folder,
  busy: true,
  turn: '1',
  messages: [
    {
      id: '1',
      role: 'user',
      text: 'Check why the distance filter ignores short trails and run the relevant tests.',
      calls: [],
    },
    {
      id: '2',
      role: 'assistant',
      text: 'The filter rounds distances down to whole miles. I’ll run the search tests to confirm the failure.',
      calls: [
        {
          id: 'run',
          name: 'run_command',
          permission: {
            title: 'Run this command?',
            kind: 'command',
            subject: library.folder,
            summary: 'Time limit: 30 seconds',
            detail: 'swift test --filter TrailSearchTests',
            allowOnceLabel: 'Allow Once',
            denyLabel: 'Deny',
          },
        },
      ],
    },
  ],
};
const base = {
  phone: true,
  size: [390, 844],
  entry: 'localagent://app/gallery.html',
  ready: 'phone-home',
  snapshot: { library, chat },
};
exports.scenarios = [
  { ...base, name: 'phone-pair', ready: 'phone-pair', snapshot: { pair: true } },
  { ...base, name: 'phone-home' },
  { ...base, name: 'phone-tasks', steps: ["click('phone-tasks')"] },
  { ...base, name: 'phone-agent', steps: ["click('phone-new')", "click('phone-agent')"] },
  { ...base, name: 'phone-permission', steps: ["click('phone-chat')"] },
];
