// What the shared Markdown parser gives a window to draw (electron/Bridge/MarkdownPresentation.swift),
// and the pure helpers every window draws it with. Nothing here is markup: every string a
// model or a skill wrote is drawn as text.

export interface Run {
  text: string;
  /** Bits: 1 emphasis, 2 strong, 4 strikethrough, 8 code. */
  traits: number;
  link?: string;
}

export interface TableCell {
  align: 'left' | 'right' | 'center';
  runs: Run[];
}

export interface CodeToken {
  kind: string;
  text: string;
}

export interface CodeBlock {
  kind: 'code';
  language?: string;
  chunks: CodeToken[][];
  html: boolean;
  open: boolean;
  waitForEnd: boolean;
}

export type Block =
  | { kind: 'paragraph'; runs: Run[] }
  | { kind: 'heading'; level: number; runs: Run[] }
  | { kind: 'quote'; blocks: Block[] }
  | { kind: 'list'; items: { marker: string; blocks: Block[] }[] }
  | { kind: 'table'; header: TableCell[]; rows: TableCell[][] }
  | CodeBlock
  | { kind: 'rule' };

/** How an HTML block is shown: as a page, as its text, or as its code. */
export type HTMLDisplay = 'page' | 'text' | 'code';

export function htmlDisplay(
  block: Pick<CodeBlock, 'html' | 'waitForEnd' | 'open'>,
  choice: HTMLDisplay | null | undefined,
  rendersHTML: boolean
): HTMLDisplay {
  if (!block.html || block.waitForEnd) return 'code';
  const wanted = choice ?? (rendersHTML ? 'page' : 'code');
  return block.open && wanted === 'page' ? 'text' : wanted;
}

export function codeSource(chunks: Pick<CodeToken, 'text'>[][]): string {
  return chunks.map((chunk) => chunk.map((token) => token.text).join('')).join('\n');
}

/** Blocks that did not change keep their identity, so only the new end of a streaming reply is drawn. */
export function shareBlocks(previous: Block[] | null, next: Block[]): Block[] {
  if (!previous) return next;
  return next.map((block, index) => {
    const old = previous[index];
    return old && JSON.stringify(old) === JSON.stringify(block) ? old : block;
  });
}
