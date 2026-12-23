import { cn } from 'cn';
import {
  createContext,
  memo,
  useContext,
  useLayoutEffect,
  useMemo,
  useState,
  type ComponentType,
  type ReactNode,
} from 'react';
import { CopyButton } from '@/components/copy-button';
import { Hint } from '@/components/hint';
import { Segmented } from '@/components/segmented';
import { codeSource, htmlDisplay, type Block, type CodeBlock, type HTMLDisplay, type Run, type TableCell } from '@/lib/markdown';

// Draws the blocks of the shared Swift parser, in whichever window shows them. Every
// string reaches the page as a text node, never as markup. What a block can do beyond
// being read (copy its code, open a link, show HTML as a page) is the window's to give:
// the window says what it has, and a block offers only that.

export interface MarkdownHost {
  /** Puts a code block's text on the clipboard. Without it, a code block has no copy button. */
  copy?: (text: string) => Promise<unknown>;
  /**
   * Links this window can open: the address a link would open (or null for one it will
   * not), and opening it, which the app asks about first. Without it, a link is drawn as
   * its words, with its address on hover.
   */
  link?: { target: (link: string | undefined) => string | null; open: (url: string) => void };
  /** HTML shown as a page or as its text, as a chat shows it. Without it, HTML is code. */
  html?: {
    /** How the user chose to see each block, kept by the window. */
    choices: Map<string, HTMLDisplay>;
    Page: ComponentType<{ id: string; source: string }>;
    Text: ComponentType<{ source: string; open: boolean; path: string }>;
  };
  /** Something changed height: the window may have to place things again. */
  layout?: () => void;
}

const nothing: MarkdownHost = {};
export const MarkdownHostContext = createContext<MarkdownHost>(nothing);
const useHost = () => useContext(MarkdownHostContext);

/** Whether an HTML block starts as a page. The Text view of a page never nests another. */
export const RendersHTML = createContext(true);

function Inline({ runs }: { runs: Run[] }) {
  const host = useHost();
  return runs.map((run, index) => {
    let part: ReactNode = run.text;
    if (run.traits & 8) part = <code>{part}</code>;
    if (run.traits & 1) part = <em>{part}</em>;
    if (run.traits & 2) part = <strong className="font-semibold">{part}</strong>;
    if (run.traits & 4) part = <s>{part}</s>;
    if (run.link && host.link) {
      const destination = host.link.target(run.link);
      const open = host.link.open;
      // A real href could cause Chromium to resolve or prefetch a destination. The
      // window opens an allowed address outside the app only after the app has asked.
      if (destination)
        part = (
          <button
            type="button"
            role="link"
            title={destination}
            className="inline cursor-pointer rounded-xs text-left text-primary underline decoration-primary/40 underline-offset-2 hover:decoration-primary"
            onClick={() => open(destination)}
          >
            {part}
          </button>
        );
    } else if (run.link) {
      // A window that opens no links shows that this is one, and where it goes.
      part = (
        <Hint
          text={
            <>
              <span className="block break-all">{run.link}</span>
              <span className="block opacity-70">Links open from a chat.</span>
            </>
          }
        >
          <span
            data-link={run.link}
            className="underline decoration-muted-foreground/60 decoration-dotted underline-offset-2"
          >
            {part}
          </span>
        </Hint>
      );
    }
    return <span key={index}>{part}</span>;
  });
}

const alignment = { left: 'text-left', right: 'text-right', center: 'text-center' };

function Cells({ cells, heading }: { cells: TableCell[]; heading?: boolean }) {
  const Cell = heading ? 'th' : 'td';
  return (
    <tr className="border-b last:border-b-0">
      {cells.map((cell, index) => (
        <Cell
          key={index}
          className={cn('px-3 py-1.5 align-top', alignment[cell.align], heading && 'bg-muted font-semibold')}
        >
          <Inline runs={cell.runs} />
        </Cell>
      ))}
    </tr>
  );
}

const displays: { id: HTMLDisplay; label: string; testid: string }[] = [
  { id: 'page', label: 'Page', testid: 'html-mode-page' },
  { id: 'text', label: 'Text', testid: 'html-mode-text' },
  { id: 'code', label: 'Code', testid: 'html-mode-code' },
];

const syntax: Record<string, string> = {
  keyword: 'text-syntax-keyword',
  string: 'text-syntax-string',
  number: 'text-syntax-number',
  comment: 'text-syntax-comment italic',
  property: 'text-syntax-property',
};

function CodeCard({ block, path }: { block: CodeBlock; path: string }) {
  const { copy, html, layout } = useHost();
  const rendersHTML = useContext(RendersHTML);
  const [choice, setChoice] = useState(() => html?.choices.get(path));
  // Only a window that can show HTML as a page or as text offers the choice.
  const mode = html ? htmlDisplay(block, choice, rendersHTML) : 'code';
  const source = useMemo(() => codeSource(block.chunks), [block]);
  useLayoutEffect(() => layout?.(), [layout, mode]);
  return (
    <section data-testid="code-card" className="overflow-hidden rounded-lg border bg-code text-code-foreground">
      <header className="chrome flex h-8 items-center gap-2 border-b bg-muted pr-1 pl-3">
        <span className="font-mono text-xs text-muted-foreground">{block.language || 'Code'}</span>
        <span className="flex-1" />
        {block.html && html ? (
          <Segmented
            size="sm"
            label="Show HTML as"
            value={mode}
            disabled={block.waitForEnd}
            options={displays}
            onChange={(value) => {
              html.choices.set(path, value as HTMLDisplay);
              setChoice(value as HTMLDisplay);
            }}
          />
        ) : null}
        {copy ? <CopyButton label="Copy code" size="icon-sm" data-testid="code-copy" copy={() => copy(source)} /> : null}
      </header>
      {mode === 'page' && html ? (
        <html.Page id={path} source={source} />
      ) : mode === 'text' && html ? (
        <html.Text source={source} open={block.open} path={path} />
      ) : (
        <pre data-testid="code-source" className="overflow-x-auto px-3 py-2.5 font-mono text-mono">
          <code>
            {block.chunks.map((chunk, line) => (
              <span key={line}>
                {line ? '\n' : null}
                {chunk.map((token, index) => (
                  <span key={index} data-syntax={token.kind} className={syntax[token.kind]}>
                    {token.text}
                  </span>
                ))}
              </span>
            ))}
          </code>
        </pre>
      )}
    </section>
  );
}

const BlockView = memo(function BlockView({ block, path }: { block: Block; path: string }) {
  switch (block.kind) {
    case 'paragraph':
      return (
        <p>
          <Inline runs={block.runs} />
        </p>
      );
    case 'heading': {
      const Heading = ('h' + Math.min(6, Math.max(1, block.level))) as 'h1';
      return (
        <Heading>
          <Inline runs={block.runs} />
        </Heading>
      );
    }
    case 'quote':
      return (
        <blockquote>
          <Blocks blocks={block.blocks} path={path} />
        </blockquote>
      );
    case 'list':
      return (
        <ul className="flex flex-col gap-1">
          {block.items.map((item, index) => (
            <li key={index} className="flex gap-2">
              <span className="chrome min-w-5 shrink-0 text-right text-muted-foreground tabular-nums">
                {item.marker}
              </span>
              <div className="min-w-0 flex-1">
                <Blocks blocks={item.blocks} path={path + '/li' + index} />
              </div>
            </li>
          ))}
        </ul>
      );
    case 'table':
      return (
        <div className="w-fit max-w-full overflow-x-auto rounded-lg border">
          <table className="border-collapse text-sm">
            {block.header.length ? (
              <thead>
                <Cells cells={block.header} heading />
              </thead>
            ) : null}
            <tbody>
              {block.rows.map((row, index) => (
                <Cells key={index} cells={row} />
              ))}
            </tbody>
          </table>
        </div>
      );
    case 'code':
      return <CodeCard block={block} path={path} />;
    case 'rule':
      return <hr />;
    default:
      return <span />;
  }
});

/** The blocks, in a `.markdown` element of the caller's. `path` names each block for the window. */
export function Blocks({ blocks, path }: { blocks: Block[]; path: string }) {
  return blocks.map((block, index) => <BlockView key={index} block={block} path={path + '/' + index} />);
}
