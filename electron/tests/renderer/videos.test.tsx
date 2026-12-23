import { act, fireEvent, render, screen, within } from '@testing-library/react';
import { expect, test, vi } from 'vitest';
import { App } from '@/surfaces/chat/app';
import { createChatStore } from '@/surfaces/chat/store';
import { Transcript } from '@/surfaces/chat/transcript';
import type { FullToolVideo, Snapshot, ToolCall, ToolVideo, VideoProgress } from '@/surfaces/chat/types';
import { createVideos, videoBlob } from '@/surfaces/chat/videos';
import { agent, assistant, call, user } from '../../scripts/gallery/fixtures.cjs';
import { fakeApp, renderChat, root, settle } from './harness';

// What the chat window draws for a video the video tool made: the video in its call's
// row, played from an object URL of its bytes, the menu on it and the eye on the row's
// header, the row while the video is being made, and when each URL is let go.

const transcript = <Transcript messagesRef={{ current: null }} />;

// Eight bytes standing in for the app's MP4: what matters here is that they arrive whole.
const bytes = [0, 0, 0, 24, 102, 116, 121, 112];
const mp4 = 'data:video/mp4;base64,' + btoa(String.fromCharCode(...bytes));
const clip = (extra: Partial<ToolVideo> = {}): ToolVideo => ({
  id: 'video-1',
  label: 'Generated video',
  width: 832,
  height: 480,
  seconds: 5.04,
  hidden: false,
  ...extra,
});
const full = (video = mp4, id = 'video-1'): FullToolVideo => ({
  id,
  label: 'Generated video',
  width: 832,
  height: 480,
  seconds: 5.04,
  video,
});
const videoCall = (videos: ToolVideo[] = [clip()], extra: Partial<ToolCall> = {}) =>
  call('generate_video', 'A red kite over a beach', 'Done', { id: 'call-kite', duration: '41 s', videos, ...extra });
// The same messages each time, so that the row stays on the page as the app changes it.
const turn = (videos?: ToolVideo[]) =>
  agent({
    messages: [user('Make a clip of a kite', { id: 'u-kite' }), assistant('', { id: 'a-kite', calls: [videoCall(videos)] })],
  });
const url = (index: number) => 'blob:localagent://app/video-' + index;

/**
 * Object URLs, which jsdom does not have: every Blob made into one is kept, and every URL
 * let go is seen. What the last test's window let go when it closed is let go first.
 */
async function objectURLs() {
  await settle();
  const blobs: Blob[] = [];
  const create = vi.spyOn(URL, 'createObjectURL').mockImplementation((blob) => {
    blobs.push(blob as Blob);
    return url(blobs.length);
  });
  const revoke = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
  return { blobs, create, revoke };
}

/** The whole window, over an app that answers `toolVideo` from the first frame. */
async function open(snapshot: Snapshot, answer: (args: Record<string, unknown>) => unknown = () => full()) {
  const app = fakeApp(snapshot);
  app.on('toolVideo', answer);
  const store = createChatStore(app.api, (callback) => {
    queueMicrotask(callback);
    return 1;
  });
  const view = render(<App store={store} api={app.api} />, { container: root() });
  await settle();
  await settle();
  return { ...view, app, store };
}

/** What something's tooltip says, as the pointer rests on it; then the pointer moves away. */
const tooltip = async (node: Element) => {
  fireEvent.pointerMove(node);
  await settle();
  const text = screen.getByRole('tooltip').textContent;
  fireEvent.pointerLeave(node);
  fireEvent.keyDown(document, { key: 'Escape' });
  await settle();
  return text;
};

test('a video is asked for once, stands in as a box of its size, then plays from an object URL of its bytes', async () => {
  const urls = await objectURLs();
  let answer: (value: FullToolVideo) => void = () => {};
  const { app } = await open(turn(), () => new Promise<FullToolVideo>((resolve) => (answer = resolve)));
  const box = screen.getByTestId('tool-video');
  // Under the header whether or not the row is open, at half its pixel size.
  expect(screen.queryByTestId('tool-call-details')).toBeNull();
  expect(box.dataset.id).toBe('video-1');
  expect(box.style.width).toBe('min(100%, 416px)');
  expect(box.style.aspectRatio).toBe('832 / 480');
  expect(box.dataset.ready).toBe('false');
  expect(box.querySelector('video')).toBeNull();
  expect(app.sent('toolVideo')).toEqual([{ id: 'video-1', expectedChatID: 'c-2' }]);
  expect(urls.create).not.toHaveBeenCalled();

  await act(async () => answer(full()));
  const player = screen.getByTestId('tool-video-player') as HTMLVideoElement;
  expect(box.dataset.ready).toBe('true');
  expect(box.contains(player)).toBe(true);
  expect(player.getAttribute('src')).toBe(url(1));
  // The bytes the app sent, whole, as an MP4.
  expect(urls.blobs).toHaveLength(1);
  expect(urls.blobs[0].type).toBe('video/mp4');
  expect([...new Uint8Array(await urls.blobs[0].arrayBuffer())]).toEqual(bytes);
  // It plays when the user starts it, with the controls Chromium draws, and never by itself.
  expect(player.hasAttribute('controls')).toBe(true);
  expect(player.hasAttribute('autoplay')).toBe(false);
  expect(player.hasAttribute('loop')).toBe(false);
  expect(player.getAttribute('preload')).toBe('metadata');
  expect(player.hasAttribute('playsinline')).toBe(true);
  expect(player.getAttribute('aria-label')).toBe('Generated video');
  // Saving it is the app's (Save Video…), and it stays in the window: Chromium's own ways
  // of downloading, casting or floating it are left out, and so is fullscreen.
  expect(player.getAttribute('controlslist')).toBe('nodownload nofullscreen noremoteplayback');
  expect(player.hasAttribute('disablepictureinpicture')).toBe(true);
  expect(player.hasAttribute('disableremoteplayback')).toBe(true);

  // Drawn again by later snapshots, it is neither asked for again nor made into another URL.
  app.change({ busy: true });
  await settle();
  expect(app.sent('toolVideo')).toHaveLength(1);
  expect(urls.create).toHaveBeenCalledTimes(1);
  expect(urls.revoke).not.toHaveBeenCalled();
  // A click is the player's own: nothing opens larger, and nothing is asked of the app.
  const sent = app.calls.length;
  fireEvent.click(player);
  await settle();
  expect(screen.queryByRole('dialog')).toBeNull();
  expect(app.calls).toHaveLength(sent);
});

test('a video is let go when the window shows another chat, and an answer that comes too late makes no URL', async () => {
  const urls = await objectURLs();
  const { app } = await open(turn());
  expect(screen.getByTestId('tool-video-player').getAttribute('src')).toBe(url(1));
  app.set(agent({ chatID: 'c-3', title: 'Another chat', messages: [user('Hello')] }));
  await settle();
  await settle();
  expect(screen.queryByTestId('tool-video')).toBeNull();
  expect(urls.revoke.mock.calls).toEqual([[url(1)]]);

  // Back to the chat: its video is asked for again. The window moves on before the answer.
  let answer: (value: FullToolVideo) => void = () => {};
  app.on('toolVideo', () => new Promise<FullToolVideo>((resolve) => (answer = resolve)));
  app.set(turn());
  await settle();
  await settle();
  expect(app.sent('toolVideo')).toEqual([
    { id: 'video-1', expectedChatID: 'c-2' },
    { id: 'video-1', expectedChatID: 'c-2' },
  ]);
  app.set(agent({ chatID: 'c-3', title: 'Another chat', messages: [user('Hello')] }));
  await settle();
  await act(async () => answer(full()));
  await settle();
  expect(urls.create).toHaveBeenCalledTimes(1);
  expect(urls.revoke).toHaveBeenCalledTimes(1);
});

test('a video whose row goes is let go, and one whose row is drawn afresh is neither let go nor asked for again', async () => {
  const urls = await objectURLs();
  const { app } = await open(turn());
  expect(screen.getByTestId('tool-video-player').getAttribute('src')).toBe(url(1));
  // The same call in a message the window draws afresh: its row is put on the page again.
  app.set(
    agent({
      messages: [user('Make a clip of a kite', { id: 'u-kite' }), assistant('Here it is.', { id: 'a-other', calls: [videoCall()] })],
    })
  );
  await settle();
  await settle();
  expect(screen.getByTestId('message-markdown').textContent).toBe('Here it is.');
  expect(screen.getByTestId('tool-video-player').getAttribute('src')).toBe(url(1));
  expect(app.sent('toolVideo')).toHaveLength(1);
  expect(urls.revoke).not.toHaveBeenCalled();
  // Regenerated, or edited and sent again: the message and its video leave the chat.
  app.set(agent({ messages: [user('Make a clip of a kite', { id: 'u-kite' })] }));
  await settle();
  await settle();
  expect(screen.queryByTestId('tool-video')).toBeNull();
  expect(urls.revoke.mock.calls).toEqual([[url(1)]]);
});

test.each([
  ['another kind of video', 'data:video/webm;base64,GkXfow=='],
  ['an address', 'https://example.invalid/kite.mp4'],
  ['a file', 'file:///Users/alex/kite.mp4'],
  ['an object URL', 'blob:localagent://app/0b8f'],
  ['an MP4 that is not base64', 'data:video/mp4;base64,<video src=x>'],
  ['an MP4 cut short', 'data:video/mp4;base64,A'],
])('%s is never played as a generated video', async (_name, source) => {
  const urls = await objectURLs();
  const { container } = await open(turn(), () => full(source));
  expect(screen.getByTestId('tool-video-missing').textContent).toBe('The video could not be shown.');
  expect(container.querySelector('video')).toBeNull();
  expect(container.innerHTML).not.toContain(source);
  expect(urls.create).not.toHaveBeenCalled();
});

test('a video the app refuses, that cannot be played, or whose size is not known, is said to be missing', async () => {
  const urls = await objectURLs();
  const refused = await open(turn(), () => {
    throw new Error('not a video of this chat');
  });
  expect(screen.getByTestId('tool-video-missing').textContent).toBe('The video could not be shown.');
  // Not the window's own failure: nothing asks the user to retry loading the chat.
  expect(screen.queryByTestId('banner-failure')).toBeNull();
  refused.unmount();

  // The player cannot play what it was given: the row says so, and the URL is let go.
  const broken = await open(turn());
  fireEvent.error(screen.getByTestId('tool-video-player'));
  await settle();
  expect(screen.getByTestId('tool-video-missing').textContent).toBe('The video could not be shown.');
  expect(screen.queryByTestId('tool-video-player')).toBeNull();
  expect(urls.revoke.mock.calls).toEqual([[url(1)]]);
  broken.unmount();

  // The app leaves the size and length out when it cannot read the MP4.
  const { width: _width, height: _height, seconds: _seconds, ...unreadable } = clip();
  for (const unsized of [unreadable, clip({ width: 0, height: 0 }), clip({ width: Number.NaN }), clip({ hidden: true, height: 0 })]) {
    const view = await open(turn([unsized]));
    expect(screen.getByTestId('tool-video-missing').textContent).toBe('The video could not be shown.');
    expect(screen.queryByTestId('tool-video-hidden')).toBeNull();
    expect(view.app.sent('toolVideo')).toEqual([]);
    view.unmount();
  }
});

test('the menu on a video saves it or hides it, each by asking the app, and copies nothing', async () => {
  await objectURLs();
  const { app } = await open(turn());
  fireEvent.contextMenu(screen.getByTestId('tool-video'));
  await settle();
  expect(screen.getByTestId('tool-video-menu')).toBeTruthy();
  expect(screen.getAllByRole('menuitem').map((item) => item.textContent)).toEqual(['Save Video…', 'Hide Video']);
  fireEvent.click(screen.getByTestId('tool-video-save'));
  await settle();
  // A right-click on the player itself opens the same menu.
  fireEvent.contextMenu(screen.getByTestId('tool-video-player'));
  await settle();
  expect(screen.getAllByRole('menuitem').map((item) => item.textContent)).toEqual(['Save Video…', 'Hide Video']);
  expect(screen.getByTestId('tool-video-visibility').dataset.hidden).toBe('false');
  fireEvent.click(screen.getByTestId('tool-video-visibility'));
  await settle();
  // The page is never given a path: the app saves it through its own save panel.
  expect(app.sent('saveVideo')).toEqual([{ id: 'video-1', expectedChatID: 'c-2' }]);
  expect(app.sent('setImageHidden')).toEqual([{ id: 'video-1', hidden: true, expectedChatID: 'c-2' }]);
  for (const command of ['copyImage', 'saveImage', 'toolImage']) expect(app.sent(command), command).toEqual([]);
});

test('the eye on the header hides a video, which leaves a gray box of its size, and shows it again', async () => {
  const urls = await objectURLs();
  const { app } = await renderChat(transcript, turn(), { toolVideo: () => full() });
  await settle();
  const eye = () => screen.getByTestId('tool-call-visibility');
  expect(screen.getByTestId('tool-video-player')).toBeTruthy();
  expect(eye().dataset.hidden).toBe('false');
  expect(eye().getAttribute('aria-label')).toBe('Hide Video');
  expect(await tooltip(eye())).toBe('Hide the video');
  // Beside the header's button, never inside it.
  expect(screen.getByTestId('tool-call-toggle').contains(eye())).toBe(false);
  fireEvent.click(eye());
  await settle();
  expect(app.sent('setImageHidden')).toEqual([{ id: 'video-1', hidden: true, expectedChatID: 'c-2' }]);

  // The app says it is hidden.
  app.set(turn([clip({ hidden: true })]));
  await settle();
  expect(screen.queryByTestId('tool-video')).toBeNull();
  const box = screen.getByTestId('tool-video-hidden');
  expect(box.dataset.id).toBe('video-1');
  expect(box.textContent).toBe('Video hidden');
  expect(box.getAttribute('aria-label')).toBe('Video hidden');
  expect(box.getAttribute('role')).toBe('img');
  expect(box.querySelector('svg')).toBeTruthy();
  // The same size as the video, so nothing in the transcript moves.
  expect(box.style.width).toBe('min(100%, 416px)');
  expect(box.style.aspectRatio).toBe('832 / 480');
  expect(screen.getByTestId('tool-call').querySelector('video')).toBeNull();
  expect(eye().dataset.hidden).toBe('true');
  expect(eye().getAttribute('aria-label')).toBe('Show Video');
  expect(await tooltip(eye())).toBe('Show the video');
  fireEvent.click(eye());
  await settle();
  expect(app.sent('setImageHidden')).toEqual([
    { id: 'video-1', hidden: true, expectedChatID: 'c-2' },
    { id: 'video-1', hidden: false, expectedChatID: 'c-2' },
  ]);

  // Shown again: the bytes it had are played again, without asking for them again.
  app.set(turn([clip({ hidden: false })]));
  await settle();
  expect(screen.getByTestId('tool-video-player').getAttribute('src')).toBe(url(1));
  expect(app.sent('toolVideo')).toHaveLength(1);
  expect(urls.create).toHaveBeenCalledTimes(1);
});

test('the eye says what it does in the app’s words when the row carries them, for a video or a picture', async () => {
  await objectURLs();
  const withEye = (made: Partial<ToolCall>, visibility: ToolCall['visibility']) =>
    agent({ messages: [assistant('', { id: 'a-kite', calls: [videoCall([clip()], { ...made, visibility })] })] });
  const { app } = await renderChat(transcript, withEye({}, { hidden: false, title: 'Conceal Clip', help: 'Conceal the clip' }), {
    toolVideo: () => full(),
  });
  const eye = () => screen.getByTestId('tool-call-visibility');
  expect(eye().getAttribute('aria-label')).toBe('Conceal Clip');
  expect(await tooltip(eye())).toBe('Conceal the clip');
  // Struck through when the app says what the call made is hidden; clicking shows it.
  app.set(withEye({ videos: [clip({ hidden: true })] }, { hidden: true, title: 'Reveal Clip', help: 'Reveal the clip' }));
  await settle();
  expect(eye().dataset.hidden).toBe('true');
  expect(eye().getAttribute('aria-label')).toBe('Reveal Clip');
  expect(await tooltip(eye())).toBe('Reveal the clip');
  fireEvent.click(eye());
  await settle();
  expect(app.sent('setImageHidden')).toEqual([{ id: 'video-1', hidden: false, expectedChatID: 'c-2' }]);
  // A picture's eye takes the app's words in the same way.
  const picture = { id: 'picture-1', label: 'Generated image', width: 1344, height: 768 };
  app.set(
    withEye(
      { name: 'generate_image', kind: 'generate_image', videos: undefined, images: [picture] },
      { hidden: false, title: 'Put Away Picture', help: 'Put the picture away' }
    )
  );
  await settle();
  expect(eye().getAttribute('aria-label')).toBe('Put Away Picture');
  expect(await tooltip(eye())).toBe('Put the picture away');
});

test('a hidden video is never asked for, its menu shows it again, and a row without one has no eye', async () => {
  const urls = await objectURLs();
  const other = call('read_file', 'notes.txt', 'Done', { duration: '0.1 s' });
  const shown = (hidden: boolean) =>
    agent({
      messages: [
        user('Make a clip of a kite', { id: 'u-kite' }),
        assistant('', { id: 'a-kite', calls: [videoCall([clip({ hidden })]), other] }),
      ],
    });
  const { app } = await open(shown(true));
  expect(app.sent('toolVideo')).toEqual([]);
  expect(urls.create).not.toHaveBeenCalled();
  expect(screen.getAllByTestId('tool-call-visibility')).toHaveLength(1);
  fireEvent.contextMenu(screen.getByTestId('tool-video-hidden'));
  await settle();
  expect(screen.getAllByRole('menuitem').map((item) => item.textContent)).toEqual(['Save Video…', 'Show Video']);
  expect(screen.getByTestId('tool-video-visibility').dataset.hidden).toBe('true');
  fireEvent.click(screen.getByTestId('tool-video-visibility'));
  await settle();
  expect(app.sent('setImageHidden')).toEqual([{ id: 'video-1', hidden: false, expectedChatID: 'c-2' }]);

  // Shown again: asked for then, once.
  app.set(shown(false));
  await settle();
  await settle();
  expect(screen.queryByTestId('tool-video-hidden')).toBeNull();
  expect(screen.getByTestId('tool-video-player').getAttribute('src')).toBe(url(1));
  expect(app.sent('toolVideo')).toEqual([{ id: 'video-1', expectedChatID: 'c-2' }]);
});

test('while a video is made its row shows how far it is, from the prompt being written to the video being finished', async () => {
  const making = (status: string, videoProgress?: VideoProgress) =>
    agent({
      messages: [
        assistant('', {
          id: 'a-kite',
          streaming: true,
          calls: [call('generate_video', 'A kite', status, { id: 'call-kite', videoProgress })],
        }),
      ],
    });
  const { app } = await renderChat(transcript, making('Writing the prompt', { stage: 'writing' }));
  const progress = () => screen.getByTestId('tool-video-progress');
  const bar = () => within(progress()).getByRole('progressbar');
  // The words are the app's; the bar measures the stages that have a measure and pulses
  // through the rest.
  const stages: [string, VideoProgress, string | null][] = [
    ['Writing the prompt', { stage: 'writing' }, null],
    ['Loading the video model', { stage: 'loading', fraction: 0.4 }, '40'],
    ['Reading the prompt', { stage: 'encodingPrompt' }, null],
    ['Making the video, step 2 of 3', { stage: 'denoising', step: 2, total: 3 }, '67'],
    ['Finishing the video', { stage: 'decoding' }, null],
  ];
  for (const [status, stage, value] of stages) {
    app.set(making(status, stage));
    await settle();
    expect(progress().dataset.stage, status).toBe(stage.stage);
    expect(bar().getAttribute('aria-valuenow'), status).toBe(value);
    expect(bar().getAttribute('aria-label')).toBe(status);
    expect(bar().classList.contains('animate-pulse'), status).toBe(value === null);
    expect(screen.getByTestId('tool-call-status').textContent).toBe(status);
    expect(screen.getByTestId('tool-call').dataset.kind).toBe('generate_video');
    expect(screen.queryByTestId('tool-image-progress')).toBeNull();
    expect(screen.queryByTestId('tool-video')).toBeNull();
  }
  expect(screen.getByTestId('tool-call-status').dataset.state).toBe('running');
  // Before the app has said where it is, the bar is there and pulses.
  app.set(making('Waiting'));
  await settle();
  expect(screen.queryByTestId('tool-video-progress')).toBeNull();
  app.set(making('Making the video'));
  await settle();
  expect(progress().dataset.stage).toBe('starting');
  expect(bar().getAttribute('aria-valuenow')).toBeNull();

  // Stopped: no bar, and no video.
  app.set(agent({ messages: [assistant('', { id: 'a-kite', calls: [call('generate_video', 'A kite', 'Stopped', { id: 'call-kite' })] })] }));
  await settle();
  expect(screen.queryByTestId('tool-video-progress')).toBeNull();
  expect(screen.queryByTestId('tool-video')).toBeNull();
  expect(screen.queryByTestId('tool-call-visibility')).toBeNull();
});

test('videos are let go with their chat or their last row, and an answer for one that has gone makes no URL', async () => {
  const urls = await objectURLs();
  const answers: ((value: FullToolVideo | null) => void)[] = [];
  const videos = createVideos(() => new Promise((resolve) => answers.push(resolve)));
  let changes = 0;
  videos.subscribe(() => changes++);
  const first = videos.hold('a');
  videos.load('a');
  videos.load('a');
  expect(answers).toHaveLength(1);
  expect(videos.get('a')).toEqual({ state: 'loading' });
  answers[0](full(mp4, 'a'));
  await settle();
  expect(videos.get('a')).toEqual({ state: 'ready', source: url(1) });
  expect(changes).toBe(1);
  // A row drawn afresh holds it again before it would be let go: nothing happens.
  first();
  const second = videos.hold('a');
  await settle();
  expect(urls.revoke).not.toHaveBeenCalled();
  // Its last row goes: the URL is let go, once.
  second();
  second();
  await settle();
  expect(urls.revoke.mock.calls).toEqual([[url(1)]]);
  expect(videos.get('a')).toBeUndefined();

  // A row that goes while its video is on its way: the answer makes no URL.
  const gone = videos.hold('b');
  videos.load('b');
  gone();
  await settle();
  answers[1](full(mp4, 'b'));
  await settle();
  expect(videos.get('b')).toBeUndefined();
  expect(urls.create).toHaveBeenCalledTimes(1);

  // Another chat: all of it is let go, and a late answer for the last chat is dropped.
  videos.hold('c');
  videos.load('c');
  videos.hold('d');
  videos.load('d');
  answers[2](full(mp4, 'c'));
  await settle();
  expect(videos.get('c')).toEqual({ state: 'ready', source: url(2) });
  videos.clear();
  expect(urls.revoke.mock.calls.at(-1)).toEqual([url(2)]);
  expect(videos.get('c')).toBeUndefined();
  answers[3](full(mp4, 'd'));
  await settle();
  expect(videos.get('d')).toBeUndefined();
  expect(urls.create).toHaveBeenCalledTimes(2);

  // No answer: the window moved to another chat while it was on its way. It can be asked again.
  videos.hold('e');
  videos.load('e');
  answers[4](null);
  await settle();
  expect(videos.get('e')).toBeUndefined();
  videos.load('e');
  expect(answers).toHaveLength(6);
  // The player cannot play it: its URL is let go, and it stays missing.
  answers[5](full(mp4, 'e'));
  await settle();
  videos.fail('e');
  expect(videos.get('e')).toEqual({ state: 'failed' });
  expect(urls.revoke.mock.calls.at(-1)).toEqual([url(3)]);
  videos.fail('e');
  videos.load('e');
  expect(answers).toHaveLength(6);
  expect(urls.revoke).toHaveBeenCalledTimes(3);
});

test('only the app’s own MP4, base64 in a data URL, becomes a video', async () => {
  const blob = videoBlob(mp4) as Blob;
  expect(blob.type).toBe('video/mp4');
  expect([...new Uint8Array(await blob.arrayBuffer())]).toEqual(bytes);
  for (const value of [
    undefined,
    null,
    42,
    {},
    '',
    'data:video/mp4;base64,',
    'data:video/mp4,AAAA',
    'data:video/webm;base64,AAAA',
    'data:video/quicktime;base64,AAAA',
    'data:image/png;base64,AAAA',
    'data:video/mp4;base64,AAAA====',
    'data:video/mp4;base64,A',
    'data:video/mp4;base64,AAAA\n',
    ' data:video/mp4;base64,AAAA',
    'blob:localagent://app/0b8f',
    'https://example.invalid/kite.mp4',
  ])
    expect(videoBlob(value), JSON.stringify(value)).toBeNull();
});
