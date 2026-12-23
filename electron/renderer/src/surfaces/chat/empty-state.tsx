import { FolderIcon, PackageIcon } from 'lucide-react';
import { EmptyState as Empty } from '@/components/empty-state';
import { Segmented } from '@/components/segmented';
import { Button } from '@/components/ui/button';
import { useEnvironment } from './env';
import { useChat, useChatStore } from './store';
import type { NoModels } from './types';

// No usable models: where the app looks, and how to get one.
function NoModelsPage({ info }: { info: NoModels | undefined }) {
  const store = useChatStore();
  const env = useEnvironment();
  if (info?.disabledNotice) {
    return (
      <Empty
        data-testid="empty-state"
        data-kind="noModels"
        icon={PackageIcon}
        title="No chat models enabled"
        description={info.disabledNotice}
      >
        <Button variant="outline" data-testid="empty-model-settings" onClick={() => env.openSettings('models')}>
          Model Settings…
        </Button>
      </Empty>
    );
  }
  return (
    <Empty
      data-testid="empty-state"
      data-kind="noModels"
      icon={PackageIcon}
      title="No models found"
      description="LocalAgent runs MLX models that are already on this Mac. It does not download them. It looks in:"
    >
      <ul className="flex flex-col gap-1 text-left">
        {(info?.folders ?? []).map((folder) => (
          <li key={folder} data-testid="empty-model-folder" className="flex items-start gap-2 font-mono text-mono">
            <FolderIcon className="mt-0.5 size-3.5 shrink-0 text-muted-foreground" aria-hidden />
            <span className="break-all select-text">{folder}</span>
          </li>
        ))}
      </ul>
      <p className="text-sm text-muted-foreground">Download one with the Hugging Face tools, for example:</p>
      {info ? (
        <pre
          data-testid="empty-model-command"
          className="max-w-full overflow-x-auto rounded-md border bg-code px-3 py-2 font-mono text-mono text-code-foreground select-text"
        >
          {info.exampleCommand}
        </pre>
      ) : null}
      <div className="chrome flex gap-2 pt-1">
        <Button variant="outline" data-testid="empty-check-again" onClick={() => void store.act('refreshModels')}>
          Check Again
        </Button>
        <Button variant="outline" data-testid="empty-model-folders" onClick={() => env.openSettings('models')}>
          Model Folders…
        </Button>
      </div>
    </Empty>
  );
}

/**
 * Over the composer of a chat that has not started: what kind of chat it is, which is all
 * there is to decide here. Where an agent works and what it may use are on the composer.
 */
function StartPage() {
  const store = useChatStore();
  const type = useChat((s) => s.sessionType);
  const types = useChat((s) => s.sessionTypes);
  const anonymous = useChat((s) => s.anonymous);
  return (
    <section
      data-testid="empty-state"
      data-kind="freshChat"
      className="chrome mx-auto flex min-h-full w-full flex-col items-center justify-end gap-4 px-6 pt-2 pb-5 text-center"
    >
      <h1 className="text-xl font-semibold tracking-tight">{anonymous ? 'Zero retention chat' : 'New chat'}</h1>
      <Segmented
        label="Session type"
        value={type}
        options={types.map((choice) => ({ id: choice.type, label: choice.label, testid: 'empty-session-' + choice.type }))}
        onChange={(value) => void store.act('sessionType', { type: value })}
      />
    </section>
  );
}

/** Under that composer: one sentence on what this kind of chat does. */
export function StartNote() {
  const explanation = useChat((s) => s.explanation);
  return (
    <div className="min-h-0 flex-1 overflow-y-auto">
      <p
        data-testid="empty-explanation"
        className="mx-auto max-w-[560px] px-6 pb-4 text-center text-sm text-balance text-muted-foreground"
      >
        {explanation}
      </p>
    </div>
  );
}

// Where the conversation will be. The app says which page: no models to chat with, or a
// chat that has not started.
export function EmptyState({ kind }: { kind: 'noModels' | 'freshChat' }) {
  const noModels = useChat((s) => s.noModels);
  return kind === 'noModels' ? <NoModelsPage info={noModels} /> : <StartPage />;
}
