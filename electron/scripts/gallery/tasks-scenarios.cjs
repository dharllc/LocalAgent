'use strict';

// The Tasks window, in every state worth reviewing. See scenarios.cjs for what an entry
// holds, and analytics-scenarios.cjs for what makes a scenario another window's.
const { origin, surfaces } = require('../../main/policy.cjs');
const f = require('./tasks-fixtures.cjs');

const { width, height, minWidth, minHeight } = surfaces.get('tasks').window;
const tasks = (name, snapshot, extra = {}) => ({
  name: 'tasks-' + name,
  entry: origin + '/tasks.html',
  ready: 'tasks',
  size: [width, height],
  snapshot,
  answer: (command, _args, shown) => (command === 'tasks.snapshot' ? shown : null),
  ...extra,
});
const smallest = [minWidth, minHeight];

const scenarios = [
  // No task yet: the invitation, with and without the offer of the screenshot organizer.
  tasks('empty', f.none()),
  tasks('empty-no-offer', f.none({ organizerOffer: undefined })),
  tasks('empty-minimum', f.none(), { size: smallest }),
  // Several tasks, an instructions task selected, one of each way a run can end.
  tasks('list', f.several()),
  tasks('list-offer', f.chatTask()),
  tasks('list-own-folder', f.ownFolder()),
  tasks('list-tall', f.several(), { size: [width, 1100] }),
  tasks('under-way', f.underWay()),
  tasks('paused', f.paused()),
  tasks('unusable', f.unusable()),
  tasks('organizer-off', f.organizerOff()),
  tasks('organizer-watching', f.organizerWatching(), { size: [width, 1100] }),
  tasks('problem', f.organizerOff({ problem: 'Choose a model for the task first.' })),
  // The form: blank, weekly with a chosen folder, and each way to run and to schedule.
  tasks('form-blank', f.formBlank()),
  tasks('form-weekly', f.formWeekly()),
  tasks('form-agent-own-folder', f.formAgentOwnFolder()),
  tasks('form-chat', f.formChat()),
  tasks('form-hourly', f.formHourly()),
  tasks('form-cron', f.formCron()),
  tasks('form-cron-problem', f.formCronProblem()),
  tasks('form-cron-minimum', f.formCronProblem(), { size: smallest }),
  tasks('form-minimum', f.formWeekly(), { size: smallest }),
  tasks('form-problem', f.formWeekly({ problem: 'The task could not be saved: the folder is gone.' })),
  tasks('organizer-settings', f.organizerSettings()),
  tasks('organizer-settings-minimum', f.organizerSettings(), { size: smallest }),
  tasks('delete', f.several(), { steps: [`click('tasks-delete')`] }),
  tasks('delete-own-folder', f.ownFolder(), { steps: [`click('tasks-delete')`] }),
  // The longest names and paths, at the smallest the window goes.
  tasks('long-minimum', f.long(), { size: smallest }),
  tasks('long', f.long()),
  tasks('long-form-minimum', f.longForm(), { size: smallest }),
  tasks('model-menu', f.formWeekly(), { steps: [`menu('tasks-form-model')`] }),
];

module.exports = { scenarios };
