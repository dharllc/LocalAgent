import { fireEvent, screen, within } from '@testing-library/react';
import { expect, test } from 'vitest';
import { groupTurns, isRemark, partOf, runProblem } from '@/surfaces/chat/state';
import { Transcript } from '@/surfaces/chat/transcript';
import type { Message, Snapshot } from '@/surfaces/chat/types';
import { agent, assistant, call, thumbnail, user } from '../../scripts/gallery/fixtures.cjs';
import { parse } from '../../scripts/gallery/markdown.cjs';
import { renderChat, settle } from './harness';

// An agent's turn: every step on show while it works, one line and the answer once it is over.

const transcript = <Transcript messagesRef={{ current: null }} />;
const summary = '3 steps · 2 tool calls · 4.1 s generating · 0.9 s in tools';
const question = () => user('Fix the reader and run the tests.');
const look = (extra: Partial<Message> = {}) =>
  assistant('I’ll look at the reader.', { calls: [call('read_file', 'Reader.swift', 'Done', { output: 'the file' })], ...extra });
const run = (extra: Partial<Message> = {}) =>
  assistant('', { thinking: 'Now the tests.', calls: [call('run_command', 'swift test', 'Done', { duration: '19 s' })], ...extra });
const answer = (extra: Partial<Message> = {}) => assistant('Fixed, and all **42** tests pass.', { summary, ...extra });

const parts = () => screen.getAllByTestId('message').map((row) => [row.dataset.role, row.dataset.part]);
const toggle = () => screen.getByTestId('run-toggle');

test('a transcript is exchanges: a message of the user’s and every response to it', () => {
  const [first, second] = [question(), user('And now?')];
  const [one, two, three] = [look(), answer(), assistant('Nothing more.')];
  const result = { ...user('the output'), role: 'tool' } as Message;
  expect(groupTurns([first, one, result, two, second, three])).toEqual([
    { id: first.id, user: first, replies: [one, two] },
    { id: second.id, user: second, replies: [three] },
  ]);
  // A chat whose first messages were left out may begin with a response.
  expect(groupTurns([two, second])).toEqual([
    { id: two.id, replies: [two] },
    { id: second.id, user: second, replies: [] },
  ]);
});

test('a short line between two calls folds away with them; anything written to be read does not', () => {
  expect(isRemark('Now I’ll run the tests.')).toBe(true);
  expect(isRemark('  ')).toBe(true);
  expect(isRemark('One paragraph.\n\nAnother.')).toBe(false);
  expect(isRemark('a'.repeat(281))).toBe(false);
});

test('what a row draws follows from where its turn stands', () => {
  const state = { usesTools: true, working: false, open: false, answered: true };
  expect(partOf(answer(), true, { ...state, usesTools: false })).toBe('whole');
  expect(partOf(look(), false, { ...state, working: true })).toBe('step');
  expect(partOf(look(), false, state)).toBeUndefined();
  expect(partOf(look({ text: 'One.\n\nTwo.' }), false, state)).toBe('kept');
  expect(partOf(look(), false, { ...state, open: true })).toBe('step');
  expect(partOf(answer(), true, state)).toBe('answer');
  expect(partOf(run(), true, { ...state, answered: false, open: true })).toBe('last');
});

test('the line of a finished run is marked by the worst that happened in it', () => {
  const failed = run({ calls: [call('run_command', 'swift test', 'Error')] });
  const denied = run({ calls: [call('run_command', 'rm -rf .build', 'Denied')] });
  expect(runProblem([look(), answer()])).toBeUndefined();
  expect(runProblem([look(), denied, answer()])).toBe('denied');
  expect(runProblem([denied, failed, answer()])).toBe('failed');
});

test('a finished run is its summary and its answer, and the line opens every step', async () => {
  await renderChat(transcript, agent({ messages: [question(), look(), run(), answer({ thinking: 'Say so.' })] }));
  expect(toggle().getAttribute('aria-expanded')).toBe('false');
  expect(screen.getByTestId('message-summary').textContent).toBe(summary);
  expect(parts()).toEqual([
    ['user', 'whole'],
    ['assistant', 'answer'],
  ]);
  expect(screen.queryByTestId('tool-call')).toBeNull();
  expect(screen.queryByTestId('message-thinking')).toBeNull();
  // The answer's own measurements are under it, as under any answer.
  expect(within(screen.getAllByTestId('message')[1]).getByTestId('message-stats')).toBeTruthy();

  fireEvent.click(toggle());
  await settle();
  expect(toggle().getAttribute('aria-expanded')).toBe('true');
  expect(parts()).toEqual([
    ['user', 'whole'],
    ['assistant', 'step'],
    ['assistant', 'step'],
    ['assistant', 'answer'],
  ]);
  expect(screen.getAllByTestId('tool-call-target').map((node) => node.textContent)).toEqual(['Reader.swift', 'swift test']);
  // What the model thought before it answered is the last of the steps.
  expect(screen.getAllByTestId('message-thinking')).toHaveLength(2);

  fireEvent.click(toggle());
  await settle();
  expect(parts()).toEqual([
    ['user', 'whole'],
    ['assistant', 'answer'],
  ]);
});

test('an answer that took no tools has no line', async () => {
  await renderChat(transcript, agent({ messages: [question(), assistant('Nothing to fix.')] }));
  expect(screen.queryByTestId('run')).toBeNull();
  expect(parts()).toEqual([
    ['user', 'whole'],
    ['assistant', 'whole'],
  ]);
});

test('while the model works each step is on show, and when it is over the answer is the row it was', async () => {
  const [asked, first, second] = [question(), look(), run()];
  let parsed: string[] = [];
  const last = { id: 'a-last', stats: undefined, summary: undefined };
  const at = (...messages: Message[]) => agent({ busy: true, messages: [asked, ...messages] });
  const { app } = await renderChat(transcript, at(first), {
    markdown: (args) => {
      parsed.push(String(args.text));
      return parse(String(args.text), Boolean(args.streaming));
    },
  });
  expect(screen.queryByTestId('run')).toBeNull();
  app.set(at(first, second));
  await settle();
  app.set(at(first, second, answer({ ...last, text: 'Fixed, and', streaming: true })));
  await settle();
  app.set(at(first, second, answer(last)));
  await settle();
  // Still busy, with the answer written: it is not over until the app says so.
  expect(screen.queryByTestId('run')).toBeNull();
  expect(parts().map(([, part]) => part)).toEqual(['whole', 'step', 'step', 'step']);
  const drawn = within(screen.getAllByTestId('message')[3]).getByTestId('message-markdown');
  parsed = [];

  app.set(agent({ messages: [asked, first, second, answer({ id: 'a-last' })] }));
  await settle();
  expect(screen.getByTestId('run').dataset.state).toBe('closed');
  expect(parts().map(([, part]) => part)).toEqual(['whole', 'answer']);
  // The same element, with nothing asked for again: no flash of the text without its formatting.
  expect(screen.getByTestId('message-markdown')).toBe(drawn);
  expect(parsed).toEqual([]);
});

test('a finished run stays as it is while the next message is on its way', async () => {
  const [asked, ...replies] = [question(), look(), run(), answer()];
  const { app } = await renderChat(transcript, agent({ messages: [asked, ...replies] }));
  // Sent: the app is busy, and the message is not in the list yet.
  const unsummed = replies.map((reply) => ({ ...reply, summary: undefined }));
  app.set(agent({ busy: true, messages: [asked, ...unsummed] }));
  await settle();
  expect(screen.getByTestId('run').dataset.state).toBe('closed');
  expect(screen.queryByTestId('tool-call')).toBeNull();
  // Opened by the user, it is still open once the next turn is under way.
  fireEvent.click(toggle());
  await settle();
  app.set(agent({ busy: true, messages: [asked, ...replies, user('And now?'), assistant('', { streaming: true })] }));
  await settle();
  expect(screen.getByTestId('run').dataset.state).toBe('open');
  expect(screen.getAllByTestId('tool-call')).toHaveLength(2);
});

test('run again, a turn is on show as it happens, and folds afresh', async () => {
  const asked = question();
  const { app } = await renderChat(transcript, agent({ messages: [asked, look(), answer()] }));
  fireEvent.click(toggle());
  await settle();
  app.set(agent({ busy: true, messages: [asked] }));
  await settle();
  app.set(agent({ busy: true, messages: [asked, assistant('', { streaming: true })] }));
  await settle();
  app.set(agent({ busy: true, messages: [asked, look()] }));
  await settle();
  expect(screen.queryByTestId('run')).toBeNull();
  expect(screen.getAllByTestId('tool-call')).toHaveLength(1);
  app.set(agent({ messages: [asked, look(), answer()] }));
  await settle();
  expect(screen.getByTestId('run').dataset.state).toBe('closed');
});

test('nothing worth reading is folded away: a picture and a text of some length stay', async () => {
  const picture = { id: 'picture-1', label: 'Generated image', width: 640, height: 480, thumbnail };
  const drawing = assistant('Here is the first try.', {
    calls: [
      call('generate_image', 'A red kite', 'Done', { images: [picture] }),
      call('write_file', 'prompts.md', 'Done'),
    ],
  });
  const plan = assistant('First the reader.\n\nThen the tests.', { calls: [call('list_files', '.', 'Done')] });
  const asked = question();
  const live = (snapshot: Partial<Snapshot>) => agent({ messages: [asked, drawing, plan], ...snapshot });
  const { app } = await renderChat(transcript, live({ busy: true }));
  const image = screen.getByTestId('tool-image');
  app.set(live({ messages: [asked, drawing, plan, answer()] }));
  await settle();
  expect(screen.getByTestId('run').dataset.state).toBe('closed');
  expect(parts().map(([, part]) => part)).toEqual(['whole', 'kept', 'kept', 'answer']);
  // The picture is the one that was drawn, with the call that made it and no other.
  expect(screen.getByTestId('tool-image')).toBe(image);
  expect(screen.getAllByTestId('tool-call').map((row) => row.dataset.kind)).toEqual(['generate_image']);
  const [, first, second] = screen.getAllByTestId('message');
  expect(within(first).queryByTestId('message-markdown')).toBeNull();
  expect(second.textContent).toContain('Then the tests.');
});

test('a run that failed on the way says so on its line', async () => {
  const failed = run({ calls: [call('run_command', 'swift test', 'Error')] });
  const { app } = await renderChat(transcript, agent({ messages: [question(), failed, answer()] }));
  expect(within(toggle()).getByRole('img', { name: 'A tool call failed' })).toBeTruthy();
  const denied = run({ calls: [call('run_command', 'rm -rf .build', 'Denied')] });
  app.set(agent({ messages: [question(), denied, answer()] }));
  await settle();
  expect(within(toggle()).getByRole('img', { name: 'A tool call was denied' })).toBeTruthy();
  // With the stats line switched off the app has no summary: the line is still there to open.
  app.set(agent({ messages: [question(), look(), answer({ summary: undefined })] }));
  await settle();
  expect(toggle().textContent).toBe('Steps');
});

test('a run that stopped before it answered stays open, with what can be done under it', async () => {
  const stopped = run({ summary, canRegenerate: true, error: 'The model stopped responding.' });
  const { app } = await renderChat(transcript, agent({ messages: [question(), look(), stopped] }));
  expect(screen.getByTestId('run').dataset.state).toBe('open');
  expect(parts().map(([, part]) => part)).toEqual(['whole', 'step', 'last']);
  // The error and Retry are after the steps, and stay when they are folded.
  const end = screen.getByTestId('message-end');
  expect(end.textContent).toContain('The model stopped responding.');
  expect(screen.getAllByTestId('message-error')).toHaveLength(1);
  fireEvent.click(toggle());
  await settle();
  expect(screen.queryByTestId('tool-call')).toBeNull();
  fireEvent.click(within(screen.getByTestId('message-end')).getByTestId('message-retry'));
  await settle();
  expect(app.sent('retry')).toHaveLength(1);
});

test('a run the user was looking into, or reading further up, does not fold when it ends', async () => {
  const finish = async (prepare: (chat: Awaited<ReturnType<typeof renderChat>>) => void, step = look()) => {
    const asked = question();
    const view = await renderChat(transcript, agent({ busy: true, messages: [asked, step] }));
    prepare(view);
    view.app.set(agent({ messages: [asked, step, answer()] }));
    await settle();
    const state = screen.getByTestId('run').dataset.state;
    view.unmount();
    return state;
  };
  expect(await finish(() => {})).toBe('closed');
  expect(await finish(() => fireEvent.click(screen.getByTestId('tool-call-toggle')))).toBe('open');
  expect(await finish(() => {}, look({ thinking: 'Hm.', showsThinking: true }))).toBe('open');
  expect(await finish(({ env }) => void (env.following = () => false))).toBe('open');
});

test('where older messages left the model’s context is marked at the response it was, or over the line that hides it', async () => {
  const [step, end] = [look(), answer()];
  const asked = question();
  const { app } = await renderChat(transcript, agent({ busy: true, messages: [asked, step], contextMarker: step.id }));
  expect(within(screen.getAllByTestId('message')[1]).getByTestId('context-marker')).toBeTruthy();
  app.set(agent({ messages: [asked, step, end], contextMarker: step.id }));
  await settle();
  const marker = () => {
    expect(screen.getAllByTestId('context-marker')).toHaveLength(1);
    return screen.getByTestId('context-marker');
  };
  expect(marker().nextElementSibling).toBe(screen.getByTestId('run'));
  fireEvent.click(toggle());
  await settle();
  expect(screen.getAllByTestId('message')[1].contains(marker())).toBe(true);
  fireEvent.click(toggle());
  await settle();
  expect(marker().nextElementSibling).toBe(screen.getByTestId('run'));

  // At the answer: under the line, which is not what was left out, and over its thinking when that shows.
  const thought = answer({ thinking: 'Say so.' });
  app.set(agent({ messages: [asked, step, thought], contextMarker: thought.id }));
  await settle();
  expect(screen.getAllByTestId('message').at(-1)?.contains(marker())).toBe(true);
  fireEvent.click(toggle());
  await settle();
  expect(marker().nextElementSibling?.contains(screen.getByTestId('message-thinking'))).toBe(true);
});
