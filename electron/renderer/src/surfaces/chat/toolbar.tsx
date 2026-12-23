import { cn } from 'cn';
import { EyeOffIcon, FileDiffIcon, PanelLeftIcon, SettingsIcon, SlidersHorizontalIcon, SquarePenIcon } from 'lucide-react';
import { useRef } from 'react';
import { Hint } from '@/components/hint';
import { IconButton } from '@/components/icon-button';
import { Badge } from '@/components/ui/badge';
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/popover';
import { useEnvironment } from './env';
import { GenerationSettings } from './generation-settings';
import { useChat, useChatStore } from './store';
import type { ChatSettings } from './types';

// This chat's own system prompt and generation settings. The app holds whether they are
// open, and sends them only while they are.
function ChatSettingsButton() {
  const store = useChatStore();
  const env = useEnvironment();
  const overridden = useChat((s) => s.hasChatSettings);
  const settings = useChat((s) => (s.chatSettingsOpen ? s.chatSettings : undefined));
  // What was shown stays in place while the panel closes.
  const lastSettings = useRef<ChatSettings | undefined>(undefined);
  if (settings) lastSettings.current = settings;
  const show = (open: boolean) => void store.act('chatSettings', { open });
  return (
    <Popover open={Boolean(settings)} onOpenChange={show}>
      <PopoverTrigger asChild>
        <IconButton
          label="System prompt, response length and sampling for this chat"
          data-testid="generation-button"
          data-overridden={overridden || undefined}
          className="relative"
        >
          <SlidersHorizontalIcon />
          {overridden ? (
            <span
              role="img"
              aria-label="This chat has its own settings"
              className="absolute top-1 right-1 size-1.5 rounded-full bg-primary"
            />
          ) : null}
        </IconButton>
      </PopoverTrigger>
      <PopoverContent
        align="end"
        aria-label="Generation settings for this chat"
        data-testid="chat-settings"
        className="flex w-[min(440px,calc(100vw-1rem))] flex-col overflow-hidden p-0"
      >
        {lastSettings.current ? (
          <GenerationSettings
            settings={lastSettings.current}
            onDefaults={() => {
              // Default and per-model settings are with the models in Settings.
              show(false);
              env.openSettings('models');
            }}
          />
        ) : null}
      </PopoverContent>
    </Popover>
  );
}

/**
 * The line over the conversation: the panes at its two sides, and this chat's own settings.
 * What a message is sent with is on the composer; the app's own windows are in the sidebar,
 * and here only while there is none.
 */
export function Toolbar({
  sidebar,
  edge = false,
  onToggleSidebar,
}: {
  sidebar: boolean;
  /** The conversation is scrolled away under it. */
  edge?: boolean;
  onToggleSidebar: () => void;
}) {
  const store = useChatStore();
  const env = useEnvironment();
  const anonymous = useChat((s) => s.anonymous);
  const agent = useChat((s) => s.sessionType === 'agent');
  const inspectorOpen = useChat((s) => s.inspectorOpen);
  const changed = useChat((s) => s.inspector?.changedFiles.length ?? 0);
  return (
    <header
      data-testid="toolbar"
      aria-label="Chat toolbar"
      className={cn(
        'chrome flex h-10 shrink-0 items-center gap-1 border-b px-2 transition-colors',
        !edge && 'border-transparent'
      )}
    >
      {anonymous ? (
        <Hint text="Closing this window discards the conversation. Local usage metrics remain.">
          <Badge variant="secondary" data-testid="anonymous-badge" className="ml-1 gap-1 text-primary">
            <EyeOffIcon />
            Zero retention
          </Badge>
        </Hint>
      ) : (
        <>
          <IconButton label="Show or hide sidebar" hint="⌃⌘S" data-testid="sidebar-toggle" onClick={onToggleSidebar}>
            <PanelLeftIcon />
          </IconButton>
          {sidebar ? null : (
            <IconButton
              label="New Chat"
              data-testid="toolbar-new-chat"
              onClick={() => {
                void store.act('newChat');
                env.focusDraft();
              }}
            >
              <SquarePenIcon />
            </IconButton>
          )}
        </>
      )}
      <div className="flex-1" />
      {sidebar ? null : (
        <IconButton label="Settings" hint="⌘," data-testid="toolbar-settings" onClick={() => env.openSettings()}>
          <SettingsIcon />
        </IconButton>
      )}
      <ChatSettingsButton />
      {/* There once a file has changed, or the pane is open: View > Show Inspector opens it at any time. */}
      {agent && (changed || inspectorOpen) ? (
        <IconButton
          label="Show or hide the files this chat changed"
          hint="⌥⌘I"
          size="default"
          data-testid="inspector-button"
          aria-pressed={Boolean(inspectorOpen)}
          className="px-1.5 tabular-nums has-[>svg]:px-1.5"
          onClick={() => void store.act('setInspector', { open: !inspectorOpen })}
        >
          <FileDiffIcon />
          {changed ? <span data-testid="inspector-count">{changed}</span> : null}
        </IconButton>
      ) : null}
    </header>
  );
}
