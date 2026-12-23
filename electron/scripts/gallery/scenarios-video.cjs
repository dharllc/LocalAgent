'use strict';

// The screens of the video tool in a chat: a video in its call's row, the row while the
// video is being made, the menu on it, and the video hidden. The shape of an entry is
// described in scenarios.cjs; `answers` is { command: (args) => what the app answers }.
const { agent, assistant, call, user } = require('./fixtures.cjs');
const { clip } = require('./video.cjs');

const kite = clip('video-kite');
const videos = { toolVideo: () => kite.full() };
// Drawn once the video is in its row, and taken after Chromium's own controls have stopped
// showing that it was loading: they fade that out over a second or so.
const played = { answers: videos, ready: 'tool-video-player', settle: 1800 };
const rightClick = (id, index = 0) =>
  `{ const node = find('${id}', ${index}); const box = node.getBoundingClientRect();
     node.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true, button: 2,
       clientX: box.left + Math.min(box.width / 2, 180), clientY: box.top + Math.min(box.height / 2, 90) })); }`;

const prompt = 'A bright red diamond kite bobbing in the wind over a wide beach, low horizon, late afternoon light';
const making = (status, videoProgress, extra = {}) =>
  call('generate_video', prompt, status, {
    arguments: [
      { name: 'prompt', value: prompt },
      { name: 'shape', value: 'landscape' },
      { name: 'seconds', value: '2' },
    ],
    videoProgress,
    ...extra,
  });

const videoTurn = [
  user('Make a short clip of a red kite over a beach.'),
  assistant('Here is the kite. It bobs in the wind over the beach for two seconds.', {
    stats: undefined,
    calls: [
      call('generate_video', prompt, 'Done', {
        duration: '1 min 35 s',
        arguments: [
          { name: 'prompt', value: prompt },
          { name: 'shape', value: 'landscape' },
          { name: 'seconds', value: '2' },
        ],
        output:
          'One landscape video with sound (832 by 480 pixels, 2 seconds) was made from your prompt and is shown to the user in the chat.',
        videos: [kite.row],
      }),
    ],
  }),
];

// The same turn with its video hidden.
const hiddenTurn = [
  videoTurn[0],
  {
    ...videoTurn[1],
    calls: videoTurn[1].calls.map((made) => ({ ...made, videos: made.videos.map((video) => ({ ...video, hidden: true })) })),
  },
];

const scenarios = [
  {
    // A video in its row, and the next one being made: the row says where it has got to,
    // and the bar under its header measures the steps.
    name: 'tool-video',
    size: [1120, 900],
    snapshot: agent({
      busy: true,
      composerPrompt: 'Queue a message',
      messages: [
        ...videoTurn,
        user('Now one upright, at dusk.'),
        assistant('', {
          stats: undefined,
          canCopy: false,
          calls: [
            making('Making the video, step 5 of 12', { stage: 'denoising', step: 5, total: 12 }, {
              target: 'The same red diamond kite over the beach at dusk, upright',
            }),
          ],
        }),
      ],
    }),
    ...played,
  },
  {
    // Every stage of making a video, one row each, from the model writing the prompt to
    // the video being finished: loading and the steps have a measure, the rest pulse.
    name: 'tool-video-stages',
    size: [1120, 760],
    snapshot: agent({
      busy: true,
      composerPrompt: 'Queue a message',
      messages: [
        user('Make a short clip of a red kite over a beach.'),
        assistant('', {
          stats: undefined,
          canCopy: false,
          streaming: true,
          calls: [
            making('Writing the prompt', { stage: 'writing' }, { state: 'writing', target: 'A bright red diamond kite bobbing in the wi' }),
            making('Loading the video model', { stage: 'loading', fraction: 0.4 }),
            making('Reading the prompt', { stage: 'encodingPrompt' }),
            making('Making the video, step 5 of 12', { stage: 'denoising', step: 5, total: 12 }),
            making('Finishing the video', { stage: 'decoding' }),
          ],
        }),
      ],
    }),
  },
  {
    name: 'tool-video-menu',
    themes: ['dark'],
    size: [1120, 760],
    snapshot: agent({ messages: videoTurn }),
    ...played,
    steps: [rightClick('tool-video')],
  },
  {
    // The user hid the video: a gray box of its size in its place, and the eye on the
    // header struck through. A hidden video is never asked for.
    name: 'tool-video-hidden',
    size: [1120, 760],
    snapshot: agent({ messages: hiddenTurn }),
  },
  {
    name: 'tool-video-hidden-menu',
    themes: ['light'],
    size: [1120, 760],
    snapshot: agent({ messages: hiddenTurn }),
    steps: [rightClick('tool-video-hidden')],
  },
  {
    name: 'tool-video-eye',
    themes: ['dark'],
    size: [1120, 760],
    snapshot: agent({ messages: videoTurn }),
    ...played,
    steps: ["hover('tool-call-visibility')"],
  },
  {
    // A video the app could not hand over, and one whose bytes are not an MP4 it made.
    name: 'tool-video-missing',
    themes: ['light'],
    snapshot: agent({
      messages: [
        videoTurn[0],
        assistant('The video was made, but this copy of the app cannot play it back.', {
          stats: undefined,
          calls: [
            call('generate_video', prompt, 'Done', { duration: '1 min 35 s', videos: [clip('video-broken').row] }),
            call('generate_video', prompt, 'Done', { duration: '1 min 31 s', videos: [clip('video-refused').row] }),
          ],
        }),
      ],
    }),
    answers: {
      toolVideo: ({ id }) =>
        id === 'video-broken'
          ? { ...kite.full(), id, video: 'data:video/webm;base64,AAAA' }
          : (() => {
              throw new Error('Not a video of this chat');
            })(),
    },
  },
];

module.exports = { scenarios };
