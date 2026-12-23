import { useEffect, useRef, useState } from 'react';
import {
  ChevronLeft,
  ChevronRight,
  CircleCheck,
  Clock3,
  Laptop,
  MessageSquare,
  Play,
  Plus,
  Search,
  ShieldCheck,
  Terminal,
} from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { TooltipProvider } from '@/components/ui/tooltip';
import { ConfirmDialog } from '@/components/confirm-dialog';
import { Segmented } from '@/components/segmented';
import { Spinner } from '@/components/spinner';
import { Conversation } from './conversation';
import {
  AccessError,
  Conflict,
  merge,
  type Action,
  type Activity,
  type Chat,
  type Client,
  type Library,
  type Task,
} from './state';
import './phone.css';

export function Phone({ client }: { client: Client }) {
  const [library, setLibrary] = useState<Library>();
  const [page, setPage] = useState('home');
  const [chat, setChat] = useState<Chat>();
  const [pairing, setPairing] = useState(false);
  const [pending, setPending] = useState(false);
  const [offline, setOffline] = useState(false);
  const [error, setError] = useState('');
  const [refresh, setRefresh] = useState(0);
  const [tab, setTab] = useState('chats');
  const activity = useRef<Activity | undefined>(undefined);
  const [alert, setAlert] = useState<{ id: string; label: string }>();
  const sending = useRef(false);
  const active = chat?.id === page ? chat : undefined;
  const viewing = page !== 'home' && page !== 'new';

  function go(next: string) {
    if (sending.current) return;
    setError('');
    setChat(undefined);
    setAlert(undefined);
    setPage(next);
  }

  function lock() {
    setChat(undefined);
    setPage('home');
    setLibrary(undefined);
    activity.current = undefined;
    setAlert(undefined);
    setPairing(true);
    setOffline(false);
    setError('');
  }

  function notify(next?: Activity) {
    const old = activity.current;
    activity.current = next;
    if (!next || !old) return;
    const waiting = next.waiting.find((id) => !old.waiting.includes(id));
    const ended = old.running.find((id) => !next.running.includes(id));
    if (waiting) setAlert({ id: waiting, label: 'Permission needed' });
    else if (ended) setAlert({ id: ended, label: 'Turn ended' });
  }

  useEffect(() => {
    if (!alert) return;
    const timer = setTimeout(() => setAlert(undefined), 5000);
    return () => clearTimeout(timer);
  }, [alert]);

  // One read at a time. Resume with a fresh baseline when iOS brings us back.
  // Only reads retry. A connection loss during a write leaves the result uncertain.
  useEffect(() => {
    if (pairing || pending || page === 'new') return;
    let cancelled = false;
    let timer: ReturnType<typeof setTimeout>;
    let previous: Chat | undefined;
    async function poll() {
      if (document.hidden || cancelled) return;
      let delay = 3500;
      try {
        if (viewing) {
          const update = await client.read(page, previous);
          if (cancelled) return;
          notify(update.activity);
          previous = merge(previous, update);
          if (previous?.id === page) setChat(previous);
          if (!previous || previous.busy) delay = 350;
        } else {
          const result = await client.list();
          if (cancelled) return;
          notify(result.activity);
          setLibrary(result);
        }
        setOffline(false);
      } catch (e) {
        if (cancelled) return;
        if (e instanceof AccessError) return lock();
        if (e instanceof Conflict) {
          setChat(undefined);
          setError('This chat is unavailable. Return to the list to refresh.');
          return;
        }
        setOffline(true);
      }
      timer = setTimeout(poll, delay);
    }
    const resume = () => setRefresh((n) => n + 1);
    document.addEventListener('visibilitychange', resume);
    window.addEventListener('online', resume);
    void poll();
    return () => {
      cancelled = true;
      clearTimeout(timer);
      document.removeEventListener('visibilitychange', resume);
      window.removeEventListener('online', resume);
    };
  }, [client, page, viewing, pairing, pending, refresh]);

  async function submit(action: Action | { action: 'pair'; code: string }) {
    if (sending.current) return false;
    sending.current = true;
    setPending(true);
    setError('');
    try {
      if (action.action === 'pair') {
        await client.pair(action.code);
        setPairing(false);
      } else {
        const response = await client.act(action);
        if ('error' in response) {
          setError(response.error);
          return false;
        }
        if (response.id !== page) {
          setChat(undefined);
          setPage(response.id);
        }
      }
      setOffline(false);
      return true;
    } catch (e) {
      if (action.action === 'pair') {
        setError('Could not pair. Check Tailscale and request a fresh code on your Mac.');
      } else if (e instanceof AccessError) lock();
      else if (e instanceof Conflict)
        setError('The Mac declined that action. Check the latest state before trying again.');
      else
        setError(
          'Connection interrupted. Check the chat list before trying again. Your action may have reached the Mac.'
        );
      return false;
    } finally {
      sending.current = false;
      setPending(false);
    }
  }

  return (
    <TooltipProvider>
      <main className="phone mx-auto flex max-w-2xl flex-col bg-background text-lg">
        {page !== 'home' && (
          <header className="flex min-h-16 items-center gap-2 border-b px-3">
            <Button
              variant="ghost"
              data-testid="phone-back"
              disabled={pending}
              onClick={() => go('home')}
              className="h-11 px-2 text-base text-primary"
            >
              <ChevronLeft />
              Back
            </Button>
            <div className="min-w-0 flex-1 pr-2">
              <h1 className="truncate font-semibold">
                {page === 'new' ? 'New session' : (active?.title ?? 'Chat')}
              </h1>
              <p className="truncate text-sm text-muted-foreground">{active?.model ?? 'LocalAgent'}</p>
            </div>
          </header>
        )}
        {alert && !offline && (
          <div
            role="status"
            className="flex min-h-11 items-center justify-between bg-info-subtle px-5 text-base text-info"
          >
            {alert.label}
            {alert.id !== page && (
              <Button
                variant="link"
                data-testid="phone-view-alert"
                className="h-11 text-base"
                onClick={() => go(alert.id)}
              >
                View chat
              </Button>
            )}
          </div>
        )}
        {offline && (
          <p role="status" className="bg-warning-subtle px-5 py-3 text-base text-warning">
            Reconnecting… Check that your Mac is awake, LocalAgent is open and Tailscale is connected.
          </p>
        )}
        {error && (
          <p role="alert" className="bg-destructive-subtle px-5 py-3 text-base text-destructive">
            {error}
          </p>
        )}
        {pairing ? (
          <Pair pending={pending} pair={(code) => submit({ action: 'pair', code })} />
        ) : !library || (viewing && !active) ? (
          !error && (
            <div className="m-auto flex items-center gap-2 text-base text-muted-foreground">
              <Spinner />
              Connecting to Mac…
            </div>
          )
        ) : page === 'home' ? (
          <Home
            library={library}
            go={go}
            tab={tab}
            changeTab={setTab}
            pending={pending || offline}
            run={(task) => void submit({ action: 'run', task })}
          />
        ) : (
          <Conversation
            key={page}
            chat={active}
            library={library}
            pending={pending}
            offline={offline}
            submit={submit}
          />
        )}
      </main>
    </TooltipProvider>
  );
}

function Pair({ pending, pair }: { pending: boolean; pair: (code: string) => void }) {
  const [code, setCode] = useState('');
  return (
    <section className="my-auto overflow-y-auto px-7 py-8" data-testid="phone-pair">
      <div className="mb-5 grid size-14 place-items-center rounded-xl bg-muted">
        <ShieldCheck className="size-7" />
      </div>
      <h1 className="mb-2 text-2xl font-semibold tracking-tight">Pair with your Mac</h1>
      <p className="mb-6 text-muted-foreground">
        Add this page to your Home Screen first. Open it there, then enter the code from LocalAgent → Remote
        Control on your Mac.
      </p>
      <form
        onSubmit={(e) => {
          e.preventDefault();
          if (code.length === 8) pair(code);
        }}
      >
        <Input
          aria-label="Pairing code"
          data-testid="phone-code"
          inputMode="numeric"
          autoComplete="one-time-code"
          value={code}
          placeholder="8-digit code"
          maxLength={8}
          className="h-14 rounded-xl text-center text-xl tracking-widest"
          onChange={(e) => setCode(e.target.value.replace(/\D/g, ''))}
        />
        <Button
          type="submit"
          data-testid="phone-connect"
          disabled={pending || code.length !== 8}
          className="mt-3 h-12 w-full rounded-xl text-lg"
        >
          Pair iPhone
        </Button>
      </form>
      <p className="mt-5 text-base text-muted-foreground">
        Only pair your own device. It can read saved chats and control agents.
      </p>
    </section>
  );
}

function Home({
  library,
  tab,
  changeTab,
  pending,
  go,
  run,
}: {
  library: Library;
  tab: string;
  changeTab: (v: string) => void;
  pending: boolean;
  go: (page: string) => void;
  run: (task: string) => void;
}) {
  const [query, setQuery] = useState('');
  const [confirm, setConfirm] = useState<Task>();
  const match = query.trim().toLocaleLowerCase();
  const groups = library.groups
    .map((group) => ({
      ...group,
      chats: group.chats.filter((chat) => chat.title.toLocaleLowerCase().includes(match)),
    }))
    .filter((group) => group.chats.length);
  return (
    <div className="flex min-h-0 flex-1 flex-col" data-testid="phone-home">
      <header className="flex items-center justify-between px-5 pt-5 pb-4">
        <div>
          <h1 className="text-2xl font-semibold tracking-tight">LocalAgent</h1>
          <p className="mt-1 flex items-center gap-1.5 text-sm text-muted-foreground">
            <Laptop className="size-4" />
            Your Mac
          </p>
        </div>
        <Button
          className="h-11 rounded-xl text-base"
          disabled={pending}
          onClick={() => go('new')}
          data-testid="phone-new"
        >
          <Plus />
          New chat
        </Button>
      </header>
      <Segmented
        label="Library"
        value={tab}
        onChange={changeTab}
        className="mx-5 w-auto rounded-xl p-1 [&_button]:h-10 [&_button]:flex-1 [&_button]:rounded-lg [&_button]:text-base"
        options={[
          { id: 'chats', label: 'Chats', testid: 'phone-chats' },
          { id: 'tasks', label: 'Tasks', testid: 'phone-tasks' },
        ]}
      />
      <div key={tab} className="min-h-0 flex-1 overflow-y-auto px-5 pt-4 pb-8">
        {tab === 'chats' ? (
          <>
            <div className="relative">
              <Search className="absolute top-3 left-3 size-5 text-muted-foreground" />
              <Input
                type="search"
                aria-label="Search titles"
                data-testid="phone-search"
                autoComplete="off"
                value={query}
                placeholder="Search saved chats"
                onChange={(e) => setQuery(e.target.value)}
                className="h-11 rounded-xl border-0 bg-muted pl-10 text-lg"
              />
            </div>
            {!groups.length && (
              <p className="py-12 text-center text-muted-foreground">
                {match ? 'No matching chats' : 'No saved chats yet'}
              </p>
            )}
            {groups.map((group) => (
              <section key={group.title}>
                <h2 className="mt-6 mb-1 text-sm font-semibold text-muted-foreground">{group.title}</h2>
                {group.chats.map((row) => (
                  <Button
                    key={row.id}
                    variant="ghost"
                    data-testid="phone-chat"
                    data-id={row.id}
                    className="h-auto min-h-16 w-full justify-start gap-3 rounded-none border-b px-0 py-3 text-left text-lg text-foreground"
                    onClick={() => go(row.id)}
                  >
                    <span className="grid size-9 shrink-0 place-items-center rounded-lg bg-muted text-muted-foreground">
                      {row.type === 'agent' ? (
                        <Terminal className="size-5" />
                      ) : (
                        <MessageSquare className="size-5" />
                      )}
                    </span>
                    <span className="min-w-0 flex-1">
                      <span className="block truncate">{row.title}</span>
                      {row.mark && (
                        <span
                          className={
                            'mt-0.5 flex items-center gap-1.5 text-sm ' +
                            (row.status === 'needsPermission'
                              ? 'text-warning'
                              : row.status === 'running'
                                ? 'text-info'
                                : 'text-success')
                          }
                        >
                          {row.status === 'needsPermission' ? (
                            <ShieldCheck />
                          ) : row.status === 'running' ? (
                            <Spinner />
                          ) : (
                            <CircleCheck />
                          )}
                          {row.mark}
                        </span>
                      )}
                    </span>
                    <ChevronRight className="text-muted-foreground" />
                  </Button>
                ))}
              </section>
            ))}
          </>
        ) : (
          <>
            <p className="py-2 text-base text-muted-foreground">
              Run a task configured on your Mac. Each run opens a saved chat.
            </p>
            {!library.tasks.length && <p className="mt-6 text-center">No scheduled tasks yet</p>}
            {library.tasks.map((task) => (
              <div key={task.id} className="flex items-center gap-3 border-b py-4">
                <Clock3 className="size-5 shrink-0 text-muted-foreground" />
                <div className="min-w-0 flex-1 font-medium">
                  {task.name}
                  <p className="text-sm font-normal text-muted-foreground">
                    {task.type === 'agent' ? 'Agent' : 'Chat'}
                  </p>
                </div>
                <Button
                  variant="outline"
                  className="h-11 rounded-lg text-base"
                  disabled={pending}
                  data-testid="phone-run"
                  data-id={task.id}
                  onClick={() => (task.chat ? go(task.chat) : setConfirm(task))}
                >
                  {task.chat ? (
                    'View run'
                  ) : (
                    <>
                      <Play />
                      Run
                    </>
                  )}
                </Button>
              </div>
            ))}
            <ConfirmDialog
              name="phone-confirm"
              question={
                confirm && {
                  title: 'Run ' + confirm.name + '?',
                  message:
                    'This starts a saved chat with the task’s current instructions and permissions on your Mac.',
                  confirm: 'Run now',
                }
              }
              busy={pending}
              onCancel={() => setConfirm(undefined)}
              onConfirm={() => {
                if (confirm) run(confirm.id);
                setConfirm(undefined);
              }}
            />
          </>
        )}
      </div>
    </div>
  );
}
