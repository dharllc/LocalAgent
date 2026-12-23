import { act, fireEvent, render, screen, within } from '@testing-library/react';
import { expect, test } from 'vitest';
import { App } from '@/surfaces/chat/app';
import { Composer } from '@/surfaces/chat/composer';
import { EmptyState } from '@/surfaces/chat/empty-state';
import { seedText, wholeNumber } from '@/surfaces/chat/generation-settings';
import { ModelPicker } from '@/surfaces/chat/model-picker';
import { createPictures } from '@/surfaces/chat/pictures';
import { Sidebar } from '@/surfaces/chat/sidebar';
import { createChatStore } from '@/surfaces/chat/store';
import { progressFraction } from '@/surfaces/chat/tool-image';
import { Transcript } from '@/surfaces/chat/transcript';
import type { FullToolImage, Snapshot, ToolImage, ToolKind, ToolState } from '@/surfaces/chat/types';
import {
  agent,
  assistant,
  call,
  chat,
  file,
  inspector,
  model,
  permission,
  thumbnail,
  user,
} from '../../scripts/gallery/fixtures.cjs';
import { chatSettings, own } from '../../scripts/gallery/parity-fixtures.cjs';
import { fakeApp, renderChat, root, settle } from './harness';

// What the chat window draws (first written for parity with the former SwiftUI one): skills, generated images,
// the inspector, the chat's own generation settings, and the fields it reads one by one.

const transcript = <Transcript messagesRef={{ current: null }} />;
const composer = <Composer pickerOpen={false} onPickerOpenChange={() => {}} />;
const pointerDown = (node: Element) => fireEvent.pointerDown(node, { button: 0, ctrlKey: false, pointerType: 'mouse' });

/** The whole window, over an app that answers from a fixture. */
async function open(snapshot: Snapshot) {
  const app = fakeApp(snapshot);
  const store = createChatStore(app.api, (callback) => {
    queueMicrotask(callback);
    return 1;
  });
  const view = render(<App store={store} api={app.api} />, { container: root() });
  await settle();
  return { ...view, app, store };
}

const png = thumbnail;
const picture = (extra = {}) => ({ id: 'picture-1', label: 'Generated image', width: 1344, height: 768, thumbnail: png, ...extra });
const full = (image: string): FullToolImage => ({ id: 'picture-1', label: 'Generated image', width: 1344, height: 768, image });
const imageCall = (images: ToolImage[] = [picture()]) =>
  call('generate_image', 'A red kite over a beach', 'Done', { duration: '24 s', images });

// Skills

test('the Tools menu lists the skills the chat is offered and leads to Settings > Skills', async () => {
  const { app } = await open(agent({ messages: [user('Go'), assistant('Done')] }));
  const trigger = screen.getByTestId('tools-trigger');
  fireEvent.pointerMove(trigger);
  await settle();
  await act(() => new Promise((resolve) => setTimeout(resolve, 600)));
  // How many of each, in the app's words, before it is opened.
  expect(screen.getByRole('tooltip').textContent).toBe('2 Servers · 2 Skills');
  pointerDown(trigger);
  await settle();
  // The button shows that its menu is open; its tooltip's state does not hide that.
  expect(trigger.dataset.state).toBe('open');
  const options = screen.getAllByTestId('skill-option');
  expect(options.map((option) => option.dataset.id)).toEqual(['release-notes', 'swift-style']);
  expect(options.map((option) => option.dataset.used)).toEqual(['true', 'false']);
  expect(options[0].textContent).toContain('Used in this chat · Writes release notes');
  expect(screen.queryByTestId('skills-notice')).toBeNull();
  fireEvent.click(options[1]);
  await settle();
  // The app is told which skill first; then Settings is opened on its tab.
  expect(app.calls.slice(-2)).toMatchObject([
    { command: 'skillSettings', args: { name: 'swift-style', expectedChatID: 'c-2' } },
    { command: 'aux.settings', args: { tab: 'skills' } },
  ]);
  pointerDown(trigger);
  await settle();
  fireEvent.click(screen.getByTestId('skills-settings'));
  await settle();
  expect(app.sent('skillSettings').at(-1)).not.toHaveProperty('name');
  expect(app.sent('aux.settings').at(-1)).toMatchObject({ tab: 'skills' });
});

test('a button that opens a popover looks pressed while it is open, and its tooltip waits', async () => {
  // The model picker, a response's measurements and the context meter: each popover's
  // trigger is outside the button's tooltip, so the popover's state is what it shows.
  await open(chat({ messages: [user('Hi'), assistant('Hello')] }));
  const picker = screen.getByTestId('model-trigger');
  expect(picker.dataset.state).toBe('closed');
  fireEvent.click(picker);
  await settle();
  expect(screen.getByTestId('model-picker')).toBeTruthy();
  expect(picker.dataset.state).toBe('open');
  expect(screen.queryByRole('tooltip')).toBeNull();
  fireEvent.keyDown(document.activeElement ?? document.body, { key: 'Escape' });
  await settle();
  expect(picker.dataset.state).toBe('closed');
  for (const testid of ['message-stats', 'context-meter']) {
    const trigger = screen.getByTestId(testid);
    fireEvent.click(trigger);
    await settle();
    expect(trigger.dataset.state, testid).toBe('open');
    fireEvent.keyDown(document.activeElement ?? document.body, { key: 'Escape' });
    await settle();
    expect(trigger.dataset.state, testid).toBe('closed');
  }
});

test('an agent chat without a folder says why it is offered no skills; a plain chat has no tools', async () => {
  const folderless = await open(agent({ folder: undefined }));
  pointerDown(screen.getByTestId('tools-trigger'));
  await settle();
  expect(screen.getByTestId('skills-notice').textContent).toBe('Skills are offered in a chat that has a working folder.');
  expect(screen.queryAllByTestId('skill-option')).toEqual([]);
  expect(screen.getByTestId('skills-settings').textContent).toBe('Skills…');
  folderless.unmount();
  await open(chat());
  expect(screen.queryByTestId('tools-trigger')).toBeNull();
});

test('a skill prompt shows the SKILL.md diff and the files that come with it, and has no "always allow"', async () => {
  const waiting = call('save_skill', 'tools/release-notes', 'Needs permission', {
    permission: permission('diff', {
      title: 'Add this skill?',
      subject: 'release-notes',
      summary: '+2 −0 lines in SKILL.md · copied from tools/release-notes with 2 other files',
      lines: [
        { kind: 'added', text: '+# Release notes' },
        { kind: 'added', text: '+Group the commits.' },
      ],
      files: ['scripts/collect.sh', 'templates/notes.md'],
      caution: 'A skill is offered to the model in every agent chat from then on. Saving one always asks.',
    }),
  });
  const { app } = await renderChat(transcript, agent({ messages: [assistant('', { calls: [waiting] })] }));
  const prompt = screen.getByTestId('permission-prompt');
  expect(within(prompt).getByRole('heading').textContent).toBe('Add this skill?');
  expect(screen.getByTestId('permission-subject').textContent).toBe('release-notes');
  expect(screen.getByTestId('permission-summary').textContent).toContain('copied from tools/release-notes with 2 other files');
  expect(prompt.querySelectorAll('[data-diff="added"]')).toHaveLength(2);
  expect(screen.getByTestId('permission-files').textContent).toBe('scripts/collect.sh\ntemplates/notes.md');
  expect(prompt.textContent).toContain('Saving one always asks.');
  // Saving a skill asks every time: nothing here can stop it asking.
  expect(screen.queryByTestId('permission-always-allow')).toBeNull();
  expect(within(prompt).getAllByRole('button').map((button) => button.textContent)).toEqual(['Deny', 'Allow Once']);
  expect(screen.getByTestId('tool-call').dataset.kind).toBe('save_skill');
  fireEvent.click(screen.getByTestId('permission-allow-once'));
  fireEvent.click(screen.getByTestId('permission-deny'));
  await settle();
  expect(app.sent('answerPermission')).toMatchObject([
    { id: waiting.id, decision: 'allowOnce' },
    { id: waiting.id, decision: 'deny' },
  ]);
});

test('a server call names its server, shows its arguments, and takes its button labels from the app', async () => {
  const waiting = call('create_issue', '{"title":"x"}', 'Needs permission', {
    server: 'github',
    permission: permission('serverCall', {
      title: 'Call this tool?',
      server: 'github',
      subject: 'create_issue',
      summary: 'Stops after 2 minutes',
      detail: '{\n  "title": "x"\n}',
      caution: 'Up to the server.',
      alwaysLabel: 'Always Allow This Tool',
      explanation: 'No longer asked about.',
      denyLabel: 'Refuse',
      allowOnceLabel: 'Just This Once',
    }),
  });
  await renderChat(transcript, agent({ messages: [assistant('', { calls: [waiting] })] }));
  expect(screen.getByTestId('permission-prompt').dataset.kind).toBe('serverCall');
  expect(screen.getByTestId('permission-server').textContent).toBe('github');
  expect(screen.getByTestId('permission-subject').textContent).toBe('create_issue');
  expect(screen.getByTestId('permission-detail').textContent).toBe('{\n  "title": "x"\n}');
  expect(screen.getByTestId('permission-deny').textContent).toBe('Refuse');
  expect(screen.getByTestId('permission-allow-once').textContent).toBe('Just This Once');
  expect(screen.getByTestId('permission-always-allow').textContent).toBe('Always Allow This Tool');
});

test('Escape denies a skill prompt and Command-Return allows it once, from anywhere in the window', async () => {
  const waiting = call('remove_skill', 'old-notes', 'Needs permission', {
    permission: permission('diff', { title: 'Remove this skill?', subject: 'old-notes' }),
  });
  const { app } = await open(agent({ busy: true, messages: [user('Remove it'), assistant('', { calls: [waiting] })] }));
  fireEvent.keyDown(screen.getByTestId('composer-draft'), { key: 'Enter', metaKey: true });
  fireEvent.keyDown(document, { key: 'Escape' });
  await settle();
  expect(app.sent('answerPermission')).toMatchObject([
    { id: waiting.id, decision: 'allowOnce' },
    { id: waiting.id, decision: 'deny' },
  ]);
  // Command-Return answered the prompt; it did not also send the draft.
  expect(app.sent('send')).toEqual([]);
});

// Tool rows

test('a tool row takes its icon from the kind and its mark from the state, never from the wording', async () => {
  const kinds: ToolKind[] = ['list_files', 'read_file', 'search', 'write_file', 'edit_file', 'run_command', 'use_skill', 'save_skill', 'remove_skill', 'generate_image', 'generate_video', 'server', 'unknown'];
  const states: ToolState[] = ['waiting', 'running', 'awaitingPermission', 'failed', 'denied', 'stopped', 'unanswered', 'succeeded'];
  const calls = [
    ...kinds.map((kind) => call('tool', 'target', 'Whatever the app says', { kind, state: 'succeeded' })),
    ...states.map((state) => call('tool', 'target', 'Whatever the app says', { kind: 'unknown', state })),
  ];
  await renderChat(transcript, agent({ messages: [assistant('', { calls })] }));
  const rows = screen.getAllByTestId('tool-call');
  expect(rows.slice(0, kinds.length).map((row) => row.dataset.kind)).toEqual(kinds);
  const icons = rows.slice(0, kinds.length).map((row) => row.querySelector('svg')?.getAttribute('class'));
  expect(new Set(icons).size).toBe(kinds.length);
  const marks = screen.getAllByTestId('tool-call-status').slice(kinds.length);
  expect(marks.map((mark) => mark.dataset.state)).toEqual(states);
  // Each state has a mark of its own, but for a call that went as it should: it has none.
  const drawn = marks.map((mark) => mark.querySelector('svg')?.getAttribute('class'));
  expect(new Set(drawn).size).toBe(states.length);
  expect(drawn.at(-1)).toBeUndefined();
  for (const mark of marks) expect(mark.textContent).toBe('Whatever the app says');
});

test('a tool row the user opened is still open when its row is drawn afresh', async () => {
  const done = call('read_file', 'Reader.swift', 'Done', { output: 'the file' });
  const { app } = await renderChat(transcript, agent({ messages: [assistant('First', { calls: [done] })] }));
  expect(screen.queryByTestId('tool-call-details')).toBeNull();
  fireEvent.click(screen.getByTestId('tool-call-toggle'));
  expect(screen.getByTestId('tool-call-details').textContent).toContain('the file');
  // Another message object carries the same call: its row is mounted again.
  app.set(agent({ messages: [assistant('Second', { calls: [done] })] }));
  await settle();
  expect(screen.getByTestId('message-markdown').textContent).toBe('Second');
  expect(screen.getByTestId('tool-call-toggle').getAttribute('aria-expanded')).toBe('true');
  expect(screen.getByTestId('tool-call-details').textContent).toContain('the file');
  fireEvent.click(screen.getByTestId('tool-call-toggle'));
  expect(screen.queryByTestId('tool-call-details')).toBeNull();
});

// Generated images

test('a generated image shows its stand-in at once, asks for the picture once, and opens larger', async () => {
  const app = fakeApp(agent({ messages: [assistant('', { calls: [imageCall()] })] }));
  const big = png.replace('data:image/png', 'data:image/png') + 'AAAA';
  let answer: (value: FullToolImage) => void = () => {};
  app.on('toolImage', () => new Promise<FullToolImage>((resolve) => (answer = resolve)));
  const store = createChatStore(app.api, (callback) => {
    queueMicrotask(callback);
    return 1;
  });
  render(<App store={store} api={app.api} />, { container: root() });
  await settle();
  const row = screen.getByTestId('tool-image');
  // Under the header whether or not the row is open, at half its pixel size.
  expect(screen.queryByTestId('tool-call-details')).toBeNull();
  expect(row.style.width).toBe('min(100%, 672px)');
  expect(row.getAttribute('aria-label')).toBe('Generated image');
  expect(row.querySelector('img')?.getAttribute('src')).toBe(png);
  expect(row.dataset.full).toBe('false');
  expect(app.sent('toolImage')).toEqual([{ id: 'picture-1', expectedChatID: 'c-2' }]);
  await act(async () => answer(full(big)));
  expect(row.querySelector('img')?.getAttribute('src')).toBe(big);
  expect(row.dataset.full).toBe('true');
  // Drawn again by later snapshots, it is the same picture and is not asked for again.
  app.change({ busy: true });
  await settle();
  expect(screen.getByTestId('tool-image')).toBe(row);
  app.change({ busy: false });
  await settle();
  fireEvent.click(row);
  await settle();
  const viewer = screen.getByTestId('image-viewer');
  expect(viewer.textContent).toContain('1344 × 768');
  expect(screen.getByTestId('image-viewer-image').getAttribute('src')).toBe(big);
  expect(app.sent('toolImage')).toHaveLength(1);
  fireEvent.click(screen.getByTestId('image-viewer-copy'));
  fireEvent.click(screen.getByTestId('image-viewer-save'));
  await settle();
  expect(app.calls.slice(-2)).toMatchObject([
    { command: 'copyImage', args: { id: 'picture-1', expectedChatID: 'c-2' } },
    { command: 'saveImage', args: { id: 'picture-1', expectedChatID: 'c-2' } },
  ]);
});

test('the menu on a generated image copies it, saves it or hides it, each by asking the app', async () => {
  const { app } = await renderChat(transcript, agent({ messages: [assistant('', { calls: [imageCall()] })] }));
  app.on('toolImage', () => full(png));
  fireEvent.contextMenu(screen.getByTestId('tool-image'));
  await settle();
  expect(screen.getAllByRole('menuitem').map((item) => item.textContent)).toEqual([
    'Copy Image',
    'Save Image…',
    'Hide Image',
  ]);
  fireEvent.click(screen.getByTestId('tool-image-copy'));
  await settle();
  fireEvent.contextMenu(screen.getByTestId('tool-image'));
  await settle();
  fireEvent.click(screen.getByTestId('tool-image-save'));
  await settle();
  fireEvent.contextMenu(screen.getByTestId('tool-image'));
  await settle();
  fireEvent.click(screen.getByTestId('tool-image-visibility'));
  await settle();
  expect(app.sent('copyImage')).toMatchObject([{ id: 'picture-1' }]);
  expect(app.sent('saveImage')).toMatchObject([{ id: 'picture-1' }]);
  expect(app.sent('setImageHidden')).toMatchObject([{ id: 'picture-1', hidden: true }]);
});

test('the eye on the header hides a generated image, which leaves a gray box of its size', async () => {
  const { app } = await renderChat(transcript, agent({ messages: [assistant('', { calls: [imageCall()] })] }));
  app.on('toolImage', () => full(png));
  await settle();
  const eye = () => screen.getByTestId('tool-call-visibility');
  expect(eye().dataset.hidden).toBe('false');
  expect(eye().getAttribute('aria-label')).toBe('Hide Image');
  expect(screen.getByTestId('tool-image').querySelector('img')).toBeTruthy();
  // Beside the header's button, never inside it.
  expect(screen.getByTestId('tool-call-toggle').contains(eye())).toBe(false);
  fireEvent.click(eye());
  await settle();
  expect(app.sent('setImageHidden')).toMatchObject([{ id: 'picture-1', hidden: true }]);

  // The app says it is hidden, and sends no small picture of it.
  app.set(agent({ messages: [assistant('', { calls: [imageCall([picture({ hidden: true, thumbnail: undefined })])] })] }));
  await settle();
  expect(screen.queryByTestId('tool-image')).toBeNull();
  const box = screen.getByTestId('tool-image-hidden');
  expect(box.dataset.id).toBe('picture-1');
  expect(box.textContent).toBe('Image hidden');
  expect(box.getAttribute('aria-label')).toBe('Image hidden');
  // The same size as the picture, so nothing in the transcript moves.
  expect(box.style.width).toBe('min(100%, 672px)');
  expect(box.style.aspectRatio).toBe('1344 / 768');
  expect(screen.getByTestId('tool-call').querySelector('img')).toBeNull();
  // Clicking the box opens nothing.
  fireEvent.click(box);
  await settle();
  expect(screen.queryByTestId('image-viewer')).toBeNull();
  expect(eye().dataset.hidden).toBe('true');
  expect(eye().getAttribute('aria-label')).toBe('Show Image');
  fireEvent.click(eye());
  await settle();
  expect(app.sent('setImageHidden')).toMatchObject([
    { id: 'picture-1', hidden: true },
    { id: 'picture-1', hidden: false },
  ]);
});

test('a hidden picture is never asked for, its menu shows it again, and a row without one has no eye', async () => {
  const hidden = imageCall([picture({ hidden: true, thumbnail: undefined })]);
  const other = call('read_file', 'notes.txt', 'Done', { duration: '0.1 s' });
  const app = fakeApp(agent({ messages: [assistant('', { calls: [hidden, other] })] }));
  app.on('toolImage', () => full(png));
  const store = createChatStore(app.api, (callback) => {
    queueMicrotask(callback);
    return 1;
  });
  render(<App store={store} api={app.api} />, { container: root() });
  await settle();
  await settle();
  expect(app.sent('toolImage')).toEqual([]);
  expect(screen.getAllByTestId('tool-call-visibility')).toHaveLength(1);
  fireEvent.contextMenu(screen.getByTestId('tool-image-hidden'));
  await settle();
  expect(screen.getAllByRole('menuitem').map((item) => item.textContent)).toEqual([
    'Copy Image',
    'Save Image…',
    'Show Image',
  ]);
  fireEvent.click(screen.getByTestId('tool-image-visibility'));
  await settle();
  expect(app.sent('setImageHidden')).toMatchObject([{ id: 'picture-1', hidden: false }]);

  // Shown again: the small picture at once, and the picture itself asked for then.
  app.set(agent({ messages: [assistant('', { calls: [imageCall(), other] })] }));
  await settle();
  await settle();
  expect(screen.queryByTestId('tool-image-hidden')).toBeNull();
  expect(screen.getByTestId('tool-image').querySelector('img')).toBeTruthy();
  expect(app.sent('toolImage')).toMatchObject([{ id: 'picture-1' }]);
});

test('a picture hidden while it is open larger closes, and stays closed when it is shown again', async () => {
  // The same message and call each time, so the row stays mounted as the app changes it.
  const turn = (image: ToolImage) =>
    agent({
      messages: [
        assistant('', {
          id: 'a-kite',
          calls: [call('generate_image', 'A red kite', 'Done', { id: 'call-kite', duration: '24 s', images: [image] })],
        }),
      ],
    });
  const { app } = await renderChat(transcript, turn(picture()));
  app.on('toolImage', () => full(png));
  fireEvent.click(screen.getByTestId('tool-image'));
  await settle();
  expect(screen.getByTestId('image-viewer')).toBeTruthy();
  app.set(turn(picture({ hidden: true, thumbnail: undefined })));
  await settle();
  expect(screen.queryByTestId('image-viewer')).toBeNull();
  expect(screen.getByTestId('tool-image-hidden')).toBeTruthy();
  app.set(turn(picture()));
  await settle();
  expect(screen.getByTestId('tool-image')).toBeTruthy();
  expect(screen.queryByTestId('image-viewer')).toBeNull();
});

test('a hidden picture whose size the app could not read is said to be missing', async () => {
  await renderChat(
    transcript,
    agent({ messages: [assistant('', { calls: [imageCall([{ id: 'picture-1', label: 'Generated image', hidden: true }])] })] })
  );
  expect(screen.getByTestId('tool-image-missing').textContent).toBe('The image could not be shown.');
  expect(screen.queryByTestId('tool-image-hidden')).toBeNull();
});

test.each([
  ['a remote address', 'https://example.invalid/kite.png'],
  ['an SVG', 'data:image/svg+xml;base64,PHN2Zy8+'],
  ['a script address', 'javascript:alert(1)'],
  ['a PNG that is not base64', 'data:image/png;base64,<img src=x>'],
])('%s is never drawn as a generated image, as a stand-in or as the picture', async (_name, source) => {
  // As a stand-in: nothing is drawn until the picture itself arrives.
  const first = await renderChat(transcript, agent({ messages: [assistant('', { calls: [imageCall([picture({ thumbnail: source })])] })] }));
  expect(first.container.querySelector('img')).toBeNull();
  expect(first.container.innerHTML).not.toContain('example.invalid');
  first.unmount();
  // As the picture: the row says it could not be shown, and still draws nothing of it.
  const app = fakeApp(agent({ messages: [assistant('', { calls: [imageCall()] })] }));
  app.on('toolImage', () => full(source));
  const store = createChatStore(app.api, (callback) => {
    queueMicrotask(callback);
    return 1;
  });
  const view = render(<App store={store} api={app.api} />, { container: root() });
  await settle();
  await settle();
  expect(screen.getByTestId('tool-image-missing').textContent).toBe('The image could not be shown.');
  expect(view.container.querySelector('[data-testid="tool-call"] img')).toBeNull();
});

test('a picture that cannot be read, or that the app refuses, is said to be missing', async () => {
  const unreadable = await renderChat(
    transcript,
    agent({ messages: [assistant('', { calls: [imageCall([{ id: 'picture-1', label: 'Generated image' }])] })] })
  );
  expect(screen.getByTestId('tool-image-missing').textContent).toBe('The image could not be shown.');
  expect(unreadable.app.sent('toolImage')).toEqual([]);
  unreadable.unmount();
  const app = fakeApp(agent({ messages: [assistant('', { calls: [imageCall()] })] }));
  app.on('toolImage', () => {
    throw new Error('not an image of this chat');
  });
  const store = createChatStore(app.api, (callback) => {
    queueMicrotask(callback);
    return 1;
  });
  render(<App store={store} api={app.api} />, { container: root() });
  await settle();
  await settle();
  expect(screen.getByTestId('tool-image-missing')).toBeTruthy();
  // Not the window's own failure: nothing asks the user to retry loading the chat.
  expect(screen.queryByTestId('banner-failure')).toBeNull();
});

test('while an image is made its row shows how far it is', async () => {
  const making = (status: string, imageProgress?: Parameters<typeof progressFraction>[0]) =>
    call('generate_image', 'A kite', status, { imageProgress });
  const { app } = await renderChat(
    transcript,
    agent({ messages: [assistant('', { calls: [making('Making the image, step 2 of 4', { stage: 'denoising', step: 2, total: 4 })] })] })
  );
  const bar = () => within(screen.getByTestId('tool-image-progress')).getByRole('progressbar');
  expect(screen.getByTestId('tool-image-progress').dataset.stage).toBe('denoising');
  expect(bar().getAttribute('aria-valuenow')).toBe('50');
  expect(bar().getAttribute('aria-label')).toBe('Making the image, step 2 of 4');
  expect(screen.getByTestId('tool-call-status').textContent).toBe('Making the image, step 2 of 4');
  app.set(agent({ messages: [assistant('', { calls: [making('Finishing the image', { stage: 'decoding' })] })] }));
  await settle();
  expect(bar().getAttribute('aria-valuenow')).toBeNull(); // no measure for this stage
  app.set(agent({ messages: [assistant('', { calls: [call('generate_image', 'A kite', 'Stopped')] })] }));
  await settle();
  expect(screen.queryByTestId('tool-image-progress')).toBeNull();
  expect(progressFraction({ stage: 'loading', fraction: 0.4 })).toBe(0.4);
  expect(progressFraction({ stage: 'denoising', step: 9, total: 4 })).toBe(1);
  expect(progressFraction({ stage: 'encodingPrompt' })).toBeNull();
  expect(progressFraction({ stage: 'writing' })).toBeNull();
  expect(progressFraction({ stage: 'encodingImages' })).toBeNull();
  expect(progressFraction(undefined)).toBeNull();
});

test('a call the model is still writing has its row at once, filling in, with its own mark', async () => {
  const writing = (target: string) =>
    call('generate_image', target, 'Writing the prompt', { state: 'writing', imageProgress: { stage: 'writing' } });
  const { app } = await renderChat(transcript, agent({ messages: [assistant('Here it is.', { streaming: true, calls: [writing('')] })] }));
  const row = screen.getByTestId('tool-call');
  expect(row.dataset.state).toBe('writing');
  expect(screen.getByTestId('tool-call-status').dataset.state).toBe('writing');
  expect(screen.getByTestId('tool-call-status').textContent).toBe('Writing the prompt');
  // The image is on its way from the start: the bar pulses until there is something to measure.
  expect(screen.getByTestId('tool-image-progress').dataset.stage).toBe('writing');
  const bar = within(screen.getByTestId('tool-image-progress')).getByRole('progressbar');
  expect(bar.getAttribute('aria-valuenow')).toBeNull();
  expect(bar.getAttribute('aria-label')).toBe('Writing the prompt');
  app.set(agent({ messages: [assistant('Here it is.', { streaming: true, calls: [writing('A red kite over')] })] }));
  await settle();
  expect(screen.getByTestId('tool-call-target').textContent).toContain('A red kite over');
  // Another tool being written has the same mark and no bar.
  app.set(
    agent({ messages: [assistant('', { streaming: true, calls: [call('write_file', 'notes/ki', 'Writing', { state: 'writing' })] })] })
  );
  await settle();
  expect(screen.getByTestId('tool-call-status').dataset.state).toBe('writing');
  expect(screen.getByTestId('tool-call-status').textContent).toBe('Writing');
  expect(screen.queryByTestId('tool-image-progress')).toBeNull();
});

test('pictures are kept for the chat on screen only, and a late answer for another chat is dropped', async () => {
  const answers: ((value: FullToolImage | null) => void)[] = [];
  const pictures = createPictures(() => new Promise((resolve) => answers.push(resolve)));
  let changes = 0;
  pictures.subscribe(() => changes++);
  pictures.load('a');
  pictures.load('a');
  expect(answers).toHaveLength(1);
  expect(pictures.get('a')).toEqual({ state: 'loading' });
  answers[0](full(png));
  await settle();
  expect(pictures.get('a')).toEqual({ state: 'ready', source: png });
  expect(changes).toBe(1);
  pictures.load('b');
  pictures.clear();
  expect(pictures.get('a')).toBeUndefined();
  answers[1](full(png));
  await settle();
  expect(pictures.get('b')).toBeUndefined();
  // The app answers nothing when the window has moved on: it can be asked again.
  pictures.load('c');
  answers[2](null);
  await settle();
  expect(pictures.get('c')).toBeUndefined();
});

// Inspector

test('the inspector is the window’s own pane: the files the chat changed, from the snapshot', async () => {
  const state = agent({
    inspectorOpen: true,
    inspector: inspector([
      ['src/index.html', 'modified'],
      ['src/new.css', 'created'],
    ]),
  });
  const { app } = await open(state);
  const pane = screen.getByTestId('inspector');
  expect(pane.hidden).toBe(false);
  // Nothing is reserved for a native view: the pane has its own contents.
  expect(app.calls.filter((item) => item.command.startsWith('aux.'))).toEqual([]);
  const files = screen.getAllByTestId('inspector-file');
  expect(files.map((row) => [row.dataset.id, row.dataset.change])).toEqual([
    ['src/index.html', 'modified'],
    ['src/new.css', 'created'],
  ]);
  // The file's name first, then where it is.
  expect(files[1].textContent).toBe('new.cssCreatedsrc');
  expect(screen.getByTestId('inspector-files').textContent).toContain('What a command changed is not known.');
  fireEvent.click(files[0]);
  await settle();
  expect(app.sent('revealChangedFile')).toEqual([{ path: 'src/index.html', expectedChatID: 'c-2' }]);
});

test('an inspector with nothing to list says so in the app’s words', async () => {
  await open(agent({ inspectorOpen: true }));
  expect(screen.getByTestId('inspector-files-empty').textContent).toBe('No files changed since this chat was opened.');
});

test('the toolbar button and the View menu’s command both show and hide the inspector', async () => {
  const changed = inspector([['src/index.html', 'modified']]);
  const { app } = await open(agent({ messages: [user('Go'), assistant('Done')], inspector: changed }));
  app.on('setInspector', (args) => app.change({ inspectorOpen: Boolean(args.open) }));
  const pane = screen.getByTestId('inspector');
  const button = screen.getByTestId('inspector-button');
  expect(pane.hidden).toBe(true);
  expect(button.getAttribute('aria-pressed')).toBe('false');
  fireEvent.click(button);
  await settle();
  await settle();
  expect(pane.hidden).toBe(false);
  expect(button.getAttribute('aria-pressed')).toBe('true');
  expect(screen.getByTestId('inspector-files')).toBeTruthy();
  act(() => app.command('toggleInspector'));
  await settle();
  await settle();
  expect(pane.hidden).toBe(true);
  expect(app.sent('setInspector')).toMatchObject([{ open: true }, { open: false }]);
  // Dragging its edge, or the arrow keys on it, changes its width within the pane's limits.
  act(() => app.command('toggleInspector'));
  await settle();
  await settle();
  const resizer = screen.getByTestId('inspector-resizer');
  expect(pane.style.width).toBe('260px');
  fireEvent.keyDown(resizer, { key: 'ArrowLeft' });
  expect(pane.style.width).toBe('276px');
  for (let step = 0; step < 20; step++) fireEvent.keyDown(resizer, { key: 'ArrowRight' });
  expect(pane.style.width).toBe('200px');
  expect(resizer.getAttribute('aria-valuenow')).toBe('200');
  // With no file changed the menu still opens the pane, and the button is there to close it.
  app.change({ inspectorOpen: false, inspector: inspector() });
  await settle();
  expect(screen.queryByTestId('inspector-button')).toBeNull();
  act(() => app.command('toggleInspector'));
  await settle();
  await settle();
  expect(pane.hidden).toBe(false);
  fireEvent.click(screen.getByTestId('inspector-button'));
  await settle();
  await settle();
  expect(pane.hidden).toBe(true);
});

test('a plain chat has no inspector, whatever the menu sends', async () => {
  const { app } = await open(chat({ inspectorOpen: true, messages: [user('Hi'), assistant('Hello')] }));
  expect(screen.getByTestId('inspector').hidden).toBe(true);
  expect(screen.queryByTestId('inspector-button')).toBeNull();
  act(() => app.command('toggleInspector'));
  await settle();
  expect(app.sent('setInspector')).toEqual([]);
});

// The chat's generation settings

async function openSettings(panel = chatSettings()) {
  const window = await open(chat({ messages: [user('Hi'), assistant('Hello')] }));
  let held = panel;
  const { app } = window;
  // The app holds whether the panel is open, and sends its contents only while it is.
  app.on('chatSettings', (args) => {
    if (typeof args.open === 'boolean') app.change({ chatSettingsOpen: args.open, chatSettings: args.open ? held : undefined });
    return held;
  });
  const show = (next: typeof panel) => {
    held = next;
    app.change({ chatSettingsOpen: true, chatSettings: next, hasChatSettings: next.canResetAll });
  };
  fireEvent.click(screen.getByTestId('generation-button'));
  await settle();
  await settle();
  const row = (id: string) => screen.getAllByTestId('chat-setting').find((node) => node.dataset.id === id) as HTMLElement;
  return { ...window, show, row };
}

test('the generation button opens this chat’s settings, drawn from what the app sends', async () => {
  const { app, row } = await openSettings();
  expect(app.sent('chatSettings')).toMatchObject([{ open: true, expectedChatID: 'c-1' }]);
  const panel = screen.getByTestId('chat-settings');
  expect(screen.getAllByTestId('chat-setting').map((node) => node.dataset.id)).toEqual([
    'maxTokens',
    'temperature',
    'topP',
    'repetitionPenalty',
    'contextWindow',
    'seed',
  ]);
  const part = (id: string, testid: string) => within(row(id)).getByTestId(testid);
  expect(part('temperature', 'setting-value').textContent).toBe('0.70');
  expect(part('temperature', 'setting-source').textContent).toBe('App default');
  // One that is off is an empty field that says what applies, or a slider at its lowest value.
  const seed = part('seed', 'setting-field') as HTMLInputElement;
  expect([seed.value, seed.placeholder]).toEqual(['', 'Random']);
  expect(within(row('repetitionPenalty')).getByRole('slider').getAttribute('aria-valuenow')).toBe('1');
  expect(part('repetitionPenalty', 'setting-value').textContent).toBe('Off');
  expect(screen.getByTestId<HTMLTextAreaElement>('system-prompt-text').placeholder).toBe('No system prompt');
  // With nothing set in this chat there is nothing to go back from.
  expect(screen.queryByTestId('chat-settings-reset-all')).toBeNull();
  expect(within(panel).queryByTestId('setting-reset')).toBeNull();
  expect(screen.queryByTestId('system-prompt-reset')).toBeNull();
  // Escape closes the panel, by telling the app.
  fireEvent.keyDown(panel, { key: 'Escape' });
  await settle();
  await settle();
  expect(app.sent('chatSettings').at(-1)).toMatchObject({ open: false });
  expect(screen.queryByTestId('chat-settings')?.getAttribute('data-state') ?? 'closed').toBe('closed');
});

test('each control of the settings panel sends its own change', async () => {
  const { app, row, show } = await openSettings();
  const sent = () => app.sent('setChatSetting').map(({ expectedChatID: _chat, ...change }) => change);
  // A slider, as it moves.
  const thumb = within(row('temperature')).getByRole('slider');
  expect(thumb.getAttribute('aria-label')).toBe('Temperature');
  expect(thumb.getAttribute('aria-valuenow')).toBe('0.7');
  fireEvent.keyDown(thumb, { key: 'ArrowRight' });
  // The thumb is where it was put at once, before the app has answered.
  expect(within(row('temperature')).getByRole('slider').getAttribute('aria-valuenow')).toBe('0.71');
  await settle();
  expect(sent()).toEqual([{ setting: 'temperature', value: 0.71 }]);
  // One that is off is set by giving it a value: typing a number, or moving the slider.
  const off = within(row('maxTokens')).getByTestId<HTMLInputElement>('setting-field');
  off.focus();
  off.value = '900';
  fireEvent.input(off);
  fireEvent.keyDown(within(row('repetitionPenalty')).getByRole('slider'), { key: 'ArrowRight' });
  await settle();
  expect(sent().slice(1)).toEqual([
    { setting: 'maxTokens', value: 900 },
    { setting: 'repetitionPenalty', value: 1.01 },
  ]);
  act(() => off.blur());
  show(
    chatSettings({
      maxTokens: { ...own, on: true, valueLabel: '2,048' },
      temperature: { ...own, value: 0.71, valueLabel: '0.71' },
      repetitionPenalty: { ...own, on: true, valueLabel: '1.10' },
      seed: { ...own, on: true, valueLabel: '42' },
    })
  );
  await settle();
  app.calls.length = 0;
  expect(within(row('temperature')).getByTestId('setting-source').textContent).toBe('This chat');
  expect(within(row('repetitionPenalty')).getByRole('slider').getAttribute('aria-valuenow')).toBe('1.1');
  const tokens = within(row('maxTokens')).getByTestId<HTMLInputElement>('setting-field');
  expect(tokens.value).toBe('2048'); // no thousands separator
  expect(row('maxTokens').textContent).toContain('tokens');
  tokens.focus();
  tokens.value = '512';
  fireEvent.input(tokens);
  tokens.value = '5 12';
  fireEvent.input(tokens); // not a number: not sent
  tokens.value = '';
  fireEvent.input(tokens); // empty: off
  fireEvent.keyDown(within(row('repetitionPenalty')).getByRole('slider'), { key: 'Home' }); // at its lowest: off
  const seed = within(row('seed')).getByTestId<HTMLInputElement>('setting-field');
  expect(seed.value).toBe('42');
  seed.focus();
  seed.value = '18446744073709551615';
  fireEvent.input(seed);
  seed.value = '18446744073709551616';
  fireEvent.input(seed); // one more than 64 bits hold: not sent
  fireEvent.click(within(row('temperature')).getByTestId('setting-reset'));
  fireEvent.click(screen.getByTestId('chat-settings-reset-all'));
  await settle();
  expect(sent()).toEqual([
    { setting: 'maxTokens', value: 512 },
    { setting: 'maxTokens', on: false },
    { setting: 'repetitionPenalty', on: false },
    // A seed is too wide for a number, so it travels as its digits.
    { setting: 'seed', value: '18446744073709551615' },
    { setting: 'temperature', reset: true },
  ]);
  expect(app.sent('resetChatSettings')).toHaveLength(1);
});

test('a number the app kept in range is what the field shows once it is left', async () => {
  const { app, row, show } = await openSettings(chatSettings({ contextWindow: { ...own, on: true, value: 4096, min: 512 } }));
  const field = within(row('contextWindow')).getByTestId<HTMLInputElement>('setting-field');
  expect(field.value).toBe('4096');
  app.on('setChatSetting', (args) => show(chatSettings({ contextWindow: { ...own, on: true, value: Math.max(512, Number(args.value)), min: 512 } })));
  field.focus();
  field.value = '5';
  fireEvent.input(field);
  await settle();
  await settle();
  // Still typing: the app's 512 must not replace the 5 under the cursor.
  expect(field.value).toBe('5');
  fireEvent.blur(field);
  act(() => (document.activeElement as HTMLElement | null)?.blur());
  await settle();
  await settle();
  expect(field.value).toBe('512');
});

test('the system prompt is sent as it is typed and is the user’s while they type', async () => {
  const { app, show } = await openSettings(chatSettings({}, { placeholder: 'You are careful.', status: 'Using your default prompt.' }));
  app.on('setSystemPrompt', (args) => {
    if (typeof args.text === 'string')
      show(chatSettings({}, { text: args.text.toUpperCase(), overridden: true, status: 'Used in this chat only.' }));
    if (args.reset) show(chatSettings({}, { placeholder: 'You are careful.', status: 'Using your default prompt.' }));
  });
  const field = screen.getByTestId<HTMLTextAreaElement>('system-prompt-text');
  expect(field.placeholder).toBe('You are careful.');
  // The inherited prompt applies: where it comes from is said, and there is nothing to go back from.
  expect(screen.getByTestId('system-prompt-status').textContent).toBe('Using your default prompt.');
  expect(screen.queryByTestId('system-prompt-reset')).toBeNull();
  field.focus();
  field.value = 'Be brief';
  fireEvent.input(field);
  await settle();
  await settle();
  expect(app.sent('setSystemPrompt')).toMatchObject([{ text: 'Be brief', expectedChatID: 'c-1' }]);
  // What the app made of it does not overwrite the field while it has the keyboard.
  expect(field.value).toBe('Be brief');
  expect(screen.getByTestId('system-prompt-status').textContent).toBe('Used in this chat only.');
  fireEvent.click(screen.getByTestId('system-prompt-off'));
  await settle();
  expect(app.sent('setSystemPrompt').at(-1)).toMatchObject({ off: true });
  const reset = screen.getByTestId<HTMLButtonElement>('system-prompt-reset');
  act(() => reset.focus());
  fireEvent.click(reset);
  await settle();
  await settle();
  expect(app.sent('setSystemPrompt').at(-1)).toMatchObject({ reset: true });
  expect(field.value).toBe(''); // no longer the user's: it shows what the app holds
});

test('"No system prompt" disables the field and keeps its text; a model that cannot lower its context cannot be asked to', async () => {
  const { row } = await openSettings(
    chatSettings({ contextWindow: { canTurnOn: false } }, { text: 'Kept for later', off: true, overridden: true, status: 'No system prompt in this chat, whatever the defaults are.' })
  );
  const field = screen.getByTestId<HTMLTextAreaElement>('system-prompt-text');
  expect(field.disabled).toBe(true);
  expect(field.value).toBe('Kept for later');
  expect(screen.getByTestId('system-prompt-off').getAttribute('aria-checked')).toBe('true');
  expect(within(row('contextWindow')).getByTestId<HTMLInputElement>('setting-field').disabled).toBe(true);
});

test('Defaults… closes the panel and opens Settings where the models’ settings are', async () => {
  const { app } = await openSettings();
  app.calls.length = 0;
  fireEvent.click(screen.getByTestId('chat-settings-defaults'));
  await settle();
  await settle();
  expect(app.calls).toMatchObject([
    { command: 'chatSettings', args: { open: false } },
    { command: 'aux.settings', args: { tab: 'models' } },
  ]);
  expect(screen.queryByTestId('chat-settings')?.getAttribute('data-state') ?? 'closed').toBe('closed');
});

test('with the settings panel open, Escape closes it and leaves a pending prompt unanswered', async () => {
  const waiting = call('edit_file', 'a.swift', 'Needs permission', {
    permission: permission('diff', { title: 'Change this file?', subject: 'a.swift' }),
  });
  const { app } = await open(
    agent({ busy: true, chatSettingsOpen: true, chatSettings: chatSettings(), messages: [assistant('', { calls: [waiting] })] })
  );
  expect(screen.getByTestId('chat-settings')).toBeTruthy();
  fireEvent.keyDown(document, { key: 'Escape' });
  await settle();
  expect(app.sent('answerPermission')).toEqual([]);
});

// The fields the window now reads one by one

test('the picker draws capsules, the session notice and the memory warning as separate things', async () => {
  const models = [
    model({ id: 'plain', repoID: 'org/plain', name: 'Plain', detail: '4-bit · 4 GB' }),
    model({ id: 'vision', repoID: 'org/vision', name: 'Vision', detail: '8-bit · 4 GB', badges: ['Completion only', 'No tools', 'Images'], note: 'ignored' }),
    model({ id: 'base', repoID: 'org/base', name: 'Base', detail: '4 GB', sessionNotice: 'Cannot be used in this chat: its chat template has no tool support.' }),
    model({ id: 'tight', repoID: 'org/tight', name: 'Tight', detail: '40 GB', memoryWarning: { fit: 'tight', summary: 'A tight fit.' } }),
    model({ id: 'large', repoID: 'org/large', name: 'Large', detail: '96 GB', memoryWarning: { fit: 'tooLarge', summary: 'Too large.' } }),
    model({ id: 'flux', repoID: 'black-forest-labs/FLUX.2-klein-4B', name: 'FLUX.2-klein-4B', detail: '16 GB', imageModel: true, unavailableReason: 'An image model. The agent’s generate_image tool uses it.' }),
    model({ id: 'ltx', repoID: 'Example/LTX-2.3-FP8', name: 'LTX-2.3-FP8', detail: '30.2 GB', videoModel: true, unavailableReason: "A video model. The agent's generate_video tool uses it." }),
  ];
  const { app } = await renderChat(<ModelPicker open onOpenChange={() => {}} />, agent({ models, selectedModel: 'plain' }));
  const item = (id: string) => screen.getAllByTestId('model-item').find((node) => node.dataset.id === id) as HTMLButtonElement;
  expect(within(item('plain')).queryAllByTestId('model-badge')).toEqual([]);
  const badges = within(item('vision')).getAllByTestId('model-badge');
  expect(badges.map((badge) => badge.textContent)).toEqual(['Completion only', 'No tools', 'Images']);
  expect(badges.map((badge) => Boolean(badge.querySelector('svg')))).toEqual([false, false, true]);
  expect(item('vision').textContent).not.toContain('ignored'); // the joined line is not drawn as well
  expect(within(item('base')).getByTestId('model-session-notice').textContent).toBe('Cannot be used in this chat: its chat template has no tool support.');
  expect(within(item('tight')).getByTestId('model-memory-warning').dataset.fit).toBe('tight');
  expect(within(item('large')).getByTestId('model-memory-warning').dataset.fit).toBe('tooLarge');
  expect(within(item('large')).getByTestId('model-memory-warning').textContent).toBe('Too large.');
  // The image model is with the ones that cannot be chosen, with its reason.
  expect(item('flux')).toBeUndefined();
  fireEvent.click(screen.getByTestId('model-unavailable'));
  const flux = item('flux');
  expect(flux.disabled).toBe(true);
  expect(flux.dataset.imageModel).toBe('true');
  expect(within(flux).getByTestId('model-reason').textContent).toContain('generate_image tool uses it');
  // So is the video model.
  const ltx = item('ltx');
  expect(ltx.disabled).toBe(true);
  expect(ltx.dataset.videoModel).toBe('true');
  expect(ltx.dataset.imageModel).toBeUndefined();
  expect(flux.dataset.videoModel).toBeUndefined();
  expect(within(ltx).getByTestId('model-reason').textContent).toBe("A video model. The agent's generate_video tool uses it.");
  fireEvent.click(ltx);
  expect(screen.getByRole('listbox', { name: 'Unavailable models' }).contains(flux)).toBe(true);
  fireEvent.click(flux);
  const search = screen.getByTestId<HTMLInputElement>('model-search');
  search.value = 'flux';
  fireEvent.input(search);
  fireEvent.keyDown(search, { key: 'Enter' }); // Return picks the first match that can be chosen: none
  await settle();
  expect(app.sent('selectModel')).toEqual([]);
});

test('an agent chat that needs no folder can send, and still offers one', async () => {
  const { app } = await open(
    agent({
      folder: undefined,
      canSend: true,
      draft: 'Draw a kite',
      imageTool: { supported: true, enabled: true, installed: true, offered: true, model: 'FLUX.2-klein-4B' },
    })
  );
  // No "choose a folder first": the image tool is enough for this chat.
  expect(screen.queryByTestId('composer-notice')).toBeNull();
  expect(screen.getByTestId<HTMLButtonElement>('composer-send').disabled).toBe(false);
  expect(screen.getByTestId('session-folder-choose').textContent).toBe('Choose Folder…');
  // With no folder there are no folder permissions to set.
  expect(screen.queryByTestId('permission-trigger')).toBeNull();
  fireEvent.click(screen.getByTestId('composer-send'));
  await settle();
  expect(app.sent('send')).toMatchObject([{ text: 'Draw a kite' }]);
});

test('the start page follows the app: session types and what each does, over and under the composer', async () => {
  const types = [
    { type: 'agent' as const, label: 'Agent', explanation: '' },
    { type: 'chat' as const, label: 'Chat', explanation: '' },
  ];
  const { app } = await open(agent({ sessionTypes: types, explanation: 'What an agent does.' }));
  const page = screen.getByTestId('empty-state');
  expect(page.dataset.kind).toBe('freshChat');
  expect(within(page).getAllByRole('radio').map((node) => node.textContent)).toEqual(['Agent', 'Chat']);
  const note = screen.getByTestId('empty-explanation');
  expect(note.textContent).toBe('What an agent does.');
  const field = screen.getByTestId('composer-draft');
  expect(page.compareDocumentPosition(field) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  expect(field.compareDocumentPosition(note) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  // The first message is written in the field that is already there: it moves, and is not another.
  app.on('draft', (args) => app.change({ draft: String(args.text) }));
  (field as HTMLTextAreaElement).value = 'Half a thought';
  fireEvent.input(field);
  await settle();
  app.change({ emptyState: undefined, messages: [user('Go')] });
  await settle();
  expect(screen.queryByTestId('empty-state')).toBeNull();
  expect(screen.queryByTestId('empty-explanation')).toBeNull();
  expect(screen.getByTestId('composer-draft')).toBe(field);
  expect((field as HTMLTextAreaElement).value).toBe('Half a thought');
});

test('which start page is shown is the app’s to say', async () => {
  const none = { folders: ['~/Models'], exampleCommand: 'hf download org/model' };
  const { app } = await open(chat({ models: [], noModels: none, emptyState: 'noModels' }));
  expect(screen.getByTestId('empty-state').dataset.kind).toBe('noModels');
  fireEvent.click(screen.getByTestId('empty-check-again'));
  fireEvent.click(screen.getByTestId('empty-model-folders'));
  await settle();
  expect(app.calls).toMatchObject([{ command: 'refreshModels' }, { command: 'aux.settings', args: { tab: 'models' } }]);
  // A chat that is still loading, or that has messages, shows neither page.
  app.set(chat({ models: [], noModels: none, emptyState: undefined }));
  await settle();
  expect(screen.queryByTestId('empty-state')).toBeNull();
  app.set(agent({ servers: [] }));
  await settle();
  expect(screen.getByTestId('empty-state').dataset.kind).toBe('freshChat');
  // With no servers the Tools menu is where they are set up.
  pointerDown(screen.getByTestId('tools-trigger'));
  await settle();
  expect(screen.queryByTestId('server-option')).toBeNull();
  expect(screen.queryByTestId('servers-reset-grants')).toBeNull();
  app.calls.length = 0;
  fireEvent.click(screen.getByTestId('servers-settings'));
  await settle();
  expect(app.calls).toMatchObject([{ command: 'serverSettings' }, { command: 'aux.settings', args: { tab: 'servers' } }]);
  expect(app.sent('serverSettings').at(-1)).not.toHaveProperty('id');
});

test('a server that cannot be used has a line of its own, with the way to its settings', async () => {
  const { app } = await open(
    agent({
      messages: [user('Go'), assistant('Done')],
      serverProblems: [
        { id: 'server-1', text: 'github is not available. It exited.' },
        { id: 'server-2', text: 'notes is not available. It was removed.' },
      ],
    })
  );
  const lines = screen.getAllByTestId('banner-server-problem');
  expect(lines.map((line) => line.textContent)).toEqual([
    'github is not available. It exited.Open in Settings…',
    'notes is not available. It was removed.Open in Settings…',
  ]);
  fireEvent.click(within(lines[1]).getByRole('button', { name: 'Open in Settings…' }));
  await settle();
  expect(app.calls.slice(-2)).toMatchObject([
    { command: 'serverSettings', args: { id: 'server-2' } },
    { command: 'aux.settings', args: { tab: 'servers' } },
  ]);
});

test('the Tools menu marks each server’s state, and a folder that is gone cannot be shown or given permissions', async () => {
  await open(agent({ hasWorkingFolder: false, hasFailedServer: true, toolError: 'The setting could not be saved.' }));
  // The saved folder is named, though the tool session cannot use it.
  expect(screen.getByTestId('session-folder-name').textContent).toBe('importer');
  expect(screen.queryByTestId('permission-trigger')).toBeNull();
  // What the app could not save is said above the composer.
  expect(screen.getByTestId('composer-notice').textContent).toBe('The setting could not be saved.');
  pointerDown(screen.getByTestId('tools-trigger'));
  await settle();
  const states = screen.getAllByTestId('server-option').map((row) => row.querySelector('[data-testid="server-state"]')?.getAttribute('data-state'));
  expect(states).toEqual(['running', 'starting', undefined]);
  fireEvent.keyDown(screen.getByTestId('tools-menu'), { key: 'Escape' });
  await settle();
  pointerDown(screen.getByTestId('session-trigger'));
  await settle();
  expect(screen.getByTestId('session-folder').textContent).toBe('~/Developer/importer');
  expect(screen.getByTestId('session-reveal-folder').getAttribute('aria-disabled')).toBe('true');
});

test('the sidebar draws a chat’s mark from its kind and says it in the app’s words', async () => {
  const groups = [
    {
      title: 'Today',
      chats: [
        { id: 'a', title: 'Working', type: 'agent' as const, mark: 'In corso', markKind: 'running' as const },
        { id: 'b', title: 'Asking', type: 'agent' as const, mark: 'Richiede il permesso', markKind: 'needsPermission' as const },
        { id: 'c', title: 'Answered', type: 'chat' as const, mark: 'Nuova risposta', markKind: 'unread' as const },
        { id: 'd', title: 'Quiet', type: 'chat' as const },
      ],
    },
  ];
  await renderChat(<Sidebar hidden={false} search={{ current: null }} />, chat({ groups }));
  const marks = screen.getAllByTestId('chat-row-mark');
  expect(marks.map((mark) => [mark.dataset.kind, mark.getAttribute('aria-label'), mark.title])).toEqual([
    ['running', 'In corso', 'In corso'],
    ['needsPermission', 'Richiede il permesso', 'Richiede il permesso'],
    ['unread', 'Nuova risposta', 'Nuova risposta'],
  ]);
  const titles = screen.getAllByTestId('chat-row-title');
  expect(titles.map((title) => title.className.includes('font-semibold'))).toEqual([false, false, true, false]);
});

test('the footer is drawn by its kind: a spinner, a progress bar, an error, or a notice with its action', async () => {
  const loading = { kind: 'loadingModel', text: 'Loading model… 42%', progress: 0.42, progressLabel: 'Loading model' } as const;
  const { app } = await renderChat(transcript, chat({ messages: [user('Hi')], footer: loading }));
  const footer = () => screen.getByTestId('transcript-footer');
  expect(footer().dataset.kind).toBe('loadingModel');
  expect(within(footer()).getByRole('progressbar').getAttribute('aria-valuenow')).toBe('42');
  expect(within(footer()).getByRole('progressbar').getAttribute('aria-label')).toBe('Loading model');
  expect(footer().textContent).toBe('Loading model… 42%');
  // The model reading the prompt: a spinner until it has said how much it has read, then a bar.
  app.set(chat({ messages: [user('Hi')], footer: { kind: 'reading', text: 'Reading the prompt…', progressLabel: 'Reading the prompt' } }));
  await settle();
  expect(footer().dataset.kind).toBe('reading');
  expect(within(footer()).queryByRole('progressbar')).toBeNull();
  expect(footer().querySelector('.animate-spin')).toBeTruthy();
  expect(footer().textContent).toBe('Reading the prompt…');
  app.set(
    chat({
      messages: [user('Hi')],
      footer: { kind: 'reading', text: 'Reading the prompt… 45%', progress: 0.45, progressLabel: 'Reading the prompt' },
    })
  );
  await settle();
  expect(within(footer()).getByRole('progressbar').getAttribute('aria-valuenow')).toBe('45');
  expect(within(footer()).getByRole('progressbar').getAttribute('aria-label')).toBe('Reading the prompt');
  expect(footer().querySelector('.animate-spin')).toBeNull();
  expect(footer().textContent).toBe('Reading the prompt… 45%');
  app.set(chat({ messages: [user('Hi')], footer: { kind: 'waitingForModel', text: 'Waiting for model. Another chat is generating.' } }));
  await settle();
  expect(within(footer()).queryByRole('progressbar')).toBeNull();
  expect(footer().querySelector('.animate-spin')).toBeTruthy();
  app.set(chat({ messages: [user('Hi')], footer: { kind: 'error', text: 'The model could not be loaded.', label: 'Retry', action: 'retry' } }));
  await settle();
  expect(footer().getAttribute('role')).toBe('alert');
  expect(footer().querySelector('.animate-spin')).toBeNull();
  fireEvent.click(screen.getByTestId('footer-action'));
  app.set(chat({ messages: [user('Hi')], footer: { kind: 'unanswered', text: 'No response.', label: 'Generate', action: 'regenerate' } }));
  await settle();
  expect(footer().querySelector('svg')).toBeNull();
  fireEvent.click(screen.getByTestId('footer-action'));
  await settle();
  expect(app.calls.map((item) => item.command)).toEqual(['retry', 'regenerate']);
});

test('Regenerate and the turn summary say what they are when pointed at', async () => {
  const step = assistant('', { calls: [call('read_file', 'Reader.swift', 'Done')] });
  const reply = assistant('Done', { canRegenerate: true, summary: '2 steps · 1 tool call · 4.1 s generating · 0.9 s in tools' });
  await renderChat(transcript, agent({ messages: [user('Go'), step, reply] }));
  const regenerate = screen.getByTestId('message-regenerate');
  expect(regenerate.getAttribute('aria-label')).toBe('Regenerate');
  fireEvent.pointerMove(regenerate);
  await settle();
  expect(screen.getByRole('tooltip').textContent).toBe('Run this turn again from your message. What the tools already did is not undone.');
  fireEvent.pointerMove(screen.getByTestId('message-summary'));
  await settle();
  expect(screen.getAllByRole('tooltip').map((tooltip) => tooltip.textContent)).toContain(
    'This turn: model responses, tool calls, time generating, and time the tools ran'
  );
});

test('a queued message’s menu sends it next, moves it, or removes it', async () => {
  const queue = [
    { id: 'q1', text: 'First' },
    { id: 'q2', text: 'Second' },
    { id: 'q3', text: 'Third', note: '1 file' },
  ];
  const { app } = await renderChat(composer, chat({ busy: true, canQueue: true, queue, queueTitle: '3 messages queued' }));
  const rows = screen.getAllByTestId('queue-row');
  const choose = async (row: HTMLElement, item: string) => {
    fireEvent.contextMenu(row);
    await settle();
    fireEvent.click(screen.getByTestId(item));
    await settle();
  };
  fireEvent.contextMenu(rows[0]);
  await settle();
  const first = within(screen.getByTestId('queue-context-menu')).getAllByRole('menuitem');
  expect(first.map((item) => item.textContent)).toEqual(['Send Next', 'Move Up', 'Move Down', 'Remove from Queue']);
  // The first in line cannot go any further up.
  expect(first.map((item) => item.hasAttribute('data-disabled'))).toEqual([true, true, false, false]);
  fireEvent.keyDown(screen.getByTestId('queue-context-menu'), { key: 'Escape' });
  await settle();
  await choose(rows[2], 'queue-move-next');
  await choose(rows[2], 'queue-move-up');
  await choose(rows[1], 'queue-move-down');
  await choose(rows[1], 'queue-context-remove');
  expect(app.calls).toMatchObject([
    { command: 'moveQueued', args: { id: 'q3', index: 0 } },
    { command: 'moveQueued', args: { id: 'q3', index: 1 } },
    { command: 'moveQueued', args: { id: 'q2', index: 2 } },
    { command: 'removeQueued', args: { id: 'q2' } },
  ]);
  fireEvent.contextMenu(rows[2]);
  await settle();
  expect(screen.getByTestId('queue-move-down').hasAttribute('data-disabled')).toBe(true);
});

test('an attachment chip shows what kind of file it is, and a picture for an image that has one', async () => {
  const files = [
    file('notes.txt', '3 KB'),
    file('paper.pdf', '2 MB'),
    file('broken.png', '1 MB'),
    file('shot.png', '1 MB', { image: thumbnail }),
    file('remote.png', '1 MB', { image: 'https://example.invalid/x.png' }),
  ];
  await renderChat(composer, chat({ attachments: files }));
  const chips = screen.getAllByTestId('attachment-chip');
  expect(chips.map((chip) => chip.querySelector('[data-testid="attachment-icon"]')?.getAttribute('data-kind') ?? 'picture')).toEqual([
    'text',
    'pdf',
    'image',
    'picture',
    'image',
  ]);
  const icons = chips.slice(0, 3).map((chip) => chip.querySelector('svg')?.getAttribute('class'));
  expect(new Set(icons).size).toBe(3);
  expect(chips.flatMap((chip) => [...chip.querySelectorAll('img')].map((image) => image.getAttribute('src')))).toEqual([thumbnail]);
});

test('the no-models page and a fresh page are components the window chooses between', async () => {
  const none = { folders: ['~/.cache/huggingface/hub', '~/Models'], exampleCommand: 'hf download org/model' };
  const view = await renderChat(<EmptyState kind="noModels" />, chat({ models: [], noModels: none }));
  expect(screen.getAllByTestId('empty-model-folder').map((node) => node.textContent)).toEqual(none.folders);
  expect(screen.getByTestId('empty-state').textContent).toContain('It does not download them.');
  view.unmount();
  await renderChat(<EmptyState kind="freshChat" />, chat({ anonymous: true }));
  expect(screen.getByTestId('empty-state').textContent).toContain('Zero retention chat');
});

test('token fields take whole numbers and a seed takes any unsigned 64-bit integer', () => {
  expect(wholeNumber(' 2048 ')).toBe(2048);
  expect(wholeNumber('2,048')).toBeNull();
  expect(wholeNumber('1e3')).toBeNull();
  expect(wholeNumber('-4')).toBeNull();
  expect(wholeNumber('')).toBeNull();
  expect(wholeNumber('99999999999999999999')).toBeNull();
  expect(seedText('0042')).toBe('42');
  expect(seedText('18446744073709551615')).toBe('18446744073709551615');
  expect(seedText('18446744073709551616')).toBeNull();
  expect(seedText('4.2')).toBeNull();
  expect(seedText('')).toBeNull();
});
