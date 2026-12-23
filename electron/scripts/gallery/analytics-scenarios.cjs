'use strict';

// The Analytics window, in every state worth reviewing. See scenarios.cjs for what an
// entry holds; these add the three things that make a scenario another window's:
//
//   entry   the page the window loads
//   ready   the test id that is on the page once it has drawn
//   answer  (command, args, snapshot) => what the app answers
const { origin } = require('../../main/policy.cjs');
const { dashboard, empty, toolsOnly, series, models } = require('./analytics-fixtures.cjs');

const size = [940, 780];
const analytics = (name, snapshot, extra = {}) => ({
  name: 'analytics-' + name,
  entry: origin + '/analytics.html',
  ready: 'analytics',
  size,
  snapshot,
  answer: (command, _args, shown) => (command === 'analytics.snapshot' ? shown : null),
  ...extra,
});

// The pointer over the speed chart, part of the way along it.
const pointAt = (share) =>
  `{ const area = find('speed-hover').getBoundingClientRect();
     find('speed-hover').dispatchEvent(new PointerEvent('pointermove', {
       bubbles: true, pointerType: 'mouse',
       clientX: area.left + area.width * ${share}, clientY: area.top + area.height / 2 })); }`;
const scrollTo = (testid) => `find('${testid}').scrollIntoView({ block: 'start' })`;

const filtered = dashboard(
  { tiles: [
      { label: 'Responses', value: '212' },
      { label: 'Tokens generated', value: '104,880' },
      { label: 'Time generating', value: '41m 12s' },
      { label: 'Models', value: '1' },
      { label: 'Tool calls', value: '38' },
      { label: 'Tool calls rejected', value: '8%' },
    ] },
  { speed: series({ count: 34, days: 7, speed: 42.3, seed: 21, versions: ['0.8.0'] }) }
);
filtered.filters = {
  ...filtered.filters,
  range: 'custom',
  isCustomRange: true,
  customStart: '2026-11-16',
  customEnd: '2026-11-22',
  model: models[3].modelRef,
  origin: { ...filtered.filters.origin, value: 'window' },
  isFiltered: true,
};
filtered.table = { ...filtered.table, rows: filtered.table.rows.filter((row) => row.selected) };
filtered.speedOverTime = { ...filtered.speedOverTime, modelOptions: [models[3]] };
filtered.export = { ...filtered.export, message: 'Exported 1,872 responses.' };

const plain = dashboard({}, { images: false, toolCalls: false, scheduledTasks: false });

const scenarios = [
  analytics('empty', empty()),
  analytics('dashboard', dashboard()),
  // The whole page in one picture, taller than a window opens.
  analytics('dashboard-tall', dashboard(), { size: [940, 1080] }),
  // A wide window: the names whole, and their bars longer.
  analytics('dashboard-wide', dashboard(), { size: [1360, 1040] }),
  // Someone who uses neither images nor tools: four totals, six columns, one export.
  analytics('dashboard-plain', plain, { size: [940, 820] }),
  analytics('filtered', filtered, { size: [940, 1040] }),
  analytics('tools', dashboard(), { steps: [scrollTo('section-tools')] }),
  analytics('tools-only', toolsOnly()),
  analytics('tooltip', dashboard(), { steps: [scrollTo('section-speed'), pointAt(0.62)] }),
  analytics('tooltip-edge', dashboard(), { steps: [scrollTo('section-speed'), pointAt(0.995)] }),
  analytics('minimum', dashboard(), { size: [800, 460] }),
  analytics('minimum-charts', dashboard(), { size: [800, 460], steps: [scrollTo('section-speed')] }),
  analytics('minimum-filtered', filtered, { size: [800, 460] }),
  analytics('no-matches', {
    ...empty({ state: 'noMatches' }),
    filters: { ...dashboard().filters, range: 'last24Hours', model: models[5].modelRef, isFiltered: true },
    export: dashboard().export,
  }),
  analytics('failed', empty({ state: 'failed' })),
  analytics('range-menu', dashboard(), { steps: ["menu('filter-range')"] }),
  analytics('model-menu', dashboard(), { steps: ["menu('filter-model')"] }),
  analytics('export-menu', dashboard(), { steps: ["menu('export-button')"] }),
  analytics('few-points', dashboard({}, { speed: series({ count: 3, days: 40, speed: 20, seed: 3, versions: ['0.7.0', '0.8.0'] }) }), {
    steps: [scrollTo('section-speed')],
  }),
  // As many responses as the app ever sends for one chart, over half a year.
  analytics(
    'many-points',
    dashboard({}, { speed: series({ count: 1000, days: 180, speed: 42.3, seed: 5, versions: ['0.4.0', '0.5.0', '0.6.0', '0.6.1', '0.7.0', '0.8.0'] }) }),
    { steps: [scrollTo('section-speed'), pointAt(0.3)] }
  ),
  analytics('no-points', dashboard({}, { speed: { points: [], trend: [], versionChanges: [] } }), {
    steps: [scrollTo('section-speed')],
  }),
];

module.exports = { scenarios };
