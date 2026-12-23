import fs from 'node:fs';
import path from 'node:path';
import { describe, expect, test } from 'vitest';

// WCAG 2.2 contrast for the design tokens, in every theme the app can show: each pair of
// a colour and what it is drawn on that the chat, Settings and Analytics windows use.
// A new token that carries text, or outlines a control, needs a pair here; the last test
// finds a text or a fill colour used in a component that has none.
const css = fs.readFileSync(path.join(import.meta.dirname, '../../renderer/src/styles/theme.css'), 'utf8');

function block(selector: string): Record<string, string> {
  const start = css.indexOf('\n' + selector + ' {');
  if (start < 0) throw new Error('No theme block ' + selector);
  const body = css.slice(css.indexOf('{', start) + 1, css.indexOf('\n}', start));
  const tokens: Record<string, string> = {};
  for (const [, name, value] of body.matchAll(/--([\w-]+):\s*(#[0-9a-fA-F]{6});/g)) tokens[name] = value;
  return tokens;
}

const channels = (hex: string) => [0, 1, 2].map((index) => parseInt(hex.slice(1 + index * 2, 3 + index * 2), 16));

function luminance(hex: string) {
  const [r, g, b] = channels(hex).map((value) => {
    const share = value / 255;
    return share <= 0.04045 ? share / 12.92 : ((share + 0.055) / 1.055) ** 2.4;
  });
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

export function contrast(a: string, b: string) {
  const [dark, light] = [luminance(a), luminance(b)].sort((x, y) => x - y);
  return (light + 0.05) / (dark + 0.05);
}

const light = block(':root');
const dark = { ...light, ...block('.dark') };
const anonymous = { ...dark, ...block('.dark.anonymous') };
type Theme = Record<string, string>;

/**
 * A colour as the page draws it. `token` is the token; `token/40@base` is the token let
 * down to 40% over `base`, as a translucent background (`bg-accent/70`) is composited on
 * what it lies on.
 */
function paint(theme: Theme, spec: string): string {
  const [own, base] = spec.split(/@(.*)/s);
  const [name, alpha] = own.split('/');
  const colour = theme[name];
  if (!colour) throw new Error('No token ' + name);
  if (!alpha) return colour;
  const under = channels(paint(theme, base));
  const share = Number(alpha) / 100;
  return (
    '#' +
    channels(colour)
      .map((value, index) => Math.round(share * value + (1 - share) * under[index]).toString(16).padStart(2, '0'))
      .join('')
  );
}

const surfaces = ['background', 'card', 'popover', 'muted', 'secondary', 'accent', 'sidebar', 'sidebar-accent'];
const tints = ['destructive-subtle', 'success-subtle', 'warning-subtle', 'info-subtle'];

// Text and icons that carry meaning, at 4.5:1. [text, background]
const text: [string, string][] = [
  ...surfaces.flatMap((surface): [string, string][] => [
    ['foreground', surface],
    ['muted-foreground', surface],
  ]),
  ['card-foreground', 'card'],
  ['popover-foreground', 'popover'],
  ['secondary-foreground', 'secondary'],
  ['accent-foreground', 'accent'],
  ['sidebar-foreground', 'sidebar'],
  ['sidebar-foreground', 'sidebar-accent'],
  ['sidebar-accent-foreground', 'sidebar-accent'],
  // A filled button or badge.
  ['primary-foreground', 'primary'],
  ['destructive-foreground', 'destructive'],
  // The tooltip is the inverse of the page.
  ['background', 'foreground'],
  // The accent and the semantic colours as text or icons, wherever they are drawn.
  ...['primary', 'destructive', 'success', 'warning', 'info'].flatMap((token): [string, string][] => [
    [token, 'background'],
    [token, 'card'],
    [token, 'popover'],
    [token, 'muted'],
    [token, 'sidebar'],
    [token, 'accent'],
    [token, 'code'],
  ]),
  ['primary', 'sidebar-accent'],
  ['destructive', 'sidebar-accent'],
  // The anonymous badge.
  ['primary', 'secondary'],
  // A banner, a diff line, a badge on its own tint, with the words around it.
  ['destructive', 'destructive-subtle'],
  ['success', 'success-subtle'],
  ['warning', 'warning-subtle'],
  ['info', 'info-subtle'],
  ...tints.flatMap((tint): [string, string][] => [
    ['foreground', tint],
    ['muted-foreground', tint],
  ]),
  // The transcript: a message of yours, code and its colours.
  ['bubble-foreground', 'bubble'],
  ['muted-foreground', 'bubble'],
  ['code-foreground', 'code'],
  ['muted-foreground', 'code'],
  ...['keyword', 'string', 'number', 'comment', 'property'].map((kind): [string, string] => ['syntax-' + kind, 'code']),
  // A selected row in Settings: the accent let down over the card, with a server's or a
  // skill's state on it in its colour and in words.
  ...['foreground', 'muted-foreground', 'destructive', 'success', 'warning'].map((token): [string, string] => [
    token,
    'accent/70@card',
  ]),
  // A row pointed at in the Settings navigation.
  ['sidebar-foreground', 'sidebar-accent/60@sidebar'],
  // A permission prompt, tinted, in its tool row.
  ...['foreground', 'muted-foreground', 'warning'].map((token): [string, string] => [token, 'warning-subtle/45@card']),
  // A destructive menu item under the pointer (light; dark is below).
  ['destructive', 'destructive/10@popover'],
  // The chosen segment of a segmented control: raised on the track in light, the track's
  // input colour let down over it in dark.
  ['foreground', 'input/50@muted'],
  ['muted-foreground', 'muted'],
  // The file being dropped onto the window.
  ['primary', 'background/90@foreground'],
  // A chart's words (its axes, its labels, the unit) are muted text on its card; its
  // tooltip is a popover.
  ['muted-foreground', 'card'],
];

// Pairs that exist only in the dark themes.
const darkText: [string, string][] = [['destructive', 'destructive/20@popover']];

// What marks a control's edge or its focus, at 3:1 (WCAG 1.4.11), on every surface a
// control sits on: a selected or pointed-at row (--accent) included. --border only
// separates regions that are also told apart by position, so it is not held to this.
const controls: [string, string][] = [...['background', 'card', 'popover', 'sidebar', 'muted', 'accent', 'accent/70@card']].flatMap(
  (surface): [string, string][] => [
    ['input', surface],
    ['ring', surface],
    ['primary', surface],
  ]
);
// A button that removes, outlined in the destructive colour.
controls.push(['destructive', 'background'], ['destructive', 'card']);

// A chart's marks, and the rules drawn through them, on the card a chart sits in.
// The first slot is the one a single measure uses; the next is the first a second
// series would take. Later slots are lighter and are labelled where they are used.
//
// Not held here, on purpose: --chart-grid, a hairline behind the marks; --chart-axis, the
// baseline and the rule at the response under the pointer, beside numbered ticks and the
// point's own tooltip; and the accent let down to 45% for the speed chart's points and the
// bars of the models not selected in the Models table. Each of those points is read from the
// median line through them and from its tooltip, and each bar has its value as text on its
// own line of the table.
const marks: [string, string][] = ['card', 'background'].flatMap((surface): [string, string][] => [
  ['chart-1', surface],
  ['chart-2', surface],
]);

describe.each([
  ['light', light, false],
  ['dark', dark, true],
  ['anonymous', anonymous, true],
])('%s theme', (_name, theme, isDark) => {
  test.each([...text, ...(isDark ? darkText : [])])('%s on %s is readable (4.5:1)', (foreground, background) => {
    expect(contrast(paint(theme, foreground), paint(theme, background))).toBeGreaterThanOrEqual(4.5);
  });
  test.each(controls)('%s on %s is visible (3:1)', (foreground, background) => {
    expect(contrast(paint(theme, foreground), paint(theme, background))).toBeGreaterThanOrEqual(3);
  });
  test.each(marks)('%s on %s is visible as a mark (3:1)', (mark, surface) => {
    expect(contrast(theme[mark], theme[surface])).toBeGreaterThanOrEqual(3);
  });
  test('the axis stands out from the grid behind the marks', () => {
    expect(contrast(theme['chart-axis'], theme.card)).toBeGreaterThan(contrast(theme['chart-grid'], theme.card));
  });
});

test('every theme defines the same tokens, as six-digit hex', () => {
  const names = Object.keys(light).sort();
  expect(Object.keys(block('.dark')).sort()).toEqual(names);
  expect(names.length).toBeGreaterThanOrEqual(40);
  const declared = [...css.matchAll(/^\s*--([\w-]+):\s*([^;]+);/gm)].filter(([, name]) => name !== 'shadow-color');
  for (const [, name, value] of declared) expect(value, name).toMatch(/^#[0-9a-f]{6}$/);
});

test('the contrast formula matches the reference values', () => {
  expect(contrast('#000000', '#ffffff')).toBeCloseTo(21, 5);
  expect(contrast('#777777', '#ffffff')).toBeCloseTo(4.48, 2);
  expect(paint({ a: '#000000', b: '#ffffff' }, 'a/50@b')).toBe('#808080');
});

// Every colour a component writes text in has its pair above, and so has every colour a
// component fills behind text. A fill that never has text on it is named here, with why.
test('every text colour and every background the windows use is held to a pair', () => {
  const root = path.join(import.meta.dirname, '../../renderer/src');
  const source = fs
    .readdirSync(root, { recursive: true, withFileTypes: true })
    .filter((entry) => entry.isFile() && /\.tsx?$/.test(entry.name))
    .map((entry) => fs.readFileSync(path.join(entry.parentPath, entry.name), 'utf8'))
    .join('\n');
  const tokens = Object.keys(light);
  const used = (prefix: string) =>
    new Set(
      [...source.matchAll(new RegExp(`(?<![\\w-])(?:[\\w-]+:)*${prefix}-([a-z0-9-]+)(?:/\\d+)?(?![\\w-])`, 'g'))]
        .map(([, name]) => name)
        .filter((name) => tokens.includes(name))
    );
  const paired = (token: string, side: 0 | 1) =>
    [...text, ...darkText].some((pair) => pair[side].split(/[/@]/).includes(token));
  for (const token of used('text')) expect(paired(token, 0), 'text-' + token).toBe(true);
  // Fills no text is drawn on: a separator, a switch's track and its thumb in the dark, a
  // slider's thumb, a progress bar, a status dot, the dimming behind a dialog, the bar under
  // a model's name.
  const fills = new Set([
    'border', 'input', 'primary-foreground', 'knob', 'scrim', 'muted-foreground', 'warning', 'info', 'chart-1',
  ]);
  for (const token of used('bg')) expect(paired(token, 1) || fills.has(token), 'bg-' + token).toBe(true);
});
