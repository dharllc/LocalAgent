'use strict';

// A stand-in for the app's Swift Markdown parser, for the screenshot gallery only.
// It turns the Markdown a fixture is written in into the block rows the renderer
// draws (electron/Bridge/MarkdownPresentation.swift). It is deliberately small: it
// knows what the fixtures use. The app never loads this file.

function inline(text) {
  const runs = [];
  const pattern = /(\*\*([^*]+)\*\*)|(\*([^*]+)\*)|(`([^`]+)`)|(~~([^~]+)~~)|(\[([^\]]+)\]\(([^)]+)\))/g;
  let last = 0;
  for (const match of text.matchAll(pattern)) {
    if (match.index > last) runs.push({ text: text.slice(last, match.index), traits: 0 });
    if (match[1]) runs.push({ text: match[2], traits: 2 });
    else if (match[3]) runs.push({ text: match[4], traits: 1 });
    else if (match[5]) runs.push({ text: match[6], traits: 8 });
    else if (match[7]) runs.push({ text: match[8], traits: 4 });
    else runs.push({ text: match[10], traits: 0, link: match[11] });
    last = match.index + match[0].length;
  }
  if (last < text.length) runs.push({ text: text.slice(last), traits: 0 });
  return runs;
}

const keywords =
  /^(?:let|var|const|func|function|return|import|from|export|if|else|for|while|in|struct|class|enum|case|switch|guard|async|await|try|catch|throw|throws|def|self|true|false|nil|null|new|public|private|static|type|interface)$/;

function tokens(line, language) {
  if (!language || ['text', 'sh', 'bash', 'diff'].includes(language)) return [{ kind: 'plain', text: line }];
  const result = [];
  const pattern = /(\/\/.*$|#.*$)|("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*')|(\b\d+(?:\.\d+)?\b)|(\.[A-Za-z_]\w*)|([A-Za-z_]\w*)|(\s+|.)/g;
  for (const match of line.matchAll(pattern)) {
    const kind = match[1]
      ? 'comment'
      : match[2]
        ? 'string'
        : match[3]
          ? 'number'
          : match[4]
            ? 'property'
            : match[5] && keywords.test(match[5])
              ? 'keyword'
              : 'plain';
    const previous = result.at(-1);
    if (previous && previous.kind === kind && kind === 'plain') previous.text += match[0];
    else result.push({ kind, text: match[0] });
  }
  return result;
}

function cells(line) {
  return line
    .trim()
    .replace(/^\||\|$/g, '')
    .split('|')
    .map((cell) => cell.trim());
}

function parse(source, streaming = false) {
  const lines = source.split('\n');
  const blocks = [];
  let index = 0;
  while (index < lines.length) {
    const line = lines[index];
    if (!line.trim()) {
      index++;
      continue;
    }
    const fence = line.match(/^```(\w*)\s*$/);
    if (fence) {
      const language = fence[1];
      const body = [];
      index++;
      while (index < lines.length && !/^```\s*$/.test(lines[index])) body.push(lines[index++]);
      const open = index >= lines.length;
      index++;
      blocks.push({
        kind: 'code',
        language,
        chunks: body.map((text) => tokens(text, language)),
        html: ['html', 'htm', 'xhtml'].includes(language),
        open: open && streaming,
        waitForEnd: false,
      });
      continue;
    }
    const heading = line.match(/^(#{1,6})\s+(.*)$/);
    if (heading) {
      blocks.push({ kind: 'heading', level: heading[1].length, runs: inline(heading[2]) });
      index++;
      continue;
    }
    if (/^(?:---|\*\*\*)\s*$/.test(line)) {
      blocks.push({ kind: 'rule' });
      index++;
      continue;
    }
    if (line.startsWith('>')) {
      const body = [];
      while (index < lines.length && lines[index].startsWith('>')) body.push(lines[index++].replace(/^>\s?/, ''));
      blocks.push({ kind: 'quote', blocks: parse(body.join('\n')) });
      continue;
    }
    if (line.trim().startsWith('|') && /^\s*\|?\s*:?-+/.test(lines[index + 1] || '')) {
      const aligns = cells(lines[index + 1]).map((cell) =>
        cell.startsWith(':') && cell.endsWith(':') ? 'center' : cell.endsWith(':') ? 'right' : 'left'
      );
      const row = (text) => cells(text).map((cell, column) => ({ align: aligns[column] || 'left', runs: inline(cell) }));
      const header = row(line);
      const rows = [];
      index += 2;
      while (index < lines.length && lines[index].trim().startsWith('|')) rows.push(row(lines[index++]));
      blocks.push({ kind: 'table', header, rows });
      continue;
    }
    const item = /^(\s*)([-*]|\d+\.)\s+(.*)$/;
    if (item.test(line)) {
      const items = [];
      while (index < lines.length && item.test(lines[index])) {
        const [, , bullet, text] = lines[index].match(item);
        const task = text.match(/^\[([ x])\]\s+(.*)$/);
        items.push({
          marker: task ? (task[1] === 'x' ? '☑' : '☐') : /\d/.test(bullet) ? bullet : '•',
          blocks: [{ kind: 'paragraph', runs: inline(task ? task[2] : text) }],
        });
        index++;
      }
      blocks.push({ kind: 'list', items });
      continue;
    }
    const paragraph = [];
    while (index < lines.length && lines[index].trim() && !/^(```|#{1,6}\s|>|\s*[-*]\s|\s*\d+\.\s|\|)/.test(lines[index]))
      paragraph.push(lines[index++]);
    if (!paragraph.length) paragraph.push(lines[index++]);
    blocks.push({ kind: 'paragraph', runs: inline(paragraph.join(' ')) });
  }
  return blocks;
}

function htmlText(source) {
  const text = source
    .replace(/<(script|style)[\s\S]*?<\/\1>/g, '')
    .replace(/<[^>]+>/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  return text ? [{ kind: 'paragraph', runs: [{ text, traits: 0 }] }] : [];
}

module.exports = { parse, htmlText };
