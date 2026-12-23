import {
  BookIcon,
  HandIcon,
  PackageIcon,
  PuzzleIcon,
  SettingsIcon,
  TriangleAlertIcon,
  WrenchIcon,
  type LucideIcon,
} from 'lucide-react';
import { Tabs } from 'radix-ui';
import { useEffect, useLayoutEffect, useRef, useSyncExternalStore, type ComponentType } from 'react';
import { EmptyState } from '@/components/empty-state';
import { FailureNotice } from '@/components/notice';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { TooltipProvider } from '@/components/ui/tooltip';
import { setAppearance } from '@/lib/theme';
import { AgentTab } from './agent';
import { GeneralTab } from './general';
import { ModelsTab } from './models';
import { PrivacyTab } from './privacy';
import { ServersTab } from './servers';
import { SkillsTab } from './skills';
import { SettingsContext, useSettings, useSettingsStore, useSettingsView, type SettingsStore } from './store';
import type { TabID } from './types';

// The app names its sections; this window draws each and gives it a picture.
const sections: Record<TabID, { icon: LucideIcon; pane: ComponentType<{ title: string }> }> = {
  general: { icon: SettingsIcon, pane: GeneralTab },
  models: { icon: PackageIcon, pane: ModelsTab },
  agent: { icon: WrenchIcon, pane: AgentTab },
  servers: { icon: PuzzleIcon, pane: ServersTab },
  skills: { icon: BookIcon, pane: SkillsTab },
  privacy: { icon: HandIcon, pane: PrivacyTab },
};

function Failure() {
  const store = useSettingsStore();
  const failed = useSettingsView((view) => view.failed);
  if (!failed) return null;
  return (
    <div className="mx-auto w-full max-w-[720px] px-8 pt-4">
      <FailureNotice
        data-testid="settings-failure"
        onDismiss={store.dismissFailure}
        onRetry={() => {
          store.dismissFailure();
          store.refresh();
        }}
      />
    </div>
  );
}

// A list of sections down the left and the chosen one beside it. Only the chosen
// section is drawn: the app keeps a section's lists up to date while it is the one showing.
function Window() {
  const store = useSettingsStore();
  const tabs = useSettings((s) => s.tabs);
  const selected = useSettings((s) => s.selectedTab);
  const appearance = useSettings((s) => s.appearance);
  const version = useSettings((s) => s.version);
  const content = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => setAppearance(appearance), [appearance]);
  // Another section starts at its top.
  useLayoutEffect(() => {
    if (content.current) content.current.scrollTop = 0;
  }, [selected]);
  const current = tabs.find((tab) => tab.id === selected);
  const Pane = sections[selected]?.pane;
  return (
    <Tabs.Root
      orientation="vertical"
      // Chosen with a click or Return, not by the keyboard arriving: a chat can ask for a
      // section while this window is behind it, and focus coming back must not undo that.
      activationMode="manual"
      value={selected}
      onValueChange={(tab) => void store.act('settings.selectTab', { tab })}
      data-testid="settings"
      className="flex h-full"
    >
      <aside className="chrome flex w-52 shrink-0 flex-col border-r border-sidebar-border bg-sidebar text-sidebar-foreground">
        <Tabs.List aria-label="Settings" className="flex min-h-0 flex-1 flex-col gap-px overflow-y-auto p-2">
          {tabs.map((tab) => {
            const Icon = sections[tab.id]?.icon ?? SettingsIcon;
            return (
              <Tabs.Trigger
                key={tab.id}
                value={tab.id}
                data-testid="settings-tab"
                data-id={tab.id}
                className="flex h-7 shrink-0 items-center gap-2 rounded-md px-2 text-left text-sm hover:bg-sidebar-accent/60 data-[state=active]:bg-sidebar-accent data-[state=active]:font-medium data-[state=active]:text-sidebar-accent-foreground"
              >
                <Icon className="size-4 shrink-0 text-muted-foreground" aria-hidden />
                <span className="min-w-0 flex-1 truncate">{tab.title}</span>
                {tab.badge ? (
                  <Badge
                    variant="destructive"
                    size="sm"
                    data-testid="settings-tab-badge"
                    aria-label={tab.badge + ' failed'}
                    className="min-w-4 px-1 tabular-nums"
                  >
                    {tab.badge}
                  </Badge>
                ) : null}
              </Tabs.Trigger>
            );
          })}
        </Tabs.List>
        {/* Where the chat window's sidebar has its version, at the same height and inset. */}
        <div className="border-t border-sidebar-border p-2">
          <span data-testid="settings-version" className="flex h-6 items-center px-2 text-xs text-muted-foreground tabular-nums">
            v{version}
          </span>
        </div>
      </aside>
      <main ref={content} className="min-w-0 flex-1 overflow-y-auto [scrollbar-gutter:stable]">
        <Failure />
        <Tabs.Content value={selected} data-testid="settings-pane" data-id={selected} tabIndex={-1}>
          {Pane && current ? <Pane title={current.title} /> : null}
        </Tabs.Content>
      </main>
    </Tabs.Root>
  );
}

function Startup() {
  const store = useSettingsStore();
  const failed = useSettingsView((view) => view.failed);
  if (!failed) return null;
  return (
    <EmptyState
      data-testid="settings-unavailable"
      icon={TriangleAlertIcon}
      title="Settings could not be read."
      actions={
        <Button
          variant="outline"
          onClick={() => {
            store.dismissFailure();
            store.refresh();
          }}
        >
          Try Again
        </Button>
      }
    />
  );
}

export function App({ store }: { store: SettingsStore }) {
  const ready = useSyncExternalStore(store.subscribe, () => Boolean(store.getView().snapshot));
  useEffect(() => store.start(), [store]);
  return (
    <SettingsContext value={store}>
      <TooltipProvider delayDuration={500} skipDelayDuration={300}>
        {ready ? <Window /> : <Startup />}
      </TooltipProvider>
    </SettingsContext>
  );
}
