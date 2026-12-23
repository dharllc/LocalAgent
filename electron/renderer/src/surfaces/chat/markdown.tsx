import { cn } from 'cn';
import {
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  type ReactNode,
} from 'react';
import { Blocks, MarkdownHostContext, RendersHTML, type MarkdownHost } from '@/components/markdown';
import { shareBlocks, type Block } from '@/lib/markdown';
import { useEnvironment } from './env';
import { clickableURL } from './state';
import { useChatStore } from './store';

// What a chat adds to the shared Markdown blocks (components/markdown.tsx): it parses
// Markdown through the app, copies code and opens links through it, and shows HTML as a
// page (the app's isolated viewer over a slot here) or as its text.

export { codeSource, htmlDisplay, shareBlocks } from '@/lib/markdown';

function PageSlot({ id, source }: { id: string; source: string }) {
  const { overlays } = useEnvironment();
  const height = useSyncExternalStore(overlays.subscribe, () => overlays.height(id));
  const failed = useSyncExternalStore(overlays.subscribe, () => overlays.failed(id));
  useEffect(() => overlays.register(id, source), [overlays, id, source]);
  // The app lays its isolated page view over this box. Nothing of the page is in this document.
  return (
    <div
      data-testid="page-slot"
      data-page-id={id}
      style={{ height }}
      className="flex items-center overflow-hidden bg-background px-3 text-sm text-muted-foreground"
    >
      {failed ? 'This HTML page could not be displayed safely.' : null}
    </div>
  );
}

function HTMLText({ source, open, path }: { source: string; open: boolean; path: string }) {
  const store = useChatStore();
  const { layout } = useEnvironment();
  const [result, setResult] = useState<{ blocks?: Block[]; failed?: boolean }>({});
  useEffect(() => {
    let current = true;
    // Parsed by HTMLBlocks without executing the HTML.
    store.request<Block[]>('markdown', { text: source, html: true }).then(
      (blocks) => current && setResult((old) => ({ blocks: shareBlocks(old.blocks ?? null, blocks) })),
      () => current && setResult({ failed: true })
    );
    return () => {
      current = false;
    };
  }, [store, source]);
  useLayoutEffect(layout, [layout, result]);
  let content: ReactNode = null;
  if (result.failed) content = 'Unable to display the HTML text.';
  else if (result.blocks?.length)
    content = (
      <RendersHTML value={false}>
        <Blocks blocks={result.blocks} path={path + '/html'} />
      </RendersHTML>
    );
  else if (result.blocks && !open) content = 'No text to show. Choose Page or Code to see this HTML.';
  return (
    <div data-testid="html-text" className="markdown px-3 py-2.5">
      {content}
    </div>
  );
}

/** Everything a chat window lets its Markdown do. */
function useChatMarkdownHost(): MarkdownHost {
  const store = useChatStore();
  const { htmlChoices, layout } = useEnvironment();
  return useMemo(
    () => ({
      copy: (text) => store.request('copyText', { text }),
      link: {
        target: clickableURL,
        open: (url) => void store.request('openLink', { url }).catch(store.failure),
      },
      html: { choices: htmlChoices, Page: PageSlot, Text: HTMLText },
      layout,
    }),
    [store, htmlChoices, layout]
  );
}

/** A chat's Markdown blocks: the shared ones, with what a chat can do with them. */
export function ChatBlocks({ blocks, path }: { blocks: Block[]; path: string }) {
  const host = useChatMarkdownHost();
  return (
    <MarkdownHostContext value={host}>
      <Blocks blocks={blocks} path={path} />
    </MarkdownHostContext>
  );
}

// Each message keeps at most one parse in flight. While it is being parsed later
// token batches supersede one another, and an outdated reply never replaces a newer one.
export function useMarkdown(source: string, streaming: boolean, active = true): Block[] | null {
  const store = useChatStore();
  const { layout } = useEnvironment();
  const [blocks, setBlocks] = useState<Block[] | null>(null);
  const work = useRef<{
    wanted?: { source: string; streaming: boolean };
    parsing: boolean;
    mounted: boolean;
  }>({ parsing: false, mounted: true });

  useEffect(() => {
    const state = work.current;
    state.mounted = true;
    return () => {
      state.mounted = false;
    };
  }, []);

  useEffect(() => {
    const state = work.current;
    if (!active || (!source && !state.wanted)) return;
    if (state.wanted?.source === source && state.wanted.streaming === streaming) return;
    let wanted = (state.wanted = { source, streaming });
    if (state.parsing) return;
    state.parsing = true;
    void (async () => {
      try {
        do {
          wanted = state.wanted ?? wanted;
          try {
            const parsed = await store.request<Block[]>('markdown', {
              text: wanted.source,
              streaming: wanted.streaming,
            });
            if (state.mounted && wanted === state.wanted) setBlocks((old) => shareBlocks(old, parsed));
          } catch {
            if (state.mounted && wanted === state.wanted) setBlocks(null);
          }
        } while (wanted !== state.wanted && state.mounted);
      } finally {
        state.parsing = false;
      }
    })();
  }, [store, source, streaming, active]);

  useLayoutEffect(layout, [layout, blocks]);
  return blocks;
}

/** Markdown that is always drawn: the changelog. */
export function Markdown({
  source,
  path,
  className,
  ...props
}: { source: string; path: string; className?: string } & React.ComponentProps<'div'>) {
  const blocks = useMarkdown(source, false);
  return (
    <div className={cn('markdown', className)} {...props}>
      {blocks ? <ChatBlocks blocks={blocks} path={path} /> : source}
    </div>
  );
}
