import { fireEvent, screen, within } from '@testing-library/react';
import { expect, test } from 'vitest';
import { noSkills, skillEditor, skillRows } from '../../scripts/gallery/settings-fixtures.cjs';
import { parse } from '../../scripts/gallery/markdown.cjs';
import { settle } from './harness';
import { change, choose, fold, hint, openMenuOf, renderSettings, type } from './settings-harness';

const rows = () => screen.getAllByTestId('skill-row');
const row = (name: string) => rows().find((node) => node.dataset.id === name) as HTMLElement;

test('Skills: each line says what the skill is for, and has its switch', async () => {
  const { app } = await renderSettings({ selectedTab: 'skills' });
  expect(rows().map((node) => [node.dataset.id, within(node).queryByRole('switch')?.getAttribute('aria-checked')])).toEqual([
    ['release-notes', 'true'],
    ['code-review', 'false'],
    ['Broken Skill', undefined],
  ]);
  expect(within(row('code-review')).getByTestId('fold-detail').textContent).toMatch(/^Review a diff for correctness/);
  // The switch says which are on. Only one that cannot be used has a mark, and says why on its line.
  expect(rows().map((node) => node.querySelector('[data-mark]')?.getAttribute('data-mark'))).toEqual([
    undefined,
    undefined,
    'failed',
  ]);
  const broken = row('Broken Skill');
  expect(within(broken).getByTestId('fold-detail').textContent).toMatch(/^Not validThe name in SKILL\.md .* is not the folder's name/);
  expect(within(broken).getByText('Not valid').className).toContain('text-destructive');

  fireEvent.click(within(row('code-review')).getByRole('switch', { name: 'Use code-review' }));
  await fold(row('code-review'));
  // A second click on the open one closes it.
  await fold(row('release-notes'));
  expect(app.calls).toEqual([
    { command: 'settings.skills.setOn', args: { name: 'code-review', on: true } },
    { command: 'settings.skills.select', args: { name: 'code-review' } },
    { command: 'settings.skills.select', args: {} },
  ]);

  // What can be done to one is inside it, and on a right-click of its line.
  fireEvent.contextMenu(row('code-review'));
  await settle();
  expect(within(screen.getByRole('menu')).getAllByRole('menuitem').map((item) => item.textContent)).toEqual([
    'Edit…',
    'Show in Finder',
    'Remove…',
  ]);
  fireEvent.click(within(screen.getByRole('menu')).getByRole('menuitem', { name: 'Remove…' }));
  await settle();
  for (const item of ['Edit…', 'Show in Finder']) {
    fireEvent.contextMenu(row('Broken Skill'));
    await settle();
    fireEvent.click(within(screen.getByRole('menu')).getByRole('menuitem', { name: item }));
    await settle();
  }
  expect(app.calls.slice(3)).toEqual([
    { command: 'settings.skills.remove', args: { name: 'code-review' } },
    { command: 'settings.skills.edit', args: { name: 'Broken Skill' } },
    { command: 'settings.skills.reveal', args: { name: 'Broken Skill' } },
  ]);
});

test('Skills: the ways to add one, and the folder they are kept in', async () => {
  const { app } = await renderSettings({ selectedTab: 'skills' });
  expect(screen.queryByTestId('skills-setup')).toBeNull();
  expect(screen.getByTestId('skills-status').textContent).toBe('Added the skill "release-notes", with 1 other file.');
  const add = () => screen.getByRole('button', { name: 'Add' });
  const folder = () => screen.getByRole('button', { name: 'The skills folder' });
  for (const name of [/^New Skill…/, /^Paste/, /^Add from Folder…/]) await choose(add(), name);
  // Where the folder is heads the menu of what is done with it.
  await openMenuOf(folder());
  expect(screen.getByTestId('list-path').textContent).toBe('~/Library/Application Support/LocalAgent Electron/skills/');
  fireEvent.keyDown(screen.getByRole('menu'), { key: 'Escape' });
  await settle();
  for (const name of ['Show Skills Folder in Finder', 'Copy Path']) await choose(folder(), name);
  expect(app.calls).toEqual([
    { command: 'settings.skills.new', args: {} },
    { command: 'settings.skills.paste', args: {} },
    { command: 'settings.skills.addFolder', args: {} },
    { command: 'settings.skills.reveal', args: {} },
    { command: 'settings.skills.copyFolderPath', args: {} },
  ]);
  expect(screen.getByTestId('skills-cost').textContent).toMatch(/^About 612 tokens in every prompt/);
  // While the folder panel is up, it cannot be asked for again.
  await change(app, { choosing: 'skillFolder' });
  expect((await openMenuOf(add()))[2].getAttribute('aria-disabled')).toBe('true');
  fireEvent.keyDown(screen.getByRole('menu'), { key: 'Escape' });
  await settle();

  // With none, the page says what a skill is, and the ways in are buttons.
  await change(app, { choosing: undefined, skills: { ...noSkills, costNote: undefined } });
  const empty = screen.getByTestId('skills-setup');
  expect(empty.textContent).toContain('No skills yet.');
  expect(empty.textContent).toContain('A skill is instructions for one kind of task');
  expect(within(empty).getAllByRole('button').map((button) => button.textContent)).toEqual([
    'New Skill…',
    'Paste from Clipboard',
    'Add from Folder…',
  ]);
  const list = screen.getByTestId('skills-list').textContent;
  expect(list).toContain('A skill is a folder with a SKILL.md file:');
  expect(list).toContain('Or ask the agent, in a chat with a working folder:');
  expect(screen.queryByRole('button', { name: 'Add' })).toBeNull();
  expect((await openMenuOf(folder())).map((item) => item.textContent)).toEqual(['Show Skills Folder in Finder', 'Copy Path']);
  expect(screen.queryByTestId('skills-status')).toBeNull();
  expect(screen.queryByTestId('skills-cost')).toBeNull();
  expect(screen.queryByTestId('skill-detail')).toBeNull();
});

test('Skills: the selected skill is drawn as the chat draws Markdown, with nothing in it to press', async () => {
  const { app, container } = await renderSettings({ selectedTab: 'skills' });
  const detail = within(row('release-notes')).getByTestId('skill-detail');
  // What it is for is said once, inside: its line does not repeat it.
  expect(screen.getByTestId('skill-description').textContent).toBe('Write release notes from the commits since the last tag.');
  expect(within(row('release-notes')).getByTestId('fold-detail').textContent).toBe('');
  expect(within(detail).getByRole('region', { name: 'SKILL.md' })).toBeTruthy();
  const markdown = within(detail).getByTestId('skill-markdown');
  expect(markdown.querySelector('h1')?.textContent).toBe('Release notes');
  expect(markdown.querySelector('strong')?.textContent).toBe('what a reader can now do');
  expect(markdown.querySelectorAll('li')).toHaveLength(3);
  expect(markdown.querySelectorAll('tbody tr')).toHaveLength(2);
  expect(markdown.querySelector('blockquote')).not.toBeNull();
  expect(within(markdown).getByTestId('code-source').textContent).toContain('git describe --tags');
  // A link is its words: this window has no command that opens one.
  expect(markdown.textContent).toContain('See the style guide for the wording');
  expect(within(markdown).queryByRole('link')).toBeNull();
  expect(container.querySelector('a')).toBeNull();
  expect(within(detail).getByTestId('skill-files').textContent).toBe('templates/notes.md\nscripts/commits.sh');
  fireEvent.click(within(detail).getByRole('button', { name: 'Show in Finder' }));
  fireEvent.click(within(detail).getByRole('button', { name: 'Edit…' }));
  fireEvent.click(within(detail).getByRole('button', { name: 'Remove…' }));
  await settle();
  expect(app.calls).toEqual([
    { command: 'settings.skills.reveal', args: { name: 'release-notes' } },
    { command: 'settings.skills.edit', args: { name: 'release-notes' } },
    { command: 'settings.skills.remove', args: { name: 'release-notes' } },
  ]);

  // A folder that is not a skill shows its file as it is.
  await change(app, {
    skills: {
      rows: skillRows.map((item) => ({ ...item, selected: item.name === 'Broken Skill' })),
      selected: { name: 'Broken Skill', usable: false, text: '---\nname: broken\n---\n\n<b>Do it.</b>\n' },
    },
  });
  expect(screen.queryByTestId('skill-markdown')).toBeNull();
  expect(within(row('Broken Skill')).getByTestId('skill-problem').textContent).toContain("is not the folder's name");
  expect(screen.getByTestId('skill-text').textContent).toBe('---\nname: broken\n---\n\n<b>Do it.</b>\n');
  expect(screen.getByTestId('skill-detail').querySelector('b')).toBeNull();
  expect(screen.queryByTestId('skill-files')).toBeNull();
});

test('a skill’s HTML is only ever code, its text only text, and its links say where they go', async () => {
  const fence = String.fromCharCode(96).repeat(3);
  const hostile = [
    '<img src=x onerror="window.pwned = true"> and <script>window.pwned = true</script>',
    fence + 'html\n<h3 onclick="x()">A page</h3>\n' + fence,
    '> [a link](https://example.org/a) in a quote',
    '- [another](https://example.org/b)',
    '| [third](https://example.org/c) |\n| --- |\n| [fourth](https://example.org/d) |',
  ].join('\n\n');
  const blocks = parse(hostile, false);
  const given = JSON.stringify(blocks);
  expect(given).toContain('"link"');
  expect(blocks.some((block) => block.kind === 'code' && block.html)).toBe(true);

  const { app } = await renderSettings({
    selectedTab: 'skills',
    skills: { selected: { name: 'release-notes', usable: true, blocks } },
  });
  // What was given is not changed: the snapshot is the app's.
  expect(JSON.stringify(blocks)).toBe(given);
  const markdown = screen.getByTestId('skill-markdown');
  expect(markdown.querySelector('img, script, h3, iframe, a')).toBeNull();
  expect(markdown.textContent).toContain('<img src=x onerror=');
  expect(within(markdown).getByTestId('code-source').textContent).toBe('<h3 onclick="x()">A page</h3>');
  // No Page view: a skill's file has none, and Settings has no choice to offer.
  expect(within(markdown).queryByTestId('page-slot')).toBeNull();
  expect(within(markdown).queryByTestId('html-mode-page')).toBeNull();
  expect((window as { pwned?: boolean }).pwned).toBeUndefined();

  // A link is not something to press here: opening one is asked from a chat. It is drawn
  // as its words, marked, and says where it goes.
  expect(within(markdown).queryByRole('link')).toBeNull();
  const links = [...markdown.querySelectorAll<HTMLElement>('[data-link]')];
  expect(links.map((link) => [link.textContent, link.dataset.link])).toEqual([
    ['a link', 'https://example.org/a'],
    ['another', 'https://example.org/b'],
    ['third', 'https://example.org/c'],
    ['fourth', 'https://example.org/d'],
  ]);
  expect(await hint(links[0])).toBe('https://example.org/aLinks open from a chat.');

  // The code is copied by the main process, as a chat's is: the window asks it by its own name.
  fireEvent.click(within(markdown).getByRole('button', { name: 'Copy code' }));
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.copyText', args: { text: '<h3 onclick="x()">A page</h3>' } }]);
});

test('Skills: the editor holds the whole file; ⌘Return saves and Return is a new line', async () => {
  const { app } = await renderSettings({ selectedTab: 'skills' });
  expect(screen.queryByRole('dialog')).toBeNull();
  await change(app, { skills: { editor: skillEditor } });
  const sheet = screen.getByRole('dialog', { name: 'Edit release-notes' });
  expect(sheet.textContent).toContain(
    'A skill is one Markdown file. Between the two lines of three hyphens it gives its name (lowercase letters, digits and hyphens) and a description that says when to use it. The instructions follow.'
  );
  const field = within(sheet).getByRole('textbox', { name: 'SKILL.md' }) as HTMLTextAreaElement;
  expect(field.value).toBe(skillEditor.text);
  expect(within(sheet).queryByTestId('skill-editor-error')).toBeNull();
  type(field, '---\nname: release-notes\n---\n');
  fireEvent.keyDown(field, { key: 'Enter' });
  await settle();
  expect(app.calls).toEqual([
    { command: 'settings.skills.editor.setText', args: { text: '---\nname: release-notes\n---\n' } },
  ]);
  fireEvent.keyDown(field, { key: 'Enter', metaKey: true });
  fireEvent.click(within(sheet).getByRole('button', { name: /^Save/ }));
  await settle();
  expect(app.names().slice(1)).toEqual(['settings.skills.editor.save', 'settings.skills.editor.save']);

  // It could not be saved: the sheet stays, with the reason, and what was typed.
  await change(app, { skills: { editor: { ...skillEditor, error: 'The description is missing.' } } });
  expect(within(sheet).getByTestId('skill-editor-error').textContent).toBe('The description is missing.');
  expect(field.value).toBe('---\nname: release-notes\n---\n');
  fireEvent.pointerDown(document.body);
  fireEvent.keyDown(sheet, { key: 'Escape' });
  fireEvent.click(within(sheet).getByRole('button', { name: 'Cancel' }));
  await settle();
  expect(app.names().slice(3)).toEqual(['settings.skills.editor.cancel', 'settings.skills.editor.cancel']);

  // Another opening is another editor: none of the last one's text, though the field had the keyboard.
  await change(app, {
    skills: { editor: { id: 'ANOTHER-OPENING', title: 'New Skill', text: '---\nname: \ndescription: \n---\n' } },
  });
  const fresh = screen.getByRole('dialog', { name: 'New Skill' });
  expect((within(fresh).getByRole('textbox', { name: 'SKILL.md' }) as HTMLTextAreaElement).value).toBe(
    '---\nname: \ndescription: \n---\n'
  );
});

test('Skills: replacing and removing a skill are asked about first', async () => {
  const { app } = await renderSettings({ selectedTab: 'skills' });
  await change(app, {
    skills: { replacement: { name: 'release-notes', message: 'A skill named "release-notes" is there already.' } },
  });
  let dialog = screen.getByRole('alertdialog');
  expect(within(dialog).getByRole('heading').textContent).toBe('Replace the skill?');
  expect(dialog.textContent).toContain('A skill named "release-notes" is there already.');
  fireEvent.keyDown(dialog, { key: 'Escape' });
  fireEvent.click(within(dialog).getByRole('button', { name: 'Replace Skill' }));
  await settle();
  expect(app.names()).toEqual(['settings.skills.cancelReplacement', 'settings.skills.confirmReplacement']);

  await change(app, { skills: { replacement: undefined, removal: { name: 'code-review' } } });
  dialog = screen.getAllByRole('alertdialog').find((node) => node.dataset.testid === 'skill-removal') as HTMLElement;
  expect(within(dialog).getByRole('heading').textContent).toBe('Remove the skill?');
  expect(dialog.textContent).toContain(
    'The folder of "code-review" and everything in it is removed. This cannot be undone.'
  );
  fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
  fireEvent.click(within(dialog).getByRole('button', { name: 'Remove Skill' }));
  await settle();
  expect(app.names().slice(2)).toEqual(['settings.skills.cancelRemoval', 'settings.skills.confirmRemoval']);
});

test('Skills: whether the agent may save skills is a switch of its own', async () => {
  const { app } = await renderSettings({ selectedTab: 'skills' });
  const allow = screen.getByRole('switch', { name: 'Let the agent add and remove skills' });
  expect(allow.getAttribute('aria-checked')).toBe('true');
  expect(screen.getByTestId('skills').textContent).toContain(
    'Offers the model the save_skill and remove_skill tools in saved agent chats.'
  );
  fireEvent.click(allow);
  await settle();
  expect(app.calls).toEqual([{ command: 'settings.skills.setAgentSaves', args: { on: false } }]);
});
