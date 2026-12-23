'use strict';

// Draws the built renderer in every state worth reviewing and writes one PNG for each
// to .context/gallery/. Development only: it runs under the `electron` binary from
// node_modules, with a fixture in place of the app, and is never packaged.
//
//   npm run gallery                 every scenario, light and dark
//   npm run gallery -- transcript   only the scenarios whose name contains a word
//
// The pages are served by the app's own protocol handler and content security policy
// (main/policy.cjs) and talk through the app's own sandboxed preload, so what is drawn
// here is what the packaged window draws. Only the far end is different: this file
// answers the window's requests from a fixture, where the app would ask Swift.
// Windows are never shown and the app takes no focus.
const { app, BrowserWindow, ipcMain, protocol, session } = require('electron');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { configureChromium, offlineSession, lockWindow, surfaces } = require('../main/policy.cjs');
const { parse, htmlText } = require('./gallery/markdown.cjs');
// One file of scenarios for each kind of window. A window other than a chat names its
// kind (`surface`) or its page (`entry`), and may name the test id that says it has
// drawn (`ready`) and what the app answers it (`answer`).
const scenarios = [
  ...require('./gallery/phone-scenarios.cjs').scenarios,
  ...require('./gallery/scenarios.cjs').scenarios,
  ...require('./gallery/settings-scenarios.cjs').scenarios,
  ...require('./gallery/analytics-scenarios.cjs').scenarios,
  ...require('./gallery/tasks-scenarios.cjs').scenarios,
  ...require('./gallery/scenarios-design.cjs').scenarios,
];

const root = path.resolve(__dirname, '..');
const output = path.resolve(root, process.env.LOCALAGENT_GALLERY_OUTPUT || '../.context/gallery');
// Another build of the renderer can be drawn by naming its directory.
const built = path.resolve(process.env.LOCALAGENT_GALLERY_RENDERER || path.join(root, 'build/renderer'));
const filters = process.argv.slice(2).filter((value) => !value.startsWith('-'));
const scale = 2;
const pause = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

// What a scenario's steps can call, in the page.
const helpers = `
  const find = (id, index = 0) => {
    const node = document.querySelectorAll('[data-testid="' + id + '"]')[index];
    if (!node) throw new Error('Nothing on the page is called ' + id);
    return node;
  };
  const click = (id, index) => find(id, index).click();
  const menu = (id, index) =>
    find(id, index).dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, button: 0, pointerType: 'mouse' }));
  const type = (id, text) => {
    const field = find(id);
    field.focus();
    field.value = text;
    field.dispatchEvent(new Event('input', { bubbles: true }));
  };
  const hover = (id, index) => {
    const node = find(id, index);
    node.dispatchEvent(new PointerEvent('pointermove', { bubbles: true, pointerType: 'mouse' }));
    node.focus();
  };
  const key = (name) => document.dispatchEvent(new KeyboardEvent('keydown', { key: name, bubbles: true }));
`;

// What each window is showing: webContents id -> { scenario, snapshot }.
const shown = new Map();

function answer(contents, command, args) {
  const { scenario, snapshot } = shown.get(contents.id);
  if (scenario.fails?.includes(command)) throw new Error('Scripted failure');
  if (scenario.answers?.[command]) return scenario.answers[command](args);
  if (scenario.answer) return scenario.answer(command, args, snapshot);
  switch (command) {
    case 'snapshot':
    case 'settings.snapshot':
      return snapshot;
    case 'markdown':
      return args.html ? htmlText(args.text) : parse(args.text, args.streaming);
    case 'changelog':
      return JSON.parse(execFileSync(path.join(root, '../scripts/version.sh'), ['bundle'], { encoding: 'utf8' })).changelog;
    case 'attachmentPreview':
      return scenario.previews?.(args.id) ?? { id: args.id, name: '', detail: '', kind: 'text', text: '' };
    case 'aux.pages':
      return { heights: {}, failed: [] };
    case 'thinking':
      // Enough of the app for a fixture to be clicked through.
      snapshot.messages = snapshot.messages.map((row) =>
        row.id === args.id ? { ...row, showsThinking: args.open } : row
      );
      contents.send('localagent:changed');
      return null;
    default:
      return null;
  }
}

async function draw(profile, scenario, theme) {
  const [width, height] = scenario.size ?? [1120, 740];
  const win = new BrowserWindow({
    show: false,
    // Twice the window at twice the zoom: the same layout, drawn with the pixels of
    // a Retina display whatever screen this Mac has.
    width: width * scale,
    height: height * scale,
    useContentSize: true,
    enableLargerThanScreen: true,
    webPreferences: {
      zoomFactor: scale,
      preload: path.join(root, 'main/preload.cjs'),
      session: profile,
      contextIsolation: true,
      sandbox: true,
      nodeIntegration: false,
    },
  });
  shown.set(win.webContents.id, { scenario, snapshot: { ...scenario.snapshot, appearance: theme } });
  const problems = [];
  lockWindow(win.webContents);
  win.webContents.on('console-message', (event) => {
    if (event.level === 'error' || /Content Security Policy/.test(event.message)) problems.push(event.message);
  });
  try {
    const kind = scenario.surface ?? 'chat';
    const anchor = scenario.ready ?? (kind === 'chat' ? 'composer' : kind);
    await win.loadURL(scenario.entry ?? surfaces.get(kind).entry);
    const page = (code) => win.webContents.executeJavaScript(`{ ${helpers}; ${code} }`);
    await page(`new Promise((resolve) => {
      const ready = () => document.querySelector('[data-testid="${anchor}"]') ? resolve() : requestAnimationFrame(ready);
      ready();
    })`);
    await pause(150);
    for (const step of scenario.steps ?? []) {
      const sent = step.match(/^command\('(\w+)'\)$/);
      if (sent) win.webContents.send('localagent:command', sent[1]);
      else await page(step + '; undefined');
      await pause(250);
    }
    await pause(scenario.settle ?? 350);
    const image = await win.webContents.capturePage();
    const file = path.join(output, scenario.name + '-' + theme + '.png');
    fs.writeFileSync(file, image.toPNG());
    const size = image.getSize();
    process.stdout.write(`${path.basename(file)}  ${size.width}x${size.height}\n`);
    for (const problem of problems) process.stdout.write('  ! ' + problem + '\n');
    return problems.length;
  } finally {
    shown.delete(win.webContents.id);
    win.destroy();
  }
}

async function main() {
  if (!fs.existsSync(path.join(built, 'index.html')))
    throw new Error('Build the renderer first: npm run build:renderer');
  fs.mkdirSync(output, { recursive: true });
  app.setPath('userData', fs.mkdtempSync(path.join(os.tmpdir(), 'localagent-gallery-')));
  configureChromium(app, protocol);
  app.dock?.hide();
  app.on('window-all-closed', () => {});
  await app.whenReady();
  ipcMain.handle('localagent:request', (event, command, args) => {
    try {
      return { ok: true, value: answer(event.sender, command, args) };
    } catch {
      return { ok: false };
    }
  });
  ipcMain.handle('localagent:drop', () => ({ ok: true, value: null }));
  const profile = session.fromPartition('gallery', { cache: false });
  await offlineSession(profile, built);
  const phoneProfile = session.fromPartition('gallery-phone', { cache: false });
  await offlineSession(phoneProfile, path.join(root, 'build/phone-gallery'));
  let problems = 0;
  for (const scenario of scenarios) {
    if (filters.length && !filters.some((filter) => scenario.name.includes(filter))) continue;
    for (const theme of scenario.themes ?? ['light', 'dark']) problems += await draw(scenario.phone ? phoneProfile : profile, scenario, theme);
  }
  process.stdout.write(`Wrote ${output}${problems ? ' with ' + problems + ' console problems' : ''}\n`);
  app.exit(problems ? 1 : 0);
}

main().catch((error) => {
  process.stderr.write(String(error.stack || error) + '\n');
  app.exit(1);
});
