import { cn } from 'cn';
import { ClipboardIcon, HandIcon, OctagonXIcon, PencilIcon, PuzzleIcon, TerminalIcon } from 'lucide-react';
import { useState } from 'react';
import { Hint } from '@/components/hint';
import { InlineNote } from '@/components/inline-note';
import { Spinner } from '@/components/spinner';
import { StatusMark } from '@/components/status-mark';
import { Button } from '@/components/ui/button';
import { DropdownMenuItem } from '@/components/ui/dropdown-menu';
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/components/ui/select';
import { Switch } from '@/components/ui/switch';
import { Confirmation } from './confirm';
import { Actions, Cell, Fold, Line, Pane, Quiet, Section } from './form';
import { AddMenu, EmptyList, MoreMenu, Notice, type Way } from './list';
import { ServerEditorSheet, ServerImportSheet } from './server-sheets';
import { useSettings, useSettingsStore } from './store';
import type { SelectedServer, ServerRow, Servers, ServerTool } from './types';

const ways: Way[] = [
  {
    id: 'servers-paste',
    icon: ClipboardIcon,
    name: 'Paste from Clipboard',
    note: 'JSON from a README, or a command line',
    command: 'settings.servers.paste',
  },
  {
    id: 'servers-copy-prompt',
    icon: TerminalIcon,
    name: 'Use a Coding Agent',
    note: 'Copies a prompt for Claude Code or Codex',
    command: 'settings.servers.copyAgentPrompt',
  },
  {
    id: 'servers-add',
    icon: PencilIcon,
    name: 'Fill In a Form…',
    note: 'A name, a command and its arguments',
    command: 'settings.servers.add',
  },
];

/** Why a server failed, what it wrote before it did, and what can be done about it. */
function Failure({ row }: { row: ServerRow }) {
  const store = useSettingsStore();
  return (
    <div className="flex flex-col gap-2">
      {row.failureReason ? (
        <p data-testid="server-failure" className="text-sm select-text">
          {row.failureReason}
        </p>
      ) : null}
      {row.errorOutput ? (
        <Hint text="The last lines the server wrote to its error stream. They are not saved." side="top" align="start">
          <pre
            data-testid="server-error-output"
            tabIndex={0}
            className="max-h-40 overflow-auto rounded-md border bg-code px-2.5 py-2 font-mono text-xs whitespace-pre-wrap text-code-foreground select-text"
          >
            {row.errorOutput}
          </pre>
        </Hint>
      ) : null}
      <Actions>
        {row.usable ? (
          <Button
            variant="outline"
            size="sm"
            data-testid="server-try-again"
            onClick={() => void store.act('settings.servers.tryAgain', { id: row.id })}
          >
            Try Again
          </Button>
        ) : null}
        <Hint text="Copy the reason, the command and the error output, to paste to a coding agent">
          <Button
            variant="outline"
            size="sm"
            data-testid="server-copy-details"
            onClick={() => void store.act('settings.servers.copyDetails', { id: row.id })}
          >
            Copy Details
          </Button>
        </Hint>
      </Actions>
    </div>
  );
}

/** One of a server's tools: its name, what it does, whether it asks and whether it is offered. */
function Tool({ server, tool, options }: { server: string; tool: ServerTool; options: Servers['permissionOptions'] }) {
  const store = useSettingsStore();
  const note = useSettings((s) => s.servers.strings.toolsNote);
  return (
    <div data-testid="server-tool" data-id={tool.name} className="chrome flex min-h-8 items-center gap-3">
      <Hint
        side="top"
        align="start"
        text={
          <span className="flex flex-col gap-1">
            <span className="font-mono">{tool.name}</span>
            {tool.description ? <span className="opacity-80">{tool.description}</span> : null}
          </span>
        }
      >
        <span className="flex min-w-0 flex-1 items-baseline gap-2">
          <span
            className={cn(
              'max-w-2/3 shrink-0 truncate text-sm',
              !tool.title && 'font-mono text-mono',
              !tool.offered && 'text-muted-foreground'
            )}
          >
            {tool.title ?? tool.name}
          </span>
          <span className="truncate text-xs text-muted-foreground">{tool.description}</span>
        </span>
      </Hint>
      <Select
        value={tool.permission}
        disabled={!tool.offered}
        onValueChange={(mode) =>
          void store.act('settings.servers.setToolPermission', { id: server, tool: tool.name, mode })
        }
      >
        <SelectTrigger
          size="sm"
          aria-label={'Permission for ' + tool.name}
          data-testid="server-tool-permission"
          className="w-30 font-normal"
        >
          <SelectValue />
        </SelectTrigger>
        <SelectContent align="end">
          {options.map((option) => (
            <SelectItem key={option.id} value={option.id} data-testid="server-tool-permission-option" data-id={option.id}>
              {option.label}
            </SelectItem>
          ))}
        </SelectContent>
      </Select>
      <Hint around text={note}>
        <Switch
          size="sm"
          aria-label={'Offer ' + tool.name}
          data-testid="server-tool-offered"
          checked={tool.offered}
          onCheckedChange={(on) => void store.act('settings.servers.setToolOffered', { id: server, tool: tool.name, on })}
        />
      </Hint>
    </div>
  );
}

/** What an opened server has: its tools first, then how it is started, then what can be done to it. */
function Detail({ server, options, failed }: { server: SelectedServer; options: Servers['permissionOptions']; failed: boolean }) {
  const store = useSettingsStore();
  return (
    <div data-testid="server-detail" data-id={server.id} className="flex flex-col gap-3">
      <div data-testid="server-tools" className="flex flex-col empty:hidden">
        {/* One that failed has said why above, and how to try it again. */}
        {server.toolsMessage && !failed ? <Quiet data-testid="server-tools-message">{server.toolsMessage}</Quiet> : null}
        {server.tools.map((tool) => (
          <Tool key={tool.name} server={server.id} tool={tool} options={options} />
        ))}
      </div>
      {server.unlisted.length ? (
        <div data-testid="server-unlisted" className="flex flex-col">
          <h3 className="text-xs text-muted-foreground">{server.unlistedHeading}</h3>
          {server.unlisted.map((name) => (
            <div key={name} data-id={name} className="flex min-h-8 items-center justify-between gap-4">
              <span className="min-w-0 truncate font-mono text-mono select-text">{name}</span>
              <Hint text="Ask again before this tool is called">
                <Button
                  variant="ghost"
                  size="sm"
                  data-testid="server-unlisted-revoke"
                  onClick={() =>
                    void store.act('settings.servers.setToolPermission', { id: server.id, tool: name, mode: 'ask' })
                  }
                >
                  Revoke
                </Button>
              </Hint>
            </div>
          ))}
        </div>
      ) : null}
      <div className="flex flex-col border-t pt-2">
        <Line label="Command" words>
          <p className="flex flex-wrap gap-x-2 font-mono text-mono select-text">
            {/* A program's whole path has no spaces to break at. */}
            <span data-testid="server-command" className="break-all">
              {server.command}
            </span>
            {server.arguments.map((argument, index) => (
              <span key={index} data-testid="server-argument" className="break-all text-muted-foreground">
                {argument}
              </span>
            ))}
          </p>
        </Line>
        {server.variableNames.length ? (
          <Line label="Environment" words>
            <p data-testid="server-variables" className="font-mono text-mono text-muted-foreground select-text">
              {server.variableNames.join(', ')}
            </p>
          </Line>
        ) : null}
        {server.contextCost ? (
          <Line label="Context" words>
            <Quiet data-testid="server-context-cost">{server.contextCost}</Quiet>
          </Line>
        ) : null}
        {server.statistics ? (
          <Line label="Calls" words>
            <Quiet data-testid="server-statistics">{server.statistics}</Quiet>
          </Line>
        ) : null}
      </div>
      {server.splitNote ? (
        <Quiet data-testid="server-split-note" className="text-xs">
          {server.splitNote}
        </Quiet>
      ) : null}
      <Actions>
        <Button
          variant="outline"
          size="sm"
          data-testid="server-edit"
          onClick={() => void store.act('settings.servers.edit', { id: server.id })}
        >
          Edit…
        </Button>
        {/* One that failed has Try Again above, which does the same. */}
        {failed ? null : (
          <Hint text="Start the server and ask for its tools. No tool is called.">
            <Button
              variant="outline"
              size="sm"
              data-testid="server-test"
              disabled={!server.canTest}
              onClick={() => void store.act('settings.servers.test', { id: server.id })}
            >
              {server.testLabel}
            </Button>
          </Hint>
        )}
        {server.testing ? <Spinner label="Testing" /> : null}
        <span className="flex-1" />
        <Button
          variant="ghost"
          size="sm"
          data-testid="server-remove"
          className="text-destructive hover:text-destructive"
          onClick={() => void store.act('settings.servers.remove', { id: server.id })}
        >
          Remove…
        </Button>
      </Actions>
    </div>
  );
}

function Server({
  row,
  open,
  onToggle,
  servers,
}: {
  row: ServerRow;
  open: boolean;
  onToggle: () => void;
  servers: Servers;
}) {
  const store = useSettingsStore();
  const failed = row.state === 'failed';
  const selected = servers.selected;
  return (
    <Fold
      data-testid="server-row"
      data-id={row.id}
      data-status={row.state}
      open={open}
      onToggle={onToggle}
      lead={<StatusMark kind={row.state} />}
      name={<span className={cn('truncate', !row.enabled && row.usable && 'text-muted-foreground')}>{row.name}</span>}
      detail={
        <>
          <span data-testid="server-status" className={cn('shrink-0', failed && 'text-destructive')}>
            {row.statusText}
          </span>
          {/* Why, without opening it: cut at the end of the line, and whole inside. */}
          {!open && row.failureReason ? <span className="truncate">{row.failureReason}</span> : null}
        </>
      }
      controls={
        row.usable ? (
          <>
            {row.state === 'starting' ? <Spinner label="Starting" /> : null}
            <Hint around text="A server that is switched off is never started">
              <Switch
                size="sm"
                aria-label={'Use ' + row.name}
                data-testid="server-enabled"
                checked={row.enabled}
                onCheckedChange={(on) => void store.act('settings.servers.setEnabled', { id: row.id, on })}
              />
            </Hint>
          </>
        ) : null
      }
    >
      {failed ? <Failure row={row} /> : null}
      {row.changeNotice ? (
        <InlineNote icon={HandIcon} data-testid="server-change-notice">
          {row.changeNotice}
        </InlineNote>
      ) : null}
      {selected?.id === row.id ? (
        <Detail server={selected} options={servers.permissionOptions} failed={failed} />
      ) : null}
    </Fold>
  );
}

export function ServersTab({ title }: { title: string }) {
  const store = useSettingsStore();
  const servers = useSettings((s) => s.servers);
  const { strings } = servers;
  const asked = servers.removal;
  // The app keeps which server is open. One it cannot start has nothing there to open but
  // its reason, so that is kept here.
  const [unusable, setUnusable] = useState<string>();
  const toggle = (row: ServerRow, open: boolean) => {
    if (!row.usable) setUnusable(open ? undefined : row.id);
    else void store.act('settings.servers.select', open ? {} : { id: row.id });
  };
  return (
    <Pane
      title={title}
      data-testid="servers"
      actions={
        <>
          {servers.isEmpty ? null : <AddMenu ways={ways} data-testid="servers-add-menu" />}
          <MoreMenu label="The file mcp.json" path={servers.filePath} data-testid="servers-more">
            <DropdownMenuItem
              data-testid="servers-reveal-file"
              onSelect={() => void store.act('settings.servers.revealFile')}
            >
              Reveal mcp.json in Finder
            </DropdownMenuItem>
            <DropdownMenuItem data-testid="servers-copy-path" onSelect={() => void store.act('settings.servers.copyPath')}>
              Copy Path
            </DropdownMenuItem>
          </MoreMenu>
        </>
      }
    >
      {servers.notice ? <Notice data-testid="servers-notice">{servers.notice}</Notice> : null}
      <Section data-testid="servers-list" aria-label={title} footer={strings.explanation}>
        {servers.fileProblem ? (
          <Cell data-testid="servers-file-problem" role="alert" className="flex flex-col gap-1.5 bg-destructive-subtle">
            <p className="flex items-center gap-1.5 text-sm font-semibold text-destructive">
              <OctagonXIcon className="size-4 shrink-0" aria-hidden />
              {strings.fileProblemTitle}
            </p>
            <p className="text-sm select-text">{servers.fileProblem}</p>
            <p className="text-xs text-muted-foreground select-text">{strings.fileProblemAdvice}</p>
            <Actions className="pt-1">
              <Button
                variant="outline"
                size="sm"
                data-testid="servers-reveal-file"
                onClick={() => void store.act('settings.servers.revealFile')}
              >
                Reveal mcp.json in Finder
              </Button>
            </Actions>
          </Cell>
        ) : null}
        {servers.error ? (
          <Cell>
            <InlineNote data-testid="servers-error" role="alert">
              {servers.error}
            </InlineNote>
          </Cell>
        ) : null}
        {servers.rows.map((row) => {
          const open = row.usable ? row.selected : unusable === row.id;
          return <Server key={row.id} row={row} open={open} onToggle={() => toggle(row, open)} servers={servers} />;
        })}
        {servers.isEmpty ? (
          <EmptyList
            data-testid="servers-setup"
            icon={PuzzleIcon}
            headline={strings.emptyMessage}
            note={strings.setupNote}
            ways={ways}
          />
        ) : null}
      </Section>
      <ServerEditorSheet editor={servers.editor} strings={strings} />
      <ServerImportSheet sheet={servers.import} strings={strings} />
      <Confirmation
        name="server-removal"
        question={asked ? { title: asked.title, message: asked.message, confirm: 'Remove Server' } : undefined}
        confirm="settings.servers.confirmRemoval"
        cancel="settings.servers.cancelRemoval"
      />
    </Pane>
  );
}
