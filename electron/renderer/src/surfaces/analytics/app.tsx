import { ChartLineIcon, ListFilterIcon, TriangleAlertIcon } from 'lucide-react';
import { useEffect, useLayoutEffect, useSyncExternalStore } from 'react';
import { EmptyState } from '@/components/empty-state';
import { FailureNotice } from '@/components/notice';
import { Button } from '@/components/ui/button';
import { TooltipProvider } from '@/components/ui/tooltip';
import { setAppearance } from '@/lib/theme';
import { Dashboard } from './dashboard';
import { FilterBar } from './filters';
import { AnalyticsContext, useAnalytics, useAnalyticsStore, useAnalyticsView, type AnalyticsStore } from './store';

function Failure() {
  const store = useAnalyticsStore();
  return (
    <div className="px-5 pt-3">
      <FailureNotice
        data-testid="banner-failure"
        onDismiss={store.dismissFailure}
        onRetry={() => {
          store.dismissFailure();
          store.refresh();
        }}
      />
    </div>
  );
}

function Content() {
  const store = useAnalyticsStore();
  const state = useAnalytics((s) => s.state);
  const readFailure = useAnalytics((s) => s.readFailure);
  switch (state) {
    case 'failed':
      return (
        <EmptyState
          icon={TriangleAlertIcon}
          title="Analytics Unavailable"
          description={readFailure}
          data-testid="state-failed"
        />
      );
    case 'empty':
      return (
        <EmptyState
          icon={ChartLineIcon}
          title="No Responses Yet"
          description="Local metrics cover all chats, including zero retention chats. They record times, models, token counts and tool categories without conversation text."
          data-testid="state-empty"
        />
      );
    case 'noMatches':
      return (
        <EmptyState
          icon={ListFilterIcon}
          title="No Matching Responses"
          description="Nothing was recorded for this date range, model and origin."
          data-testid="state-no-matches"
          actions={
            <Button data-testid="state-reset" onClick={() => void store.act('analytics.resetFilters')}>
              Show All Responses
            </Button>
          }
        />
      );
    case 'content':
      return <Dashboard />;
    default:
      // Still reading: the window stays as it is until there is something to say.
      return null;
  }
}

function Window() {
  const appearance = useAnalytics((s) => s.appearance);
  const state = useAnalytics((s) => s.state);
  const failed = useAnalyticsView((view) => view.failed);
  useLayoutEffect(() => setAppearance(appearance), [appearance]);
  return (
    <div data-testid="analytics" data-state={state} className="flex h-full flex-col">
      <FilterBar />
      {failed ? <Failure /> : null}
      <main
        data-testid="analytics-content"
        aria-busy={state === 'loading' || undefined}
        className="min-h-0 flex-1 overflow-y-auto"
      >
        <Content />
      </main>
    </div>
  );
}

// Before the first snapshot there is nothing to draw, unless it could not be read.
function Startup() {
  const failed = useAnalyticsView((view) => view.failed);
  return <div className="h-full">{failed ? <Failure /> : null}</div>;
}

export function App({ store }: { store: AnalyticsStore }) {
  const ready = useSyncExternalStore(store.subscribe, () => Boolean(store.getView().snapshot));
  useEffect(() => store.start(), [store]);
  return (
    <AnalyticsContext value={store}>
      <TooltipProvider delayDuration={500} skipDelayDuration={300}>
        {ready ? <Window /> : <Startup />}
      </TooltipProvider>
    </AnalyticsContext>
  );
}
