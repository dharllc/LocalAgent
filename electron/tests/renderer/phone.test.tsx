import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { expect, test, vi } from 'vitest';
import { Phone } from '../../phone/phone';
import { AccessError, merge, type Chat, type Client, type Library, type Message } from '../../phone/state';

const library: Library = {
  groups: [{ title: 'Today', chats: [{ id: 'a', type: 'agent', title: 'Trail filters' }] }],
  models: [{ id: 'model', name: 'Model', tools: true, selected: true }],
  folder: '/project',
  tasks: [{ id: 'daily', type: 'agent', name: 'Daily' }],
};
const row: Message = {
  id: 'r',
  role: 'assistant',
  text: '<script>bad()</script>',
  status: 'complete',
  calls: [],
  attachments: 0,
};
const chat: Chat = {
  id: 'a',
  title: 'Trail filters',
  type: 'agent',
  model: 'Model',
  busy: false,
  epoch: 'one',
  messages: [row],
};
function client(): Client {
  return {
    list: vi.fn(async () => library),
    pair: vi.fn(async () => {}),
    read: vi.fn(async () => chat),
    act: vi.fn(async () => ({ id: 'a' })),
  };
}
const click = async (name: string) => fireEvent.click(await screen.findByTestId('phone-' + name));
const input = (name: string, value: string) =>
  fireEvent.change(screen.getByTestId('phone-' + name), { target: { value } });

test('pairing gates the library and revoking access removes chat contents', async () => {
  const api = client();
  vi.mocked(api.list).mockRejectedValueOnce(new AccessError());
  render(<Phone client={api} />);
  await screen.findByTestId('phone-pair');
  input('code', '01234567');
  await click('connect');
  await click('chat');
  expect(api.pair).toHaveBeenCalledWith('01234567');
  await screen.findByText(row.text);
  expect(document.querySelector('article script')).toBeNull();
  vi.mocked(api.act).mockRejectedValueOnce(new AccessError());
  input('message', 'Hello');
  await click('send');
  expect(api.act).toHaveBeenCalledWith({ action: 'reply', id: 'a', after: 'r', text: 'Hello' });
  await screen.findByTestId('phone-pair');
  expect(screen.queryByText(row.text)).toBeNull();
});

test('a new agent uses the Mac selection and a failed write is never retried on reconnect', async () => {
  const api = client();
  vi.mocked(api.act).mockRejectedValueOnce(new Error());
  render(<Phone client={api} />);
  await click('new');
  await click('agent');
  input('message', 'Check tests');
  await click('send');
  await screen.findByRole('alert');
  fireEvent(window, new Event('online'));
  expect(api.act).toHaveBeenCalledExactlyOnceWith({
    action: 'new',
    type: 'agent',
    model: 'model',
    folder: '/project',
    text: 'Check tests',
  });
  expect((screen.getByTestId('phone-message') as HTMLTextAreaElement).value).toBe('Check tests');
});

test('a failed read leaves the focused draft editable and blocks sending until the next read', async () => {
  const api = client();
  render(<Phone client={api} />);
  await click('chat');
  const field = (await screen.findByTestId('phone-message')) as HTMLTextAreaElement;
  const send = screen.getByTestId('phone-send') as HTMLButtonElement;
  field.focus();
  input('message', 'Still');
  vi.mocked(api.read).mockRejectedValueOnce(new Error());
  fireEvent(window, new Event('online'));
  await screen.findByText(/Reconnecting/);
  expect(field.disabled).toBe(false);
  expect(document.activeElement).toBe(field);
  expect(send.disabled).toBe(true);
  input('message', 'Still typing');
  fireEvent(window, new Event('online'));
  await waitFor(() => expect(send.disabled).toBe(false));
  expect(document.activeElement).toBe(field);
  expect(field.value).toBe('Still typing');
  expect(api.act).not.toHaveBeenCalled();
});

test('run requires confirmation and opens the saved run', async () => {
  const api = client();
  render(<Phone client={api} />);
  await click('tasks');
  await click('run');
  expect(api.act).not.toHaveBeenCalled();
  await click('confirm-confirm');
  expect(api.act).toHaveBeenCalledWith({ action: 'run', task: 'daily' });
  await screen.findByText(row.text);
});

test('the complete prompt is shown, bound to the specific call with no persistent approval', async () => {
  const api = client();
  const call = {
    id: 'call',
    name: 'run_command',
    target: '/project',
    status: 'waiting',
    permission: {
      title: 'Run?',
      subject: '/project',
      summary: '30 s',
      kind: 'command' as const,
      detail: 'swift test',
      denyLabel: 'Deny',
      allowOnceLabel: 'Allow Once',
    },
  };
  vi.mocked(api.read).mockResolvedValueOnce({
    ...chat,
    busy: true,
    turn: 'turn',
    messages: [{ ...row, calls: [call] }],
  });
  render(<Phone client={api} />);
  await click('chat');
  await screen.findByText('swift test');
  expect(screen.queryByText(/always allow/i)).toBeNull();
  await click('allow');
  expect(api.act).toHaveBeenCalledExactlyOnceWith({
    action: 'answer',
    id: 'a',
    row: 'call',
    decision: 'allowOnce',
  });
  await waitFor(() => expect(screen.queryByTestId('phone-prompt')).toBeNull());
});

test('transcript revisions only apply to the right chat and connection', () => {
  const { messages, ...rest } = chat;
  const next = { ...rest, patch: { rows: [{ ...row, text: 'after' }] } };
  expect(merge(chat, next)?.messages[0].text).toBe('after');
  expect(merge(chat, { unchanged: true })).toBe(chat);
  expect(merge(chat, { ...next, epoch: 'two' })).toBeUndefined();
  expect(merge(chat, { ...next, id: 'b' })).toBeUndefined();
  expect(merge(chat, { ...rest, patch: { order: ['missing'], rows: [] } })).toBeUndefined();
  expect(merge(chat, { ...rest, patch: { rows: [] } })?.messages).toBe(messages);
});

test('reconnecting brings in-app alerts for permission requests in another saved chat', async () => {
  const api = client();
  vi.mocked(api.list)
    .mockResolvedValueOnce({ ...library, activity: { running: ['a'], waiting: [] } })
    .mockResolvedValueOnce({ ...library, activity: { running: ['a'], waiting: ['a'] } });
  render(<Phone client={api} />);
  await screen.findByTestId('phone-home');
  fireEvent(window, new Event('online'));
  await screen.findByText('Permission needed');
  await click('view-alert');
  await screen.findByText(row.text);
});
