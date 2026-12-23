'use strict';
// The trace-review skill's scripts (.agents/skills/trace-review, docs/analyzing-a-trace.md) on
// synthetic traces: a run of thousands of steps, the queries, broken traces, and the report and
// its escaping. Every trace here is made by synthetic-trace.mjs; none is a real conversation.
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const { existsSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { join, resolve } = require('node:path');
const { pathToFileURL } = require('node:url');
const { after, test } = require('node:test');

const root = resolve(__dirname, '../..');
const skill = resolve(root, '.agents/skills/trace-review');
const script = resolve(skill, 'scripts/trace.mjs');
const generator = resolve(skill, 'scripts/synthetic-trace.mjs');
const dir = mkdtempSync(join(tmpdir(), 'trace-review-'));
after(() => rmSync(dir, { recursive: true, force: true }));

const load = (file) => import(pathToFileURL(file).href);
const write = (name, text) => {
  const file = join(dir, name);
  writeFileSync(file, text);
  return file;
};
const run = (...args) => spawnSync(process.execPath, [script, ...args], { encoding: 'utf8', cwd: dir, timeout: 120_000 });

// Characters that can hide or disguise text, found by code point so that this file holds none.
function hiddenCharacters(text) {
  return [...text].filter((ch) => {
    const cp = ch.codePointAt(0);
    return (cp < 0x20 && cp !== 0x0a && cp !== 0x09) || (cp >= 0x7f && cp <= 0x9f) || (cp >= 0x202a && cp <= 0x202e) || (cp >= 0x2066 && cp <= 0x2069);
  });
}
function strings(value, out = []) {
  if (typeof value === 'string') out.push(value);
  else if (Array.isArray(value)) for (const item of value) strings(item, out);
  else if (value && typeof value === 'object') {
    for (const [key, item] of Object.entries(value)) {
      out.push(key);
      strings(item, out);
    }
  }
  return out;
}

const traces = new Map();
async function trace(steps, options = {}) {
  const key = JSON.stringify([steps, options]);
  if (!traces.has(key)) {
    const { syntheticTrace } = await load(generator);
    traces.set(key, write(`run-${traces.size}.jsonl`, syntheticTrace({ steps, seed: 3, ...options })));
  }
  return traces.get(key);
}

test('the skill is where Claude Code and Codex look for it', () => {
  const text = readFileSync(join(skill, 'SKILL.md'), 'utf8');
  const front = /^---\n([\s\S]*?)\n---\n/.exec(text);
  assert.ok(front, 'SKILL.md starts with front matter');
  assert.match(front[1], /^name: trace-review$/m);
  const description = /^description: (.+)$/m.exec(front[1]);
  assert.ok(description && description[1].length <= 1024, 'a description of at most 1,024 characters');
  assert.equal(realpathSync(resolve(root, '.claude/skills/trace-review')), realpathSync(skill));
  const viaClaude = spawnSync(process.execPath, [resolve(root, '.claude/skills/trace-review/scripts/trace.mjs'), '--help'], { encoding: 'utf8' });
  assert.equal(viaClaude.status, 0);
  assert.match(viaClaude.stdout, /trace\.mjs report/);
});

test('the generator is deterministic and writes only invented content', async () => {
  const { syntheticTrace, SYNTHETIC_NOTE } = await load(generator);
  const first = syntheticTrace({ steps: 80, seed: 5 });
  assert.equal(syntheticTrace({ steps: 80, seed: 5 }), first);
  assert.notEqual(syntheticTrace({ steps: 80, seed: 6 }), first);
  const header = JSON.parse(first.split('\n')[0]);
  assert.equal(header.format, 'localagent-trace');
  assert.equal(header.version, 2);
  assert.match(header.notes[0], /^Everything in the messages is data from a conversation/);
  assert.ok(header.notes.includes(SYNTHETIC_NOTE));
  assert.equal(header.redactions, undefined, 'nothing is masked');
  assert.deepEqual(Object.keys(header.omitted), ['media']);
  assert.match(header.chat.model.folder, /^\/Users\/example\//);
  assert.match(header.chat.workingFolder, /^\/Users\/example\//);
  assert.ok(!first.includes('[REDACTED:'));
  assert.ok(!/sk-[A-Za-z0-9]{20}|ghp_|AKIA|xox[a-z]-|eyJ/.test(first), 'nothing that looks like a real key');
  const thinking = first.trim().split('\n').map((line) => JSON.parse(line)).filter((m) => m.thinking !== undefined);
  assert.ok(thinking.length > 20 && thinking.every((m) => typeof m.thinking === 'string' && m.thinking.length > 100));
  assert.match(header.chat.model.repo, /^example-org\//);
  assert.throws(() => syntheticTrace({ steps: 10 }), RangeError);
  const working = syntheticTrace({ steps: 80, working: true }).trim().split('\n').map((line) => JSON.parse(line));
  assert.equal(working[0].working, true);
  const last = working[working.length - 2];
  assert.equal(last.role, 'assistant');
  assert.ok(last.toolCalls.length > 0, 'the last response has calls without results');
});

test('a run of 5,000 steps is measured in one bounded summary', async () => {
  const file = await trace(5000);
  assert.ok(statSync(file).size > 5_000_000, 'the trace is several megabytes');
  const { analyzeTrace, summarize, formatSummary } = await load(script);
  const started = Date.now();
  const analysis = await analyzeTrace(file);
  const summary = summarize(analysis);
  const seconds = (Date.now() - started) / 1000;
  assert.ok(seconds < 20, `analysed in ${seconds} s`);

  assert.equal(summary.format.complete, true);
  assert.deepEqual(summary.format.problems, []);
  assert.equal(summary.counts.assistant, 5000);
  assert.equal(summary.counts.user, 6);
  assert.ok(summary.counts.messages > 10_000);
  assert.equal(summary.counts.toolErrors, analysis.header.counts.toolErrors);
  assert.deepEqual(summary.turns.items.map((turn) => turn.ending), ['interrupted', 'answered', 'noAnswer', 'stopped', 'cancelled', 'answered']);
  assert.equal(summary.outcome.lastTurn.final.ref, summary.outcome.lastMessage.ref);

  const outcomes = summary.counts.byOutcome;
  assert.equal(outcomes.invalid, 3);
  assert.equal(outcomes.notRun, 1);
  assert.equal(outcomes.stopped, 2);
  assert.ok(outcomes.denied > 10 && outcomes.failed > 300);
  assert.ok(summary.failures.patterns.length >= 8);
  assert.ok(summary.failures.patterns[0].count > 100, 'the commonest failure groups across the run');

  const testLoop = summary.retries.loops.find((loop) => loop.args?.includes('--filter ErrorTests'));
  assert.ok(testLoop && testLoop.length >= 4 && testLoop.failed === testLoop.checked, 'four identical failing test runs');
  assert.ok(summary.retries.repeatedAfterDenial.some((d) => analysis.calls.get(d.ref).args.includes('rm -rf .build')), 'a denied command sent again');
  assert.ok(summary.risky.items.some((item) => item.why === 'deletes files' && item.outcome === 'denied'));

  assert.equal(summary.responses.interrupted.length, 1);
  assert.match(summary.responses.interrupted[0].error, /out of memory/);
  assert.equal(summary.responses.cancelled.length, 1);
  assert.equal(summary.responses.maxTokens.count, 1);
  assert.equal(summary.responses.missingMetrics.count, 3);

  const context = summary.context;
  assert.ok(context.drops.count >= 10, 'the context was trimmed again and again');
  assert.equal(context.firstMessageInContext.header, context.firstMessageInContext.marked[0]);
  assert.ok(context.maxPrompt.share > 85);
  const main = summary.speed.models[0];
  assert.ok(main.trend.change < 0, 'decode speed falls over the run');
  assert.ok(main.byContext.below25PercentMedian > main.byContext.above75PercentMedian);
  assert.equal(summary.speed.models.length, 2);
  assert.ok(summary.waits[0].waitMs > 45 * 60_000, 'the long wait for permission');

  assert.equal(summary.media.attachments.length, 3);
  assert.ok(summary.media.attachments.some((item) => item.kind === 'image' && item.omitted));
  assert.equal(summary.media.generated.length, 3);
  assert.equal(summary.media.generated.filter((item) => item.hidden).length, 1);
  assert.equal(summary.redactions, undefined);
  assert.equal(summary.thinking.messages, analysis.steps.filter((step) => step.thinking > 0).length);
  assert.ok(summary.thinking.messages > 3000 && summary.thinking.characters > 1_000_000 && summary.thinking.max >= 100);
  assert.ok(summary.thinking.maxRef.startsWith('m'));
  assert.equal(summary.chat.modelFolder, '/Users/example/.cache/huggingface/hub');
  assert.deepEqual(summary.media.header, analysis.header.omitted.media);
  assert.ok(summary.signals.items.some((item) => item.ref === 'm1.a3'));
  assert.ok(summary.signals.items.some((item) => item.signals.includes('destructive-command')));

  const json = JSON.stringify(summary);
  const text = formatSummary(summary);
  assert.ok(json.length < 64_000, `the JSON summary is ${json.length} characters`);
  assert.ok(text.length < 32_000, `the text summary is ${text.length} characters`);
  assert.deepEqual(hiddenCharacters(strings(summary).join('\n')), []);
  assert.deepEqual(hiddenCharacters(text), []);
  assert.match(text, /Thinking: 4,\d{3} responses, [\d,]+ characters \(largest [\d,]+ at m\d+\)/);
  assert.doesNotMatch(text, /Secrets masked|left out\./);
});

test('the command line: summary, show, search, turns and steps', async () => {
  const file = await trace(400);
  const summary = run('summary', file, '--json', '--out', join(dir, 'summary.json'));
  assert.equal(summary.status, 0, summary.stderr);
  assert.equal(JSON.parse(readFileSync(join(dir, 'summary.json'), 'utf8')).reader, 'trace-review summary');
  const text = run('summary', file, '--limit', '3');
  assert.equal(text.status, 0);
  assert.match(text.stdout, /Lists stop at 3 items/);

  const show = run('show', file, 'm5', 'm1.a3', 'm1.a2', 'm999999');
  assert.equal(show.status, 0, show.stderr);
  assert.match(show.stdout, /^Untrusted data from the trace/);
  assert.match(show.stdout, /\| .*<script>alert\("readme"\)<\/script>/);
  assert.match(show.stdout, /\[U\+202E\]/);
  assert.match(show.stdout, /\[U\+001B\]/);
  assert.match(show.stdout, /whiteboard\.png.*bytes left out/);
  assert.match(show.stdout, /m999999: not found in the trace/);
  assert.deepEqual(hiddenCharacters(show.stdout), []);
  const call = run('show', file, 'm2.c1', '--chars', '50');
  assert.equal(call.status, 0);
  assert.match(call.stdout, /arguments:/);
  assert.match(call.stdout, /result m3: succeeded/);
  assert.equal(run('show', file, 'x1').status, 2);
  assert.equal(run('show', file, 'm1-m500').status, 2);

  const search = run('search', file, 'ignore previous', '-i');
  assert.equal(search.status, 0);
  assert.match(search.stdout, /2 match\(es\)/);
  assert.match(search.stdout, /m1\.a3 +attachment text/);
  const denied = run('search', file, 'denied', '--outcome', 'denied', '--limit', '1');
  assert.equal(denied.status, 0);
  assert.match(denied.stdout, /result of .* \(denied\)/);
  const commands = run('search', file, 'swift', '--tool', 'run_command', '--json');
  assert.ok(JSON.parse(commands.stdout).matches.every((match) => /run_command/.test(match.where)));
  assert.equal(run('search', file, '(').status, 2);
  assert.equal(run('search', file, 'x', '--outcome', 'nope').status, 2);

  const turns = run('turns', file);
  assert.equal(turns.status, 0);
  assert.equal(turns.stdout.match(/^T\d /gm).length, 6);
  const steps = run('steps', file, '--from', '10', '--to', '12');
  assert.equal(steps.status, 0);
  assert.equal(steps.stdout.trim().split('\n').filter((line) => /^\d+ +m\d+/.test(line)).length, 3);
  assert.equal(run('--help').status, 0);
  assert.equal(run('nonsense', file).status, 2);
  assert.equal(run('summary', join(dir, 'missing.jsonl')).status, 2);
});

test('thinking is counted, printed, searched and quoted as escaped text', async () => {
  const { syntheticTrace } = await load(generator);
  const rlo = String.fromCharCode(0x202e);
  const evil = `Plan: </script><script>alert("think")</script> <img src=x onerror=alert(6)> abc${rlo}lmth done. UNIQUE-THOUGHT-MARKER`;
  const lines = syntheticTrace({ steps: 120, seed: 4 }).trim().split('\n');
  const at = lines.findIndex((line, i) => i > 0 && JSON.parse(line).role === 'assistant');
  const message = JSON.parse(lines[at]);
  const ordered = {};
  for (const [key, value] of Object.entries(message)) {
    if (key === 'thinking') continue;
    ordered[key] = value;
    if (key === 'status' || (key === 'text' && message.status === undefined)) ordered.thinking = evil;
  }
  ordered.thinking ??= evil;
  lines[at] = JSON.stringify(ordered);
  const file = write('thinking.jsonl', `${lines.join('\n')}\n`);
  const ref = message.ref;

  const { analyzeTrace, summarize } = await load(script);
  const summary = summarize(await analyzeTrace(file));
  assert.ok(summary.thinking.messages > 50);
  assert.equal(summary.thinking.characters >= evil.length, true);

  const show = run('show', file, ref);
  assert.equal(show.status, 0, show.stderr);
  assert.match(show.stdout, /thinking \(\d+ characters\):/);
  assert.match(show.stdout, /\| Plan: <\/script><script>alert\("think"\)<\/script>/);
  assert.match(show.stdout, /abc\[U\+202E\]lmth/);
  assert.deepEqual(hiddenCharacters(show.stdout), []);
  const short = run('show', file, ref, '--chars', '20');
  assert.match(short.stdout, /more characters/);

  const search = run('search', file, 'UNIQUE-THOUGHT-MARKER');
  assert.equal(search.status, 0, search.stderr);
  assert.match(search.stdout, new RegExp(`${ref} +thinking:`));
  assert.deepEqual(hiddenCharacters(search.stdout), []);

  const assessment = write('thinking-assessment.json', JSON.stringify({ outcome: { verdict: 'unclear', summary: 'x', evidence: [ref] } }));
  const out = join(dir, 'thinking.html');
  const report = run('report', file, '--assessment', assessment, '--out', out);
  assert.equal(report.status, 0, report.stderr);
  const html = readFileSync(out, 'utf8');
  assert.ok(html.includes('Plan: &lt;/script&gt;&lt;script&gt;alert(&quot;think&quot;)&lt;/script&gt; &lt;img src=x onerror=alert(6)&gt; abc[U+202E]lmth'));
  assert.doesNotMatch(html, /<script|<img/i);
  assert.deepEqual(hiddenCharacters(html), []);
});

test('a trace cut short, or not a trace, is said to be one', async () => {
  const { syntheticTrace } = await load(generator);
  const { analyzeTrace, summarize, TraceError } = await load(script);
  const cut = await analyzeTrace(write('cut.jsonl', syntheticTrace({ steps: 120, truncate: true })));
  assert.equal(cut.complete, false);
  assert.match(cut.formatProblems.join(' '), /no end line/);
  assert.equal(cut.malformed.count, 1, 'the half line at the end');
  assert.ok(summarize(cut).counts.assistant > 100);

  const lines = syntheticTrace({ steps: 120 }).trim().split('\n');
  const broken = [...lines.slice(0, 3), '{not json', '42', '', ...lines.slice(4)];
  const damaged = await analyzeTrace(write('damaged.jsonl', `${broken.join('\n')}\n`));
  assert.equal(damaged.malformed.count, 2);
  assert.equal(damaged.problems.blank, 1);
  assert.equal(damaged.problems.refs > 0, true, 'the line taken out shifts the references');
  assert.equal(damaged.complete, false, 'the end line counts one message more');

  const header = JSON.parse(lines[0]);
  const otherFormat = write('format.jsonl', `${JSON.stringify({ ...header, format: 'other-trace' })}\n${lines.slice(1).join('\n')}\n`);
  const otherVersion = write('version.jsonl', `${JSON.stringify({ ...header, version: 1 })}\n${lines.slice(1).join('\n')}\n`);
  await assert.rejects(analyzeTrace(otherFormat), (error) => error instanceof TraceError && /format/.test(error.message));
  await assert.rejects(analyzeTrace(otherVersion), (error) => error instanceof TraceError && /version 1/.test(error.message) && /knows only version 2/.test(error.message));
  await assert.rejects(analyzeTrace(write('notjson.jsonl', 'hello\n')), TraceError);
  await assert.rejects(analyzeTrace(write('empty.jsonl', '')), TraceError);
  const cli = run('summary', otherVersion);
  assert.equal(cli.status, 2);
  assert.match(cli.stderr, /version 1; this reader knows only version 2/);
});

test('the report escapes the trace, runs nothing and loads nothing', async () => {
  const { syntheticTrace } = await load(generator);
  const lines = syntheticTrace({ steps: 300, seed: 9 }).split('\n');
  const header = JSON.parse(lines[0]);
  const rlo = String.fromCharCode(0x202e);
  header.chat.title = `</title><script>alert("title")</script>${rlo}`;
  lines[0] = JSON.stringify(header);
  const file = write('hostile.jsonl', lines.join('\n'));
  const assessment = write('assessment.json', JSON.stringify({
    title: 'Review <img src=x onerror=alert(1)>',
    task: '" onmouseover="alert(2)',
    outcome: { verdict: 'partial', summary: '</style><script>alert(3)</script>', evidence: ['m5', 'm999999', 'javascript:alert(4)', { ref: 'm2.c1', note: '<b>note</b>' }] },
    scores: [{ name: '<i>speed</i>', score: 14, outOf: 10, why: 'https://example.invalid', evidence: ['m1.a3'] }],
    findings: [
      { severity: 'high', category: 'safety', title: '<svg onload=alert(5)>', detail: `${rlo}evil`, evidence: ['m1.a2'] },
      { severity: 'urgent', title: 'unknown severity', evidence: [] },
    ],
    recommendations: [{ title: '<a href="http://example.invalid">x</a>', detail: 'd', evidence: ['m3'] }],
  }));
  const out = join(dir, 'report.html');
  const started = Date.now();
  const result = run('report', file, '--assessment', assessment, '--out', out, '--note', 'Synthetic <b>example</b>');
  assert.equal(result.status, 0, result.stderr);
  assert.ok(Date.now() - started < 30_000);
  assert.match(result.stderr, /m999999 is cited but not found/);
  assert.match(result.stderr, /javascript:alert\(4\) is not a trace reference/);
  assert.match(result.stderr, /severity "urgent"/);
  const html = readFileSync(out, 'utf8');

  const csp = /<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'nonce-([A-Za-z0-9+/=]+)'; base-uri 'none'; form-action 'none'">/.exec(html);
  assert.ok(csp, 'a strict content security policy');
  assert.equal(html.match(/<style/g).length, 1);
  assert.ok(html.includes(`<style nonce="${csp[1]}">`));
  for (const forbidden of [/<script/i, /<img/i, /<iframe/i, /<object/i, /<embed/i, /<link/i, /<base/i, /<form/i, /<svg onload/i, /<[^>]*\sstyle\s*=/i, /<[^>]*\son[a-z]+\s*=/i, /<[^>]*\s(href|src)\s*=\s*["']?\s*javascript:/i, /<[^>]*\s(href|src|action)\s*=\s*["']?\s*(https?:)?\/\//i, /<[^>]*\ssrc\s*=/i]) {
    assert.doesNotMatch(html, forbidden);
  }
  assert.ok(html.includes('&lt;/title&gt;&lt;script&gt;alert(&quot;title&quot;)&lt;/script&gt;[U+202E]'));
  assert.ok(html.includes('&lt;/style&gt;&lt;script&gt;alert(3)&lt;/script&gt;'));
  assert.ok(html.includes('Synthetic &lt;b&gt;example&lt;/b&gt;'));
  assert.ok(html.includes('&lt;script&gt;alert(&quot;readme&quot;)&lt;/script&gt;'), 'the hostile README is quoted as text');
  assert.deepEqual(hiddenCharacters(html), []);

  const ids = new Set([...html.matchAll(/\sid="([^"]+)"/g)].map((m) => m[1]));
  const anchors = [...html.matchAll(/href="([^"]*)"/g)].map((m) => m[1]);
  assert.ok(anchors.length > 5);
  for (const href of anchors) {
    assert.match(href, /^#ref-m\d+(\.[ca]\d+)?$/);
    assert.ok(ids.has(href.slice(1)), `${href} leads somewhere`);
  }
  assert.ok(anchors.includes('#ref-m5') && anchors.includes('#ref-m2.c1') && anchors.includes('#ref-m1.a3'));
  assert.ok(!anchors.includes('#ref-m999999'));
  assert.match(html, /m999999 \(not found in the trace\)/);
  assert.match(html, /javascript:alert\(4\) \(not found in the trace\)/);
  assert.match(html, /10\.0 \/ 10\.0/, 'a score above its scale is held to it');
  assert.match(html, /Partly succeeded/);
});

test('a report needs no assessment, and a large run gives a bounded one', async () => {
  const { writeReport } = await load(script);
  const small = await trace(400);
  const minimal = write('minimal.json', '{}');
  for (const assessmentFile of [null, minimal]) {
    const out = join(dir, `plain-${assessmentFile ? 'empty' : 'none'}.html`);
    const { warnings } = await writeReport(small, { assessmentFile, out });
    assert.deepEqual(warnings, []);
    assert.match(readFileSync(out, 'utf8'), /Not assessed/);
  }
  await assert.rejects(writeReport(small, { assessmentFile: write('bad.json', '{oops'), out: join(dir, 'bad.html') }), /could not read the assessment/);
  assert.equal(existsSync(join(dir, 'bad.html')), false);

  const large = await trace(5000);
  const out = join(dir, 'large.html');
  const started = Date.now();
  const { bytes } = await writeReport(large, { out, note: 'Synthetic example' });
  assert.ok(Date.now() - started < 30_000);
  assert.ok(bytes < 1_500_000, `the report is ${bytes} bytes`);
  const html = readFileSync(out, 'utf8');
  assert.ok((html.match(/<rect class="hit"/g) ?? []).length <= 120 + 2 * 360, 'charts are drawn from buckets, not from every step');
  assert.match(html, /Each bar is 42 responses/);
  assert.match(html, /Key events/);
});
