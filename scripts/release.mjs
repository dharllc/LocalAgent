import { execFileSync } from 'node:child_process';
import { existsSync, lstatSync, readFileSync } from 'node:fs';
import { resolve } from 'node:path';

process.chdir(resolve(import.meta.dirname, '..'));
const read = (file) => readFileSync(file, 'utf8');
const git = (...args) => execFileSync('git', args, { encoding: 'utf8' }).trimEnd();
const [command, target, event] = process.argv.slice(2);
const folder = 'release-notes';
const filename = /^([a-z0-9]+(?:-[a-z0-9]+)*)\.(major|minor|patch)\.md$/;
// The new public repository starts here. Earlier notes remain immutable in development.
const launchNote = 'public-launch.patch.md';
const seed = read('VERSION').replace(/\r?\n$/, '');
// A published release has no notes to count: VERSION and CHANGELOG.md are complete. It needs
// no history, so it builds from a shallow clone or a downloaded archive.
const published = !existsSync(folder);
if (published && existsSync('.git') && git('ls-tree', '--name-only', 'HEAD', '--', folder))
  throw Error('This checkout is missing tracked release-notes. Restore the folder before building or publishing.');
if (!published && git('rev-parse', '--is-shallow-repository') === 'true')
  throw Error('Full history required. Run git fetch --unshallow.');
if (!/^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/.test(seed)) throw Error('Invalid starting version.');

function bump(version, kind) {
  const [major, minor, patch] = version.split('.').map(Number);
  if (kind === 'major') return `${major + 1}.0.0`;
  if (kind === 'minor') return `${major}.${minor + 1}.0`;
  return `${major}.${minor}.${patch + 1}`;
}

// A pull request adds exactly one file. It never rewrites a merged note or a number.
const files = published
  ? []
  : git('ls-files', '--cached', '--others', '--exclude-standard', '--', folder)
      .split('\n')
      .filter(Boolean)
      .map((path) => path.slice(folder.length + 1))
      .sort();
if (command === 'check') {
  if (published) throw Error('version-check is for maintainers in the development repository. See CONTRIBUTING.md.');
  const base = target || git('merge-base', 'origin/main', 'HEAD');
  if (git('diff', '--name-only', base, '--', 'VERSION', 'CHANGELOG.md'))
    throw Error('Keep VERSION and CHANGELOG.md unchanged.');
  const previous = git('ls-tree', '-r', '--name-only', base, '--', folder);
  const existing = previous ? previous.split('\n') : [];
  if (git('diff', '--no-renames', '--diff-filter=a', '--name-only', base, '--', folder))
    throw Error('Merged release notes are immutable.');
  const added = files.filter((name) => !existing.includes(folder + '/' + name));
  // A single main push may contain more than one newly integrated change.
  if (!added.length || (event !== 'push' && added.length !== 1))
    throw Error('Add exactly one release-notes/<short-name>.<patch|minor|major>.md file per pull request.');
}

// First-parent order counts a note when it reaches main, regardless of its author date.
const history = published
  ? ''
  : git(
      'log',
      '--first-parent',
      '--diff-merges=first-parent',
      '--reverse',
      '--format=',
      '--name-only',
      '--no-renames',
      '--diff-filter=A',
      '--',
      folder
    );
const ordered = new Set();
for (const line of history.split('\n')) {
  if (!line) continue;
  const name = line.slice(folder.length + 1);
  if (ordered.has(name)) throw Error('Reused release note: ' + name);
  ordered.add(name);
}
for (const name of files) ordered.add(name); // Include local notes in the preview.

let version = seed;
const entries = [];
for (const name of ordered) {
  const kind = filename.exec(name)?.[2];
  const path = folder + '/' + name;
  if (!kind || !lstatSync(path).isFile()) throw Error('Invalid release note: ' + path);
  const text = read(path).trim();
  if (!text || /^\s*#/m.test(text)) throw Error('Expected plain text in ' + path);
  version = name === launchNote ? '1.0.0' : bump(version, kind);
  entries.unshift('## v' + version + '\n\n- ' + text.replace(/\s*\r?\n\s*/g, ' '));
}

if (command === 'check') {
  console.log('VERSION OK: ' + version + ' (preview)');
} else if (command === 'bundle') {
  const archive = read('CHANGELOG.md');
  const header = '# Changelog\n\n';
  if (!archive.startsWith(header + '## v' + seed + '\n'))
    throw Error('The archive and VERSION must agree.');
  // Entries are newest first. Only the current series belongs in the app and public archive.
  const firstPublic = entries.findIndex((entry) => entry.startsWith('## v1.0.0\n'));
  const visible = firstPublic < 0 ? [...entries, archive.slice(header.length)] : entries.slice(0, firstPublic + 1);
  const changelog = header + visible.join('\n\n').trimEnd() + '\n';
  console.log(JSON.stringify({ version, changelog }));
} else if (!command) {
  console.log(version);
} else {
  throw Error('Usage: scripts/version.sh [check [base]|bundle]');
}
