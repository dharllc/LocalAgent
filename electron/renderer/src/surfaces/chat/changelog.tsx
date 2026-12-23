import { ChevronLeftIcon } from 'lucide-react';
import { useEffect, useRef, useState } from 'react';
import { Button } from '@/components/ui/button';
import { Markdown } from './markdown';
import { useChatStore } from './store';

// The version history, filling the window. The chat stays as it was underneath:
// its draft, and a reply that is still arriving.
export function Changelog({ onBack }: { onBack: () => void }) {
  const store = useChatStore();
  const back = useRef<HTMLButtonElement>(null);
  const [text, setText] = useState<string | null>(null);
  const [failed, setFailed] = useState(false);
  useEffect(() => {
    let current = true;
    store.request<string>('changelog').then(
      (changelog) => current && setText(changelog),
      () => current && setFailed(true)
    );
    back.current?.focus();
    return () => {
      current = false;
    };
  }, [store]);
  return (
    <section data-testid="changelog" aria-label="Changelog" className="flex h-full flex-col bg-background">
      <header className="chrome flex h-11 shrink-0 items-center border-b px-2">
        <Button ref={back} variant="ghost" data-testid="changelog-back" className="px-2 text-foreground" onClick={onBack}>
          <ChevronLeftIcon />
          Back to Chat
        </Button>
      </header>
      <div className="min-h-0 flex-1 overflow-y-auto">
        <article
          data-testid="changelog-text"
          className="mx-auto w-full max-w-[720px] px-8 py-10 select-text [&_.markdown>h1]:text-2xl [&_.markdown>h2]:mt-10 [&_.markdown>h2]:text-2xl"
        >
          {failed ? (
            <p className="text-muted-foreground">Changelog unavailable.</p>
          ) : text === null ? null : (
            <Markdown source={text} path="changelog" />
          )}
        </article>
      </div>
    </section>
  );
}
