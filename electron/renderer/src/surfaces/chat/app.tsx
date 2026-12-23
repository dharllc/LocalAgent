import { cn } from 'cn';
import { UploadIcon, XIcon } from 'lucide-react';
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import { flushSync } from 'react-dom';
import { IconButton } from '@/components/icon-button';
import { Notice } from '@/components/notice';
import { TooltipProvider } from '@/components/ui/tooltip';
import type { Bridge } from '@/lib/bridge';
import { hasBlockingOverlay } from '@/lib/native-overlays';
import { setAppearance } from '@/lib/theme';
import { Changelog } from './changelog';
import { Composer, Failure } from './composer';
import { Confirmations } from './confirmations';
import { EmptyState, StartNote } from './empty-state';
import { EnvironmentContext, useEnvironment, type ChatEnvironment, type HTMLDisplay } from './env';
import { InspectorContent, InspectorResizer, inspectorWidth } from './inspector';
import { createOverlayLayout } from './layout';
import { createPictures } from './pictures';
import { Sidebar, sidebarWidth } from './sidebar';
import { pendingPermission } from './state';
import { ChatContext, useChat, useChatStore, useChatView, type ChatStore } from './store';
import { Toolbar } from './toolbar';
import { TraceBanner } from './trace';
import { Transcript } from './transcript';
import type { FullToolImage, FullToolVideo } from './types';
import { createVideos } from './videos';

const isFileDrag = (event: DragEvent) => Boolean(event.dataTransfer?.types.includes('Files'));

function StorageBanner() {
  const store = useChatStore();
  const error = useChat((s) => s.storageError);
  if (!error) return null;
  return (
    <div className="overflow-hidden [scrollbar-gutter:stable_both-edges]">
      <div className="mx-auto w-full max-w-[800px] px-6 pt-2">
        <Notice
          tone="error"
          data-testid="banner-storage"
          actions={
            <IconButton label="Dismiss" size="icon-sm" onClick={() => void store.act('dismissStorage')}>
              <XIcon />
            </IconButton>
          }
        >
          {error}
        </Notice>
      </div>
    </div>
  );
}

// Runs after every frame of the chat is on the page: stay at the end of a reply that
// is still arriving, put the native views where their slots now are, and bring a new
// permission prompt into view.
function AfterEachFrame({ quiet }: { quiet: boolean }) {
  const env = useEnvironment();
  const snapshot = useChatView((view) => view.snapshot);
  const lastPrompt = useRef<string | undefined>(undefined);
  useLayoutEffect(() => {
    if (!snapshot) return;
    env.layout();
    const prompt = pendingPermission(snapshot);
    if (prompt === lastPrompt.current) return;
    lastPrompt.current = prompt;
    if (prompt && !quiet)
      [...document.querySelectorAll<HTMLElement>('[data-permission]')]
        .find((node) => node.dataset.permission === prompt)
        ?.scrollIntoView({ block: 'nearest' });
  }, [env, snapshot, quiet]);
  return null;
}

function Workspace({ api }: { api: Bridge }) {
  const store = useChatStore();
  const anonymous = useChat((s) => s.anonymous);
  const appearance = useChat((s) => s.appearance);
  const title = useChat((s) => s.title);
  const emptyState = useChat((s) => s.emptyState);
  const fresh = emptyState === 'freshChat';
  // The inspector belongs to an agent chat: the app sends what it shows only for one.
  const inspectorOpen = useChat((s) => Boolean(s.inspector) && s.inspectorOpen);
  const [sidebarCollapsed, setSidebarCollapsed] = useState(false);
  const [changelogOpen, setChangelogOpen] = useState(false);
  const [pickerOpen, setPickerOpen] = useState(false);
  const [dropping, setDropping] = useState(false);
  // The toolbar has an edge only while something is scrolled away under it.
  const [scrolled, setScrolled] = useState(false);
  const [inspectorSize, setInspectorSize] = useState(inspectorWidth.ideal);
  const [sidebarSize, setSidebarSize] = useState(sidebarWidth.ideal);
  const draft = useRef<HTMLTextAreaElement>(null);
  const scroll = useRef<HTMLDivElement>(null);
  const messages = useRef<HTMLDivElement>(null);
  const search = useRef<HTMLInputElement>(null);
  // What the functions below need to know at the moment they run.
  const now = useRef({ changelogOpen, dropping, pickerOpen, pinned: true });
  Object.assign(now.current, { changelogOpen, dropping, pickerOpen });

  const env = useMemo<ChatEnvironment>(() => {
    const followResize = () => {
      const area = scroll.current;
      if (area && now.current.pinned && !now.current.changelogOpen) area.scrollTop = area.scrollHeight;
    };
    const overlays = createOverlayLayout({
      request: store.request,
      obscured: () => now.current.changelogOpen || now.current.dropping,
      followResize,
    });
    return {
      overlays,
      htmlChoices: new Map<string, HTMLDisplay>(),
      openCalls: new Set<string>(),
      openRuns: new Map<string, boolean>(),
      // Asked of the app by id, for this window's chat only; never a path or an address.
      pictures: createPictures((id) =>
        store.request<FullToolImage | null>('toolImage', { id, expectedChatID: store.getView().snapshot?.chatID })
      ),
      videos: createVideos((id) =>
        store.request<FullToolVideo | null>('toolVideo', { id, expectedChatID: store.getView().snapshot?.chatID })
      ),
      draft,
      scroll,
      focusDraft: () => draft.current?.focus(),
      pin: () => {
        now.current.pinned = true;
      },
      following: () => now.current.pinned,
      layout: () => {
        followResize();
        overlays.schedule();
      },
      openSettings: (tab) => void store.openWindow('aux.settings', tab ? { tab } : {}),
      // The app is told what to show first; then Settings is opened on that tab.
      openServerSettings: (id?: string) => {
        void store.act('serverSettings', id ? { id } : {});
        void store.openWindow('aux.settings', { tab: 'servers', ...(id ? { serverID: id } : {}) });
      },
      openSkillSettings: (name?: string) => {
        void store.act('skillSettings', name ? { name } : {});
        void store.openWindow('aux.settings', { tab: 'skills' });
      },
      openChangelog: () => {
        setPickerOpen(false);
        setChangelogOpen(true);
      },
    };
  }, [store]);

  // The app opens and closes its own picker model with the popover, except when the
  // popover closes because a model was chosen: choosing closes it there already.
  const changePicker = useCallback(
    (open: boolean, remember = true) => {
      if (open === now.current.pickerOpen) return;
      now.current.pickerOpen = open;
      setPickerOpen(open);
      if (open) void store.act('pickerOpen');
      else if (remember) void store.act('pickerClose');
    },
    [store]
  );

  const back = useCallback(() => {
    flushSync(() => setChangelogOpen(false));
    env.focusDraft();
  }, [env]);

  useLayoutEffect(() => {
    setAppearance(appearance, anonymous);
    document.title = anonymous ? 'Zero Retention Chat' : title;
  }, [appearance, anonymous, title]);

  useEffect(
    () =>
      env.overlays.attach({
        scroll: scroll.current as HTMLDivElement,
        messages: messages.current as HTMLDivElement,
      }),
    [env]
  );

  useEffect(
    () => env.overlays.schedule(),
    [env, changelogOpen, dropping, sidebarCollapsed, sidebarSize, inspectorOpen, inspectorSize]
  );

  useEffect(
    () =>
      store.onChatChange(() => {
        env.htmlChoices.clear();
        env.openCalls.clear();
        env.openRuns.clear();
        env.pictures.clear();
        env.videos.clear();
        env.overlays.reset();
        now.current.pinned = true;
        now.current.pickerOpen = false;
        setPickerOpen(false);
      }),
    [store, env]
  );

  // Commands from the app's menus, and what the native page views report.
  useEffect(
    () =>
      api.onCommand((name, args = {}) => {
        if (name === 'pageLayout') {
          env.overlays.result(String(args.id), args.height, args.failed);
          return;
        }
        if (name === 'pageScroll') {
          scroll.current?.scrollBy({ top: Number(args.top) || 0, left: Number(args.left) || 0 });
          return;
        }
        const snapshot = store.getView().snapshot;
        if (!snapshot) return;
        if (name === 'changelog') {
          env.openChangelog();
          return;
        }
        if (
          now.current.changelogOpen &&
          ['chooseModel', 'searchChats', 'toggleInspector', 'returnToChat'].includes(name)
        )
          back();
        if (name === 'chooseModel') changePicker(!now.current.pickerOpen);
        if (name === 'searchChats' && !snapshot.anonymous) {
          flushSync(() => setSidebarCollapsed(false));
          search.current?.focus();
          search.current?.select();
        }
        if (name === 'toggleSidebar' && !snapshot.anonymous) setSidebarCollapsed((collapsed) => !collapsed);
        // View > Show or Hide Inspector (Option-Command-I). Only an agent chat has one.
        if (name === 'toggleInspector' && snapshot.inspector)
          void store.act('setInspector', { open: !snapshot.inspectorOpen });
        if (name === 'stop') void store.act('stop');
        // Chat > Copy Trace: copies the chat this window shows at once, named now.
        if (name === 'copyTrace' && snapshot.trace && !snapshot.trace.busy)
          void store.act('copyTrace', { id: snapshot.chatID });
      }),
    [api, store, env, back, changePicker]
  );

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      // A popover, menu or dialog that is open has the keyboard, Escape included.
      if (event.isComposing || hasBlockingOverlay()) return;
      const snapshot = store.getView().snapshot;
      if (now.current.changelogOpen) {
        if (event.key === 'Escape') back();
        return;
      }
      if (!snapshot) return;
      const prompt = pendingPermission(snapshot);
      if (prompt && (event.key === 'Escape' || (event.key === 'Enter' && event.metaKey))) {
        event.preventDefault();
        void store.act('answerPermission', {
          id: prompt,
          decision: event.key === 'Escape' ? 'deny' : 'allowOnce',
        });
        return;
      }
      // The memory question above the composer: Escape is its Cancel.
      if (event.key === 'Escape' && snapshot.memory) {
        event.preventDefault();
        void store.act('cancelMemory');
        return;
      }
      if (event.key === 'Escape' && snapshot.editingID) {
        event.preventDefault();
        void store.act('cancelEdit');
      }
    };

    // Command-V with files, or a picture and no text, attaches them.
    const onPaste = (event: ClipboardEvent) => {
      const target = event.target as HTMLElement | null;
      if (!store.getView().snapshot || now.current.changelogOpen || hasBlockingOverlay()) return;
      if (target?.tagName === 'INPUT') return;
      const clip = event.clipboardData;
      if (!clip) return;
      const text = clip.getData('text/plain');
      const file = clip.files.length > 0 || clip.getData('text/uri-list').startsWith('file:');
      if (!file && text) return;
      event.preventDefault();
      const field = target?.closest?.('textarea');
      void store.act<boolean>('pasteFiles').then((attached) => {
        if (attached || !text || !field?.isConnected) return;
        field.setRangeText(text, field.selectionStart, field.selectionEnd, 'end');
        field.dispatchEvent(new Event('input', { bubbles: true }));
      });
    };

    let depth = 0;
    const onDragEnter = (event: DragEvent) => {
      if (!isFileDrag(event) || now.current.changelogOpen) return;
      event.preventDefault();
      depth++;
      setDropping(true);
    };
    const onDragOver = (event: DragEvent) => {
      if (!isFileDrag(event)) return;
      event.preventDefault();
      if (event.dataTransfer) event.dataTransfer.dropEffect = now.current.changelogOpen ? 'none' : 'copy';
    };
    const onDragLeave = (event: DragEvent) => {
      if (isFileDrag(event) && !(depth = Math.max(0, depth - 1))) setDropping(false);
    };
    const onDrop = (event: DragEvent) => {
      if (!isFileDrag(event)) return;
      event.preventDefault();
      depth = 0;
      setDropping(false);
      const snapshot = store.getView().snapshot;
      if (!now.current.changelogOpen && snapshot?.canAttach && event.dataTransfer) {
        api
          .attachFiles([...event.dataTransfer.files], Boolean(snapshot.editingID), snapshot.chatID)
          .then(store.refresh)
          .catch(store.failure);
      }
    };

    document.addEventListener('keydown', onKeyDown);
    document.addEventListener('paste', onPaste);
    document.addEventListener('dragenter', onDragEnter);
    document.addEventListener('dragover', onDragOver);
    document.addEventListener('dragleave', onDragLeave);
    document.addEventListener('drop', onDrop);
    return () => {
      document.removeEventListener('keydown', onKeyDown);
      document.removeEventListener('paste', onPaste);
      document.removeEventListener('dragenter', onDragEnter);
      document.removeEventListener('dragover', onDragOver);
      document.removeEventListener('dragleave', onDragLeave);
      document.removeEventListener('drop', onDrop);
    };
  }, [api, store, back]);

  return (
    <EnvironmentContext value={env}>
      <div data-testid="workspace" hidden={changelogOpen} className="flex h-full">
        {anonymous ? null : (
          <Sidebar hidden={sidebarCollapsed} search={search} width={sidebarSize} onResize={setSidebarSize} />
        )}
        <main className="flex min-w-0 flex-1 flex-col">
          <Toolbar
            sidebar={!anonymous && !sidebarCollapsed}
            edge={scrolled}
            onToggleSidebar={() => setSidebarCollapsed((collapsed) => !collapsed)}
          />
          <div className="@container/body relative flex min-h-0 flex-1">
            <div data-testid="conversation" className="flex min-w-0 flex-1 flex-col">
              <StorageBanner />
              <TraceBanner />
              <div
                ref={scroll}
                data-testid="transcript"
                role="region"
                aria-label="Conversation transcript"
                tabIndex={-1}
                // A chat that has not started has its composer in the middle of the window, where
                // it is begun; with the first message it goes to the foot of the conversation. It
                // is the same composer in the same place in the page, so nothing typed is lost.
                className={cn(
                  'min-h-0 overflow-y-auto outline-none [scrollbar-gutter:stable_both-edges]',
                  fresh ? 'shrink basis-[38%]' : 'flex-1'
                )}
                onScroll={(event) => {
                  const area = event.currentTarget;
                  now.current.pinned = area.scrollHeight - area.scrollTop - area.clientHeight <= 24;
                  setScrolled(area.scrollTop > 0);
                }}
              >
                {emptyState ? <EmptyState kind={emptyState} /> : null}
                <Transcript messagesRef={messages} />
              </div>
              {/* The same gutter as the transcript, so the two columns line up beside a scroll bar. */}
              <div className="shrink-0 overflow-hidden [scrollbar-gutter:stable_both-edges]">
                <Composer pickerOpen={pickerOpen} onPickerOpenChange={changePicker} />
              </div>
              {fresh ? <StartNote /> : null}
            </div>
            {/* Beside the conversation; over its right edge when the window is too narrow for both. */}
            <aside
              data-testid="inspector"
              data-native-cover=""
              aria-label="Chat inspector"
              hidden={!inspectorOpen}
              style={{ width: inspectorSize }}
              className="relative max-w-[85%] shrink-0 border-l border-sidebar-border bg-sidebar text-sidebar-foreground @max-[620px]/body:absolute @max-[620px]/body:inset-y-0 @max-[620px]/body:right-0 @max-[620px]/body:z-10 @max-[620px]/body:shadow-lg"
            >
              <InspectorResizer width={inspectorSize} onResize={setInspectorSize} />
              {inspectorOpen ? <InspectorContent /> : null}
            </aside>
          </div>
        </main>
      </div>
      {changelogOpen ? <Changelog onBack={back} /> : null}
      {dropping ? (
        <div
          data-testid="drop-overlay"
          className="chrome pointer-events-none fixed inset-2 z-40 flex flex-col items-center justify-center gap-2 rounded-xl border-2 border-dashed border-primary bg-background/90 text-base font-medium text-primary"
        >
          <UploadIcon className="size-6" aria-hidden />
          Drop files to attach
        </div>
      ) : null}
      <Confirmations />
      <AfterEachFrame quiet={changelogOpen} />
    </EnvironmentContext>
  );
}

function Startup() {
  const failed = useChatView((view) => view.failed);
  return <div className="flex h-full items-end p-6">{failed ? <Failure /> : null}</div>;
}

export function App({ store, api }: { store: ChatStore; api: Bridge }) {
  const ready = useSyncExternalStore(store.subscribe, () => Boolean(store.getView().snapshot));
  useEffect(() => store.start(), [store]);
  return (
    <ChatContext value={store}>
      <TooltipProvider delayDuration={500} skipDelayDuration={300}>
        {ready ? <Workspace api={api} /> : <Startup />}
      </TooltipProvider>
    </ChatContext>
  );
}
