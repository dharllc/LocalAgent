import { memo, useLayoutEffect, useRef, useState } from 'react';
import { ArrowUp, Folder, Paperclip, ShieldCheck, Square, Terminal } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { IconButton } from '@/components/icon-button';
import { Segmented } from '@/components/segmented';
import { Spinner } from '@/components/spinner';
import { Textarea } from '@/components/ui/textarea';
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/components/ui/select';
import type { Action, Call, Chat, Library, Message, Mode } from './state';

type Submit = (request: Action) => Promise<boolean>;

export function Conversation({
  chat,
  library,
  pending,
  offline,
  submit,
}: {
  chat?: Chat;
  library: Library;
  pending: boolean;
  offline: boolean;
  submit: Submit;
}) {
  const [draft, setDraft] = useState('');
  const [type, setType] = useState<Mode>('chat');
  const [selected, setSelected] = useState('');
  const scroller = useRef<HTMLDivElement>(null);
  const following = useRef(true);
  // A failed read blocks actions, but the user can keep typing while we reconnect.
  const blocked = pending || offline;
  const models = library.models.filter((option) => type === 'chat' || option.tools);
  const model =
    models.find((option) => option.id === selected) ?? models.find((option) => option.selected) ?? models[0];
  const last = chat?.messages.at(-1);
  const waiting = last?.calls.some((call) => call.permission);
  const folder = chat ? chat.folder : type === 'agent' ? library.folder : undefined;

  useLayoutEffect(() => {
    const element = scroller.current;
    if (element && following.current) element.scrollTop = element.scrollHeight;
  }, [chat?.messages, chat?.footer]);

  async function send() {
    if (blocked || chat?.busy || !draft.trim()) return;
    following.current = true;
    const ok =
      chat && last
        ? await submit({ action: 'reply', id: chat.id, after: last.id, text: draft })
        : !chat && model && (await submit({ action: 'new', type, folder, model: model.id, text: draft }));
    if (ok) setDraft('');
  }

  return (
    <>
      <div
        ref={scroller}
        data-testid="phone-transcript"
        className="min-h-0 flex-1 overflow-y-auto px-5 py-4 select-text"
        onScroll={(e) => {
          const el = e.currentTarget;
          following.current = el.scrollHeight - el.clientHeight - el.scrollTop < 64;
        }}
      >
        {!chat && (
          <section className="space-y-5">
            <Segmented
              value={type}
              onChange={(value) => setType(value as Mode)}
              label="Session type"
              className="w-full rounded-xl p-1 [&_button]:h-10 [&_button]:flex-1 [&_button]:rounded-lg [&_button]:text-lg"
              options={[
                { id: 'chat', label: 'Chat', testid: 'phone-plain' },
                { id: 'agent', label: 'Agent', testid: 'phone-agent' },
              ]}
            />
            <div>
              <h2 className="mb-2 text-base font-medium text-muted-foreground">Model on your Mac</h2>
              {model ? (
                <Select value={model.id} onValueChange={setSelected}>
                  <SelectTrigger
                    aria-label="Model"
                    data-testid="phone-model"
                    className="w-full rounded-lg text-lg data-[size=default]:h-12"
                  >
                    <SelectValue />
                  </SelectTrigger>
                  <SelectContent>
                    {models.map((option) => (
                      <SelectItem
                        key={option.id}
                        value={option.id}
                        className="min-h-11 text-lg"
                        data-testid="phone-option"
                        data-id={option.id}
                      >
                        {option.name}
                      </SelectItem>
                    ))}
                  </SelectContent>
                </Select>
              ) : (
                <p className="text-warning">Enable a compatible model on your Mac first.</p>
              )}
            </div>
            <p className="pb-3 text-base text-muted-foreground">
              {type === 'agent'
                ? 'Uses the tools and permissions configured on your Mac, including Always Allow. Choose the default working folder on your Mac.'
                : 'This conversation will also appear in your saved chats on the Mac.'}
            </p>
          </section>
        )}
        {folder && (
          <p className="mb-4 flex items-start gap-2 rounded-lg bg-muted p-3 text-sm text-muted-foreground">
            <Folder className="size-4 shrink-0" />
            {folder}
          </p>
        )}
        {chat?.messages.map((row) => (
          <Row key={row.id} row={row} />
        ))}
        {chat &&
          last?.calls.map(
            (call) =>
              call.permission && (
                <Approval
                  key={call.id}
                  call={call}
                  pending={blocked}
                  answer={(decision) => void submit({ action: 'answer', id: chat.id, row: call.id, decision })}
                />
              )
          )}
        {chat && !waiting && (chat.footer || chat.busy) && (
          <p role="status" className="flex items-center gap-2 text-base text-muted-foreground">
            {chat.busy && <Spinner />}
            {chat.footer ?? 'Working on your Mac…'}
          </p>
        )}
      </div>
      <div className="border-t bg-background px-3 py-3">
        <div className="flex items-end gap-2 rounded-xl border border-input bg-card p-1.5">
          <Textarea
            data-testid="phone-message"
            aria-label="Message"
            placeholder="Message"
            rows={1}
            autoComplete="off"
            value={draft}
            maxLength={16000}
            onChange={(e) => setDraft(e.target.value)}
            disabled={pending}
            className="max-h-36 min-h-11 flex-1 border-0 bg-transparent py-2.5 text-lg"
          />
          {chat?.busy ? (
            <Button
              data-testid="phone-stop"
              variant="secondary"
              className="h-11 rounded-lg text-base"
              disabled={blocked || !chat.turn}
              onClick={() => chat.turn && void submit({ action: 'stop', id: chat.id, turn: chat.turn })}
            >
              <Square className="size-3 fill-current" />
              Stop
            </Button>
          ) : (
            <IconButton
              data-testid="phone-send"
              label="Send"
              variant="default"
              className="size-11 rounded-lg"
              disabled={blocked || !draft.trim() || !(chat ? last : model)}
              onClick={() => void send()}
            >
              <ArrowUp className="size-5" />
            </IconButton>
          )}
        </div>
      </div>
    </>
  );
}

const Row = memo(function Row({ row }: { row: Message }) {
  const mine = row.role === 'user';
  return (
    <article
      className={
        mine ? 'mb-5 ml-auto w-fit max-w-[90%] rounded-xl bg-bubble px-4 py-3 text-bubble-foreground' : 'mb-5'
      }
    >
      {row.attachments > 0 && (
        <p className="flex items-center gap-1 text-sm">
          <Paperclip className="size-4" />
          {row.attachments} attached
        </p>
      )}
      <div className="whitespace-pre-wrap">{row.text || row.placeholder}</div>
      {row.calls.map(
        (call) =>
          !call.permission && (
            <div key={call.id} className="my-2 flex items-center gap-2 rounded-lg bg-muted p-3 text-sm">
              <Terminal className="size-4 shrink-0" />
              <span className="min-w-0 flex-1">
                {call.name} {call.target}
              </span>
              <span className="text-muted-foreground">{call.status}</span>
            </div>
          )
      )}
      {(row.error || row.status === 'cancelled') && (
        <p className="text-base text-muted-foreground">{row.error ?? 'Stopped'}</p>
      )}
    </article>
  );
});

function Approval({
  call,
  pending,
  answer,
}: {
  call: Call;
  pending: boolean;
  answer: (choice: 'deny' | 'allowOnce') => void;
}) {
  const prompt = call.permission!;
  return (
    <section className="space-y-3 rounded-xl border border-warning/50 p-4" data-testid="phone-prompt">
      <h2 className="flex items-center gap-2 font-semibold text-warning">
        <ShieldCheck className="size-5" />
        {prompt.title}
      </h2>
      <div className="text-base">
        {prompt.server && <p>{prompt.server}</p>}
        {prompt.folder && prompt.folder !== prompt.subject && <p>{prompt.folder}</p>}
        <p className="font-medium">{prompt.subject}</p>
        <p className="text-muted-foreground">{prompt.summary}</p>
      </div>
      <pre
        dir="ltr"
        className="max-h-72 overflow-auto rounded-lg bg-code p-3 font-mono text-mono whitespace-pre-wrap text-code-foreground"
      >
        {prompt.lines
          ? prompt.lines.map((line, i) => (
              <span
                key={i}
                className={
                  line.kind === 'added' ? 'text-success' : line.kind === 'removed' ? 'text-destructive' : ''
                }
              >
                {line.text}
                {'\n'}
              </span>
            ))
          : prompt.detail}
      </pre>
      {prompt.files?.map((file) => (
        <p key={file} className="text-base">
          {file}
        </p>
      ))}
      {prompt.truncatedNotice && <p className="text-base text-warning">{prompt.truncatedNotice}</p>}
      {prompt.caution && <p className="text-base text-warning">{prompt.caution}</p>}
      <div className="flex gap-3">
        <Button
          variant="outline"
          data-testid="phone-deny"
          className="h-11 flex-1 rounded-lg text-base"
          disabled={pending}
          onClick={() => answer('deny')}
        >
          {prompt.denyLabel}
        </Button>
        <Button
          data-testid="phone-allow"
          className="h-11 flex-1 rounded-lg text-base"
          disabled={pending}
          onClick={() => answer('allowOnce')}
        >
          {prompt.allowOnceLabel}
        </Button>
      </div>
    </section>
  );
}
