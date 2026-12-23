import fs from 'node:fs';
import path from 'node:path';
import { expect, test } from 'vitest';

// Rules the renderer's source is held to, whatever its tests happen to exercise.
const root = path.join(import.meta.dirname, '../../renderer');
const files = fs
  .readdirSync(root, { recursive: true, withFileTypes: true })
  .filter((entry) => entry.isFile())
  .map((entry) => path.join(entry.parentPath, entry.name));
const read = (file: string) => fs.readFileSync(file, 'utf8');
const sources = files.filter((file) => /\.(tsx?|css|html)$/.test(file));

test('the renderer has only source in it', () => {
  expect(sources.length).toBeGreaterThan(30);
  expect(files.filter((file) => !/\.(tsx?|css|html)$/.test(file))).toEqual([]);
});

test.each([
  ['inserts markup from a string', /dangerouslySetInnerHTML|\.innerHTML|\.outerHTML|insertAdjacentHTML|document\.write/],
  ['logs', /console\.(log|info|debug|warn|error|table|dir)/],
  ['evaluates text as code', /\beval\(|new Function\(/],
  ['reaches the network', /\bfetch\(|XMLHttpRequest|WebSocket|EventSource|sendBeacon|navigator\.serviceWorker/],
  ['names a remote address', /(?:src|href|url\()\s*=?\s*["'(]\s*(?:https?:)?\/\//],
  ['loads a font file', /@font-face|\.woff2?|\.ttf|\.otf/],
  ['stores anything in the browser', /localStorage|sessionStorage|indexedDB|document\.cookie/],
])('no renderer source %s', (_rule, pattern) => {
  expect(sources.filter((file) => pattern.test(read(file))).map((file) => path.relative(root, file))).toEqual([]);
});

test('every page is a bare entry: its script, and nothing inline', () => {
  const pages = sources.filter((file) => file.endsWith('.html'));
  expect(pages.length).toBeGreaterThan(0);
  for (const page of pages) {
    const html = read(page);
    expect(html).not.toMatch(/<style|style=|\son\w+=/);
    expect([...html.matchAll(/<script\b[^>]*>/g)].map(([tag]) => tag)).toEqual([
      expect.stringMatching(/^<script type="module" src="\/src\/surfaces\/[\w-]+\/main\.tsx">$/),
    ]);
  }
});
