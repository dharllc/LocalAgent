'use strict';
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { copyFileSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } = require('node:fs');
const { resolve } = require('node:path');
const test = require('node:test');

function fixture(t) {
  const cwd = mkdtempSync(resolve(__dirname, '.release-'));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const run = (program, ...args) =>
    execFileSync(program, args, { cwd, encoding: 'utf8', stdio: 'pipe' }).trim();
  const git = (...args) => run('git', ...args);
  const release = (...args) => run(process.execPath, 'scripts/release.mjs', ...args);
  const write = (path, text) => writeFileSync(resolve(cwd, path), text);
  const note = (name) => write('release-notes/' + name + '.md', 'Title\n\nThe change is visible.');
  const commit = (message) => {
    git('add', '.');
    git('commit', '-qm', message);
    return git('rev-parse', 'HEAD');
  };
  git('init', '-q', '-b', 'main');
  git('config', 'user.name', 'Test');
  git('config', 'user.email', 'test@example.invalid');
  git('config', 'commit.gpgsign', 'false');
  git('config', 'core.hooksPath', '/dev/null');
  mkdirSync(resolve(cwd, 'scripts'));
  mkdirSync(resolve(cwd, 'release-notes'));
  copyFileSync(resolve(__dirname, '../../scripts/release.mjs'), resolve(cwd, 'scripts/release.mjs'));
  write('VERSION', '2.9.9\n');
  write('CHANGELOG.md', '# Changelog\n\n## v2.9.9\n\n- Legacy release.\n');
  const base = commit('Before release notes');
  return { git, release, write, note, commit, base };
}

test('replays every merge in order without consulting tags', (t) => {
  const { git, release, note, commit, base } = fixture(t);
  note('z-last.patch');
  assert.match(release('check', base), /2\.9\.10/);
  commit('One (#9)');
  git('checkout', '-qb', 'feature');
  note('first.minor');
  commit('A new feature');
  git('checkout', '-q', 'main');
  git('merge', '--no-ff', '-qm', 'Merge pull request #8 from branch', 'feature');
  note('third.major');
  commit('Breaking change');
  assert.match(release('check', base, 'push'), /3\.0\.0/);
  git('tag', 'local-agent-v3.0.0', base);
  assert.equal(release(), '3.0.0');
  const bundle = JSON.parse(release('bundle'));
  assert.equal(bundle.version, release());
  assert.equal(bundle.version, '3.0.0');
  assert.deepEqual(bundle.changelog.match(/^## v.*$/gm), [
    '## v3.0.0',
    '## v2.10.0',
    '## v2.9.10',
    '## v2.9.9',
  ]);
  assert.match(bundle.changelog, /- Title The change is visible\./);
  assert.match(bundle.changelog, /- Legacy release\./);
  assert.equal(git('rev-parse', 'local-agent-v3.0.0'), base);
});

test('launch starts a fresh 1.0.0 after earlier releases, even when a branch predates it', (t) => {
  const { git, release, write, note, commit } = fixture(t);
  write('VERSION', '0.9.0\n');
  write('CHANGELOG.md', '# Changelog\n\n## v0.9.0\n\n- Archived instructions.\n');
  note('first-public-release.major');
  const old = commit('Previous launch');
  git('tag', 'local-agent-v1.0.0', old);
  git('checkout', '-qb', 'earlier');
  note('follow-up.patch');
  commit('Work in progress');
  git('checkout', '-q', 'main');
  note('update.minor');
  const previous = commit('Update');
  assert.equal(release(), '1.1.0');
  write('release-notes/public-launch.patch.md', 'New public release.');
  assert.match(release('check', previous), /1\.0\.0/);
  const launch = release('bundle');
  commit('Launch');
  assert.equal(release('bundle'), launch);
  assert.deepEqual(JSON.parse(launch), {
    version: '1.0.0',
    changelog: '# Changelog\n\n## v1.0.0\n\n- New public release.\n',
  });
  git('merge', '--no-ff', '-qm', 'Follow-up', 'earlier');
  const bundle = JSON.parse(release('bundle'));
  assert.equal(bundle.version, '1.0.1');
  assert.deepEqual(bundle.changelog.match(/^## v.*$/gm), ['## v1.0.1', '## v1.0.0']);
  assert.equal(git('rev-parse', 'local-agent-v1.0.0'), old);
});

test('requires a single new note, rejecting malformed notes, edits and manual versions', (t) => {
  const { write, release, note, commit, base } = fixture(t);
  assert.throws(() => release('check', base), /exactly one/);
  note('bad.patch');
  write('release-notes/bad.patch.md', '  ');
  assert.throws(() => release('check', base), /Expected plain text/);
  note('bad.patch');
  const merged = commit('First release');
  note('next.minor');
  assert.throws(() => release('check', base), /exactly one/);
  write('release-notes/bad.patch.md', 'Changed');
  assert.throws(() => release('check', merged), /immutable/);
  note('bad.patch');
  write('VERSION', '2.10.0\n');
  assert.throws(() => release('check', merged), /unchanged/);
});
