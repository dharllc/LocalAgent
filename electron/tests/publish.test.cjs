'use strict';
const assert = require('node:assert/strict');
const { execFileSync, spawnSync } = require('node:child_process');
const { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { join, resolve } = require('node:path');
const test = require('node:test');

const home = '/Users/someone-private';

// A small repository with this one's release scripts, and an empty public one beside it.
function fixture(t) {
  const folder = mkdtempSync(join(tmpdir(), 'localagent-publish-'));
  t.after(() => rmSync(folder, { recursive: true, force: true }));
  const env = {
    ...process.env, HOME: home, GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_SYSTEM: '/dev/null',
    GIT_CEILING_DIRECTORIES: tmpdir(),
  };
  for (const key of ['GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL'])
    delete env[key];
  const repository = (name) => {
    const cwd = join(folder, name);
    mkdirSync(cwd);
    const git = (...args) => execFileSync('git', args, { cwd, env, encoding: 'utf8', stdio: 'pipe' }).trim();
    git('init', '-q', '-b', 'main');
    git('config', 'user.name', 'Test');
    git('config', 'user.email', name + '@example.invalid');
    const write = (path, text) => {
      mkdirSync(resolve(cwd, path, '..'), { recursive: true });
      writeFileSync(resolve(cwd, path), text);
    };
    return { cwd, git, write, read: (path) => readFileSync(resolve(cwd, path), 'utf8') };
  };
  const source = repository('source');
  const target = repository('public');
  target.git('config', 'user.name', 'public');
  target.git('config', 'user.email', '123+public@users.noreply.github.com');
  for (const name of ['release.mjs', 'version.sh', 'publish.sh', 'build-stamp.sh'])
    cpSync(resolve(__dirname, '../../scripts', name), join(source.cwd, 'scripts', name));
  cpSync(resolve(__dirname, '../../.gitattributes'), join(source.cwd, '.gitattributes'));
  source.write('VERSION', '1.0.0\n');
  source.write('CHANGELOG.md', '# Changelog\n\n## v1.0.0\n\n- The first version.\n');
  source.write('.gitignore', '*.weights\nbuild/\n');
  source.write('.github/workflows/release.yml', 'name: Release\n');
  source.write('old.txt', 'Removed later.\n');
  const merge = (message) => {
    source.git('add', '-A');
    source.git('commit', '-qm', message);
    source.git('update-ref', 'refs/remotes/origin/main', 'HEAD');
  };
  const publish = (to = target.cwd, overrides = {}) =>
    spawnSync('bash', ['scripts/publish.sh', to], { cwd: source.cwd, env: { ...env, ...overrides }, encoding: 'utf8' });
  const refuses = (pattern, to) => {
    const result = publish(to);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, pattern);
    assert.equal(target.git('status', '--porcelain'), '');
    assert.equal(target.git('for-each-ref'), '');
  };
  const run = (cwd, script, ...args) =>
    execFileSync(join(cwd, 'scripts', script), args, { cwd, env, encoding: 'utf8', stdio: 'pipe' }).trim();
  return { folder, source, target, merge, publish, refuses, run };
}

test('a release becomes one commit that builds without history', (t) => {
  const { folder, source, target, merge, publish, run } = fixture(t);
  source.write('docs/maintainers/storage.md', 'Internal notes.');
  source.write('docs/spec/privacy-and-storage.md', 'What is saved.');
  merge('A private message');
  source.write('release-notes/first.minor.md', 'Something new.\n');
  source.write('small.weights', 'A fixture that is tracked although it is ignored.\n');
  source.git('add', '-f', 'small.weights');
  merge('Another private message');
  target.write('build/leftover.txt', 'What a build left in the clone.\n');
  target.write('.git/info/exclude', 'build/\n');

  const first = publish();
  assert.equal(first.status, 0, first.stderr);
  assert.match(first.stdout, /Committed LocalAgent 1\.1\.0 .*public@users\.noreply\.github\.com/);
  assert.equal(target.git('log', '-1', '--format=%an %ae %cn %ce'),
    'public 123+public@users.noreply.github.com public 123+public@users.noreply.github.com');
  assert.equal(target.git('log', '--format=%s'), 'LocalAgent 1.1.0');
  assert.equal(target.git('tag'), 'v1.1.0');
  assert.deepEqual(target.git('ls-files').split('\n'), [
    '.gitattributes', '.gitignore', 'CHANGELOG.md', 'VERSION', 'docs/spec/privacy-and-storage.md', 'old.txt',
    'scripts/build-stamp.sh', 'scripts/publish.sh', 'scripts/release.mjs', 'scripts/version.sh', 'small.weights',
  ]);
  assert.equal(target.read('VERSION'), '1.1.0\n');
  assert.match(target.read('CHANGELOG.md'), /## v1\.1\.0\n\n- Something new\.\n\n## v1\.0\.0/);
  assert.match(publish().stderr, /already published/);

  // The version and the stamp of a clone, a shallow clone and an archive with no git at all.
  assert.equal(run(target.cwd, 'version.sh'), '1.1.0');
  assert.throws(() => run(target.cwd, 'version.sh', 'check'), /for maintainers/);
  const shallow = join(folder, 'shallow');
  target.git('clone', '-q', '--depth', '1', 'file://' + target.cwd, shallow);
  assert.equal(run(shallow, 'version.sh'), '1.1.0');
  const archive = join(folder, 'archive');
  cpSync(shallow, archive, { recursive: true });
  rmSync(join(archive, '.git'), { recursive: true });
  assert.equal(JSON.parse(run(archive, 'version.sh', 'bundle')).version, '1.1.0');
  assert.match(run(archive, 'build-stamp.sh', 'label'), /^source archive, /);
  const stamp = run(archive, 'build-stamp.sh', 'hash');
  assert.match(stamp, /^[0-9a-f]{12}$/);
  assert.equal(run(archive, 'build-stamp.sh', 'hash'), stamp);
  writeFileSync(join(archive, 'electron.txt'), 'Not an input.');
  assert.equal(run(archive, 'build-stamp.sh', 'hash'), stamp);
  // The same download inside a different repository's ignored build folder.
  const nested = join(source.cwd, 'build', 'archive');
  cpSync(archive, nested, { recursive: true });
  assert.match(run(nested, 'build-stamp.sh', 'label'), /^source archive, /);
  assert.equal(run(nested, 'build-stamp.sh', 'hash'), stamp);
  source.write('build/archive/electron/main/index.cjs', 'An input.');
  assert.notEqual(run(nested, 'build-stamp.sh', 'hash'), stamp);
  mkdirSync(join(archive, 'electron/main'), { recursive: true });
  writeFileSync(join(archive, 'electron/main/index.cjs'), 'An input.');
  assert.notEqual(run(archive, 'build-stamp.sh', 'hash'), stamp);

  // The next release adds one commit and takes away what is gone.
  source.git('rm', '-q', 'old.txt');
  source.write('release-notes/second.patch.md', 'Something fixed.\n');
  merge('A third private message');
  const second = publish();
  assert.equal(second.status, 0, second.stderr);
  assert.equal(target.git('log', '--format=%s'), 'LocalAgent 1.1.1\nLocalAgent 1.1.0');
  assert.equal(existsSync(join(target.cwd, 'old.txt')), false);
  assert.equal(target.read('build/leftover.txt'), 'What a build left in the clone.\n');
});

test('private commit identities stop publication before replacing any files', (t) => {
  const { target, merge, publish } = fixture(t);
  merge('First');
  target.write('keep.txt', 'Keep this.');
  target.git('add', '.');
  target.git('commit', '-qm', 'Existing');
  const before = target.git('rev-parse', 'HEAD');
  for (const overrides of [
    { GIT_AUTHOR_EMAIL: 'personal@example.invalid' },
    { GIT_COMMITTER_EMAIL: 'personal@example.invalid' },
    { GIT_AUTHOR_NAME: 'Personal Name' },
    { GIT_COMMITTER_NAME: 'someone' },
  ]) {
    const result = publish(target.cwd, overrides);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /GitHub noreply/);
    assert.doesNotMatch(result.stderr, /personal/i);
    assert.equal(target.git('rev-parse', 'HEAD'), before);
    assert.equal(target.git('status', '--porcelain'), '');
  }
});

test('refuses what should not be published, and leaves the public clone alone', (t) => {
  const { folder, source, merge, refuses } = fixture(t);
  merge('First');
  refuses(/Usage/, '');
  refuses(/not a git repository/, folder);
  refuses(/this repository's history/, source.cwd);
  const clone = join(folder, 'clone');
  source.git('clone', '-q', source.cwd, clone);
  refuses(/this repository's history/, clone);

  source.write('draft.txt', 'Not committed.\n');
  refuses(/Commit your changes/);
  source.git('add', '-A');
  source.git('commit', '-qm', 'Not merged');
  refuses(/not on origin\/main/);
  source.write('compiled.bin', '\0' + home + '/project/file.py\0');
  merge('A file that names the home folder');
  refuses(/compiled\.bin/);
  source.write('compiled.bin', 'source@example.invalid');
  merge('A file that names the email address');
  refuses(/compiled\.bin/);
});

test('an empty subdirectory cannot select its enclosing repository for replacement', (t) => {
  const { target, merge, publish } = fixture(t);
  merge('First');
  target.write('keep.txt', 'Unrelated work.');
  target.git('add', 'keep.txt');
  target.git('commit', '-qm', 'Unrelated');
  const before = target.git('rev-parse', 'HEAD');
  const subfolder = join(target.cwd, 'empty');
  mkdirSync(subfolder);
  const result = publish(subfolder);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /root/);
  assert.equal(target.git('rev-parse', 'HEAD'), before);
  assert.equal(target.read('keep.txt'), 'Unrelated work.');
  assert.equal(target.git('status', '--porcelain'), '');
});

test('a shallow destination cannot hide shared development history', (t) => {
  const { folder, source, merge, refuses } = fixture(t);
  merge('Private root');
  source.write('release-notes/first.patch.md', 'A fix.');
  merge('Private tip');
  const shallow = join(folder, 'shallow');
  source.git('clone', '-q', '--depth=1', 'file://' + source.cwd, shallow);
  refuses(/shallow/, shallow);
  assert.equal(source.git('-C', shallow, 'rev-parse', 'HEAD'), source.git('rev-parse', 'HEAD'));
  assert.equal(source.git('-C', shallow, 'status', '--porcelain'), '');
});

test('only the integration commit can publish a merged feature', (t) => {
  const { source, target, merge, publish, refuses } = fixture(t);
  merge('Base');
  source.git('checkout', '-qb', 'feature');
  source.write('release-notes/feature.minor.md', 'A feature.');
  source.git('add', '.');
  source.git('commit', '-qm', 'Feature');
  source.git('checkout', '-q', 'main');
  source.write('release-notes/first.patch.md', 'Earlier fix.');
  merge('Main advanced');
  source.git('merge', '--no-ff', '-qm', 'Merge feature', 'feature');
  source.git('update-ref', 'refs/remotes/origin/main', 'HEAD');
  source.git('checkout', '-q', 'feature');
  refuses(/not on origin\/main/);
  source.git('checkout', '-q', 'main');
  const result = publish();
  assert.equal(result.status, 0, result.stderr);
  assert.equal(target.git('tag'), 'v1.1.0');
  assert.match(target.read('CHANGELOG.md'), /## v1\.0\.1\n\n- Earlier fix\./);
});

test('hidden untracked notes and destination files still block publication', (t) => {
  const { source, target, merge, refuses } = fixture(t);
  merge('First');
  source.git('config', 'status.showUntrackedFiles', 'no');
  source.write('release-notes/draft.minor.md', 'A draft.');
  refuses(/Commit your changes/);
  merge('Finished');
  target.git('config', 'status.showUntrackedFiles', 'no');
  target.write('VERSION', 'Untracked work.');
  refuses(/uncommitted changes/);
  assert.equal(target.read('VERSION'), 'Untracked work.');
});

test('a sparse checkout without its tracked notes cannot publish the seed version', (t) => {
  const { source, merge, refuses, run } = fixture(t);
  source.write('release-notes/first.minor.md', 'A feature.');
  merge('First');
  source.git('sparse-checkout', 'set', '--cone', 'scripts');
  assert.equal(existsSync(join(source.cwd, 'release-notes')), false);
  assert.throws(() => run(source.cwd, 'version.sh'), /missing.*release-notes/);
  refuses(/missing.*release-notes/);
});
