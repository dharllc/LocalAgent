'use strict';

// Fixtures for the Analytics window. A fixture is the object `analytics.snapshot`
// answers (electron/Bridge/AnalyticsBridge.swift). Everything a reader sees in it is a
// string written here, as the app would write it: the window formats none of it, so a
// string that shows up changed on screen is a bug in the window.

// The same numbers on every run: screenshots are compared by eye from one run to the next.
function random(seed) {
  let state = seed;
  return () => {
    state = (state + 0x6d2b79f5) | 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const hour = 3600000;
const day = 24 * hour;
// Sunday, 22 November 2026, early evening.
const now = new Date(2026, 10, 22, 18, 30).getTime();

const dayText = new Intl.DateTimeFormat('en-US', { month: 'short', day: 'numeric', year: 'numeric' });
const timeText = new Intl.DateTimeFormat('en-US', { hour: 'numeric', minute: '2-digit' });
const when = (time) => dayText.format(time) + ' at ' + timeText.format(time);
const speedText = (speed) => (speed === undefined ? '—' : speed.toFixed(1) + ' tok/s');
const pad = (number) => String(number).padStart(2, '0');
const dayOf = (time) => {
  const date = new Date(time);
  return date.getFullYear() + '-' + pad(date.getMonth() + 1) + '-' + pad(date.getDate());
};

const median = (values) => {
  const sorted = [...values].sort((a, b) => a - b);
  const middle = sorted.length >> 1;
  return sorted.length % 2 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2;
};

/**
 * The responses of one model over `days`: a speed that wanders, drops when the app
 * changed version and recovers at the next one, with the odd slow response.
 */
function series({ count = 140, days = 45, speed = 42, seed = 7, versions = ['0.6.0', '0.7.0', '0.8.0'] } = {}) {
  const next = random(seed);
  const start = now - days * day;
  const times = Array.from({ length: count }, () => start + next() * (days * day - hour)).sort((a, b) => a - b);
  const points = times.map((time, index) => {
    const phase = Math.min(versions.length - 1, Math.floor((index / count) * versions.length));
    const level = speed * [1, 0.78, 1.08][phase % 3];
    const slow = next() < 0.05 ? 0.55 : 1;
    const tokensPerSecond = Math.round(level * slow * (0.92 + next() * 0.16) * 10) / 10;
    const outputTokens = 40 + Math.floor(next() * 900);
    return {
      id: 'point-' + seed + '-' + index,
      time: Math.round(time),
      tokensPerSecond,
      outputTokens,
      appVersion: versions[phase],
      detail:
        speedText(tokensPerSecond) + ' · ' + outputTokens.toLocaleString('en-US') + ' tokens · ' + when(time),
    };
  });
  // The rolling median: each response with the four before and the four after it.
  const trend = points.map((point, index) => ({
    time: point.time,
    tokensPerSecond: median(
      points.slice(Math.max(0, index - 4), index + 5).map((neighbour) => neighbour.tokensPerSecond)
    ),
  }));
  const versionChanges = points
    .filter((point, index) => index > 0 && point.appVersion !== points[index - 1].appVersion)
    .map((point) => ({ time: point.time, appVersion: point.appVersion }));
  return { points, trend, versionChanges };
}

const models = [
  { modelRef: 'mlx-community/Qwen3.6-35B-A3B-4bit@a1b2c3d4e5f6', name: 'Qwen3.6-35B-A3B-4bit' },
  { modelRef: 'local/Inkling-2-Mini-8bit@0f9e8d7c6b5a', name: 'Inkling-2-Mini-8bit' },
  { modelRef: 'mlx-community/gemma-4-12b-it-4bit@4d3c2b1a0f9e', name: 'gemma-4-12b-it-4bit' },
  { modelRef: 'example-org/Example-7B-Instruct-8bit@1a2b3c4d5e6f', name: 'Example-7B-Instruct-8bit @1a2b3c4' },
  { modelRef: 'example-org/Example-7B-Instruct-8bit@9f8e7d6c5b4a', name: 'Example-7B-Instruct-8bit @9f8e7d6' },
  { modelRef: 'mlx-community/Llama-4-90B-8bit@77aa88bb99cc', name: 'Llama-4-90B-8bit' },
];

// One row of the model table, written out as the app formats it.
const measured = [
  { speed: 118.4, prompt: 912.6, first: '0.3 s', images: '154.6 tok/s · 3.8 s', rejected: undefined, calls: [0, 0], responses: 312, tokens: '148,906', time: '21m 4s' },
  { speed: 84.2, prompt: 640.1, first: '0.4 s', images: '—', rejected: 0.02, calls: [2, 96], responses: 187, tokens: '96,412', time: '19m 12s' },
  { speed: 61.7, prompt: 488.0, first: '0.6 s', images: '—', rejected: 0.25, calls: [10, 40], responses: 64, tokens: '31,077', time: '8m 31s' },
  { speed: 42.3, prompt: 365.9, first: '0.9 s', images: '98.2 tok/s · 6.1 s', rejected: 0.08, calls: [11, 141], responses: 1284, tokens: '702,155', time: '4h 38m' },
  { speed: 39.8, prompt: 351.4, first: '1.1 s', images: '—', rejected: undefined, calls: [0, 0], responses: 23, tokens: '9,870', time: '4m 8s' },
  { speed: undefined, prompt: undefined, first: '—', images: '—', rejected: undefined, calls: [0, 0], responses: 2, tokens: '9', time: '1s' },
];

const shareText = (share) => (share === undefined ? '—' : Math.round(share * 100) + '%');

function rows(selected, withImages, withTools) {
  return models.map((model, index) => {
    const row = measured[index];
    const cells = {
      name: model.name,
      generationSpeed: speedText(row.speed),
      promptSpeed: speedText(row.prompt),
      timeToFirstToken: row.first,
      responses: row.responses.toLocaleString('en-US'),
      outputTokens: row.tokens,
      generationTime: row.time,
    };
    const values = { responses: row.responses };
    if (row.speed !== undefined) Object.assign(values, { generationSpeed: row.speed, promptSpeed: row.prompt });
    const item = { modelRef: model.modelRef, selected: model.modelRef === selected, cells, values };
    if (withImages) cells.imageTimeToFirstToken = row.images;
    if (withTools) {
      cells.toolRejectionRate = shareText(row.rejected);
      if (row.rejected !== undefined) values.toolRejectionRate = row.rejected;
      item.toolCallsHelp = row.calls[0] + ' of ' + row.calls[1] + ' tool calls rejected';
    }
    return item;
  });
}

const tool = (kind, label, calls, median, errors, denied, malformed) => ({
  kind,
  label,
  calls,
  callsText: calls.toLocaleString('en-US'),
  ...(median === undefined ? {} : { medianDurationMs: median }),
  medianText: median === undefined ? '—' : median < 1000 ? (median / 1000).toFixed(2) + ' s' : (median / 1000).toFixed(1) + ' s',
  errors,
  errorsText: shareText(errors / calls),
  denied,
  deniedText: shareText(denied / calls),
  malformed,
  malformedText: shareText(malformed / calls),
});

const tools = {
  subtitle: 'All models: a tool call is recorded without its model, so only the date range applies.',
  rows: [
    tool('read_file', 'read_file', 412, 40, 12, 0, 4),
    tool('search', 'search', 198, 310, 6, 0, 0),
    tool('run_command', 'run_command', 141, 2400, 21, 9, 1),
    tool('edit_file', 'edit_file', 96, 60, 5, 3, 7),
    tool('mcp', 'MCP server tools', 58, 820, 2, 6, 0),
    tool('unknown', 'No such tool', 3, undefined, 0, 0, 3),
  ],
};

const rangeOptions = [
  { id: 'last24Hours', label: 'Last 24 Hours' },
  { id: 'last7Days', label: 'Last 7 Days' },
  { id: 'last30Days', label: 'Last 30 Days' },
  { id: 'allTime', label: 'All Time' },
  { id: 'custom', label: 'Custom Range' },
];

const notes = [
  'Speeds are medians. Responses with fewer than 8 tokens are counted in the totals but left out of the medians and the chart.',
  'With Images gives the median prompt speed and time to first token of responses to prompts with images; the Prompt and First Token columns leave those responses out.',
  'Rejected is the share of the tool calls a model wrote that could not be accepted as written.',
];

function base(state) {
  return {
    surface: 'analytics',
    version: '0.8.0',
    appearance: 'system',
    state,
    readFailure: 'The analytics could not be read.',
    filters: {
      range: 'allTime',
      rangeOptions,
      isCustomRange: false,
      customStart: dayOf(now - 6 * day),
      customEnd: dayOf(now),
      modelOptions: [],
      isFiltered: false,
    },
    export: {
      canExport: false,
      preparing: false,
      saving: false,
      choices: [{ id: 'responses', title: 'Responses…', enabled: false }],
    },
    showsResponses: false,
    showsTools: false,
  };
}

/** Over an empty database. */
function empty(overrides = {}) {
  return { ...base('empty'), ...overrides };
}

/**
 * A dashboard with responses and tool calls. `options` picks what is in it; `overrides`
 * replaces whole fields of the result, as a scenario needs.
 */
function dashboard(overrides = {}, { images = true, toolCalls = true, scheduledTasks = true, selected = models[3].modelRef, speed } = {}) {
  const chosen = models.find((model) => model.modelRef === selected);
  const index = models.indexOf(chosen);
  const sorted = [...models].sort((a, b) => a.name.localeCompare(b.name));
  const snapshot = base('content');
  snapshot.filters.modelOptions = sorted;
  if (scheduledTasks) {
    snapshot.filters.origin = {
      allLabel: 'Windows and Scheduled Tasks',
      options: [
        { id: 'window', label: 'Windows' },
        { id: 'scheduled_task', label: 'Scheduled Tasks' },
      ],
    };
  }
  snapshot.export = {
    canExport: true,
    preparing: false,
    saving: false,
    choices: [
      { id: 'responses', title: 'Responses…', enabled: true },
      ...(toolCalls ? [{ id: 'toolCalls', title: 'Tool Calls…', enabled: true }] : []),
    ],
  };
  snapshot.showsResponses = true;
  snapshot.showsTools = toolCalls;
  snapshot.tiles = [
    { label: 'Responses', value: '1,872' },
    { label: 'Tokens generated', value: '988,429' },
    { label: 'Time generating', value: '5h 31m' },
    { label: 'Models', value: '6' },
    ...(toolCalls
      ? [
          { label: 'Tool calls', value: '277' },
          { label: 'Tool calls rejected', value: '8%' },
        ]
      : []),
  ];
  snapshot.table = {
    columns: [
      'name',
      'generationSpeed',
      'promptSpeed',
      'timeToFirstToken',
      ...(images ? ['imageTimeToFirstToken'] : []),
      ...(toolCalls ? ['toolRejectionRate'] : []),
      'responses',
      'outputTokens',
      'generationTime',
    ],
    sort: { column: 'generationSpeed', ascending: false },
    selected,
    rows: rows(selected, images, toolCalls),
  };
  snapshot.speedOverTime = {
    model: chosen,
    modelOptions: models,
    ...(speed ?? series({ speed: measured[index].speed ?? 40, seed: 7 + index })),
  };
  snapshot.notes = notes.filter((note) => (images || !note.startsWith('With Images')) && (toolCalls || !note.startsWith('Rejected')));
  if (toolCalls) snapshot.tools = tools;
  return { ...snapshot, ...overrides };
}

/** Tool calls in the date range, and a model filter that matches no response in it. */
function toolsOnly(overrides = {}) {
  const snapshot = dashboard();
  for (const key of ['tiles', 'table', 'speedOverTime', 'notes']) delete snapshot[key];
  return {
    ...snapshot,
    showsResponses: false,
    filters: { ...snapshot.filters, range: 'last7Days', model: models[5].modelRef, isFiltered: true },
    responsesNotice: {
      title: 'No Matching Responses',
      message:
        'No response was recorded for this date range, model and origin. The tool calls of the date range are below: only the date range applies to them.',
      systemImage: 'line.3.horizontal.decrease.circle',
      offersReset: true,
    },
    ...overrides,
  };
}

module.exports = { dashboard, empty, toolsOnly, series, models, tools, now };
