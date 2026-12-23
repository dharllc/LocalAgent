import { expect, test } from 'vitest';
import { createOverlayLayout, visiblePage } from '@/surfaces/chat/layout';
import { codeSource, htmlDisplay, shareBlocks } from '@/surfaces/chat/markdown';
import {
  clickableURL,
  imageSource,
  mergeSnapshot,
  modelMatches,
  pendingPermission,
  shareStructure,
} from '@/surfaces/chat/state';
import type { Block, Message, Snapshot, SnapshotReply } from '@/surfaces/chat/types';
import { assistant, call, chat, permission, user } from '../../scripts/gallery/fixtures.cjs';

const row = (id: string, text: string) => ({ id, text }) as Message;
const snapshot = (value: object) => value as Snapshot;
const reply = (value: object) => value as SnapshotReply;

test('a streamed row replaces only itself; edit, reorder, and chat switches produce the right transcript', () => {
  const question = row('u', 'Question');
  const initial = snapshot({ chatID: 'a', messages: [question, row('a1', '')], transcriptRevision: 1 });
  const answer = row('a1', 'One token');
  const next = mergeSnapshot(initial, reply({ chatID: 'a', transcriptRevision: 2, messagePatch: { rows: [answer] } }));
  expect(next?.messages).toEqual([question, answer]);
  expect(next?.messages[0]).toBe(question);
  const last = row('q', 'Another question');
  const edited = mergeSnapshot(next ?? undefined, reply({ chatID: 'a', messagePatch: { rows: [last], order: ['q'] } }));
  expect(edited?.messages).toEqual([last]);
  expect(mergeSnapshot(edited ?? undefined, reply({ chatID: 'a', messagePatch: { rows: [] } }))?.messages).toBe(
    edited?.messages
  );
  expect(mergeSnapshot(edited ?? undefined, reply({ chatID: 'b', messagePatch: { rows: [] } }))).toBeNull();
  expect(
    mergeSnapshot(edited ?? undefined, reply({ chatID: 'a', messagePatch: { rows: [], order: ['missing'] } }))
  ).toBeNull();
  const full = reply({ chatID: 'b', messages: [] });
  expect(mergeSnapshot(edited ?? undefined, full)).toBe(full);
});

test('parts of a snapshot that did not change keep their identity', () => {
  const question = user('Question');
  const before = chat({ messages: [question, assistant('One')] });
  // A full snapshot parsed again: equal everywhere but one row and one flag.
  const again = structuredClone(before);
  again.busy = true;
  again.messages[1].text = 'One token more';
  const shared = shareStructure(before, again);
  expect(shared.busy).toBe(true);
  expect(shared.groups).toBe(before.groups);
  expect(shared.models).toBe(before.models);
  expect(shared.context).toBe(before.context);
  expect(shared.messages).not.toBe(before.messages);
  expect(shared.messages[0]).toBe(question);
  expect(shared.messages[1]).toBe(again.messages[1]);
  // Nothing changed at all: the same list, so the transcript is not drawn again.
  expect(shareStructure(before, structuredClone(before)).messages).toBe(before.messages);
  // Another chat shares nothing, even where it happens to be equal.
  const other = structuredClone(before);
  other.chatID = 'another';
  expect(shareStructure(before, other).groups).toBe(other.groups);
});

test('the model picker finds repository terms in any order', () => {
  const model = { name: 'Model Mini', repoID: 'Local-Community/Example-7B-4bit' };
  expect(modelMatches(model, ' 4BIT   example ')).toBe(true);
  expect(modelMatches(model, '')).toBe(true);
  expect(modelMatches(model, 'mini 4bit')).toBe(true);
  expect(modelMatches(model, '8bit')).toBe(false);
  expect(modelMatches({ name: 'Named Only' }, 'named')).toBe(true);
});

test('the pending permission is the first call that has a prompt', () => {
  const waiting = call('edit_file', 'a.swift', 'Needs permission', {
    permission: permission('diff', { title: 'Change this file?', subject: 'a.swift' }),
  });
  expect(pendingPermission(chat({ messages: [user('Go'), assistant('', { calls: [call('read_file', 'a', 'Done'), waiting] })] }))).toBe(
    waiting.id
  );
  expect(pendingPermission(chat({ messages: [user('Go'), assistant('Done')] }))).toBeUndefined();
});

test('local Markdown projections preserve code and choose the appropriate HTML mode', () => {
  expect(codeSource([[{ text: 'let ' }, { text: 's' }], [{ text: 'next line' }]])).toBe('let s\nnext line');
  expect(htmlDisplay({ html: true, open: true, waitForEnd: false }, null, true)).toBe('text');
  expect(htmlDisplay({ html: true, open: false, waitForEnd: false }, null, true)).toBe('page');
  expect(htmlDisplay({ html: true, open: false, waitForEnd: true }, 'text', true)).toBe('code');
  expect(htmlDisplay({ html: true, open: false, waitForEnd: false }, null, false)).toBe('code');
  expect(htmlDisplay({ html: true, open: false, waitForEnd: false }, 'page', false)).toBe('page');
  expect(htmlDisplay({ html: false, open: false, waitForEnd: false }, 'page', true)).toBe('code');
});

test('a longer parse of the same reply keeps the blocks that are already drawn', () => {
  const first: Block[] = [
    { kind: 'paragraph', runs: [{ text: 'One', traits: 0 }] },
    { kind: 'paragraph', runs: [{ text: 'Tw', traits: 0 }] },
  ];
  const second: Block[] = [structuredClone(first[0]), { kind: 'paragraph', runs: [{ text: 'Two', traits: 0 }] }, { kind: 'rule' }];
  const shared = shareBlocks(first, second);
  expect(shared[0]).toBe(first[0]);
  expect(shared[1]).toBe(second[1]);
  expect(shared).toHaveLength(3);
  expect(shareBlocks(null, second)).toBe(second);
});

test('external links are never navigated; previews accept only in-memory raster images', () => {
  expect(clickableURL('https://example.org/docs')).toBe('https://example.org/docs');
  expect(clickableURL('mailto:person@example.org')).toBe('mailto:person@example.org');
  for (const value of ['javascript:alert(1)', 'file:///private', 'data:text/html,x', 'localagent://app', '//example.org', undefined])
    expect(clickableURL(value)).toBeNull();
  expect(imageSource('data:image/png;base64,YQ==')).toBe('data:image/png;base64,YQ==');
  expect(imageSource('data:image/svg+xml;base64,YQ==')).toBeNull();
  expect(imageSource('https://example.org/track.png')).toBeNull();
  expect(imageSource(undefined)).toBeNull();
});

test('native HTML previews are clipped at the toolbar and composer', () => {
  const viewport = { top: 60, bottom: 400, left: 100, right: 800 };
  const rect = { left: 120, right: 360, width: 240, top: -200, bottom: 600, height: 800 };
  expect(visiblePage(rect, viewport)).toEqual({ x: 120, y: -200, width: 240, height: 800, clipY: 60, clipHeight: 340 });
  expect(visiblePage({ ...rect, top: 401 }, viewport)).toBeNull();
  expect(visiblePage({ ...rect, right: 80 }, viewport)).toBeNull();
});

test('a page keeps the height the app measured, within limits, until another chat is shown', () => {
  const layout = createOverlayLayout({ request: async () => ({}), obscured: () => false, followResize: () => {} });
  let notified = 0;
  layout.subscribe(() => notified++);
  expect(layout.height('page')).toBe(240);
  layout.result('page', 300, false);
  expect(layout.height('page')).toBe(240); // no slot by that name is on the page
  const remove = layout.register('page', '<p>Hi</p>');
  layout.result('page', 517, false);
  expect(layout.height('page')).toBe(517);
  layout.result('page', 99999, false);
  expect(layout.height('page')).toBe(12000);
  layout.result('page', 1, true);
  expect(layout.height('page')).toBe(52);
  expect(layout.failed('page')).toBe(true);
  expect(notified).toBeGreaterThanOrEqual(3);
  remove();
  expect(layout.failed('page')).toBe(false);
  layout.reset();
  expect(layout.height('page')).toBe(240);
});
