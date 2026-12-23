import { useMemo } from 'react';
import { Blocks, MarkdownHostContext, type MarkdownHost } from '@/components/markdown';
import type { Block } from '@/lib/markdown';
import { useSettingsStore } from './store';

// A skill's instructions, drawn by the same blocks as a chat's answers. This window can
// copy a code block (the main process puts it on the clipboard); it opens no links,
// which need the confirmation a chat asks, so a link is its words with its address on
// hover; and HTML is always code, as a skill's file has no page.
export function SkillMarkdown({ blocks, name }: { blocks: Block[]; name: string }) {
  const store = useSettingsStore();
  const host = useMemo<MarkdownHost>(
    () => ({ copy: (text) => store.request('settings.copyText', { text }) }),
    [store]
  );
  return (
    <MarkdownHostContext value={host}>
      <div data-testid="skill-markdown" className="markdown compact select-text">
        <Blocks blocks={blocks} path={'skill/' + name} />
      </div>
    </MarkdownHostContext>
  );
}
