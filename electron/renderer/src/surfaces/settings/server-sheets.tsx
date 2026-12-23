import { CircleCheckIcon, CircleHelpIcon, CircleMinusIcon } from 'lucide-react';
import { useRef, type KeyboardEvent } from 'react';
import { IconButton } from '@/components/icon-button';
import { InlineNote } from '@/components/inline-note';
import { Button } from '@/components/ui/button';
import { TextArea, TextField } from './fields';
import { Fieldset, Sheet } from './sheet';
import { useSettingsStore } from './store';
import type { ServerEditor, ServerImport, ServerStrings } from './types';

/** Counts the times a sheet has opened, so that each opening starts with fields of its own. */
function useOpening(open: boolean) {
  const state = useRef({ open: false, count: 0 });
  if (open !== state.current.open) {
    if (open) state.current.count += 1;
    state.current.open = open;
  }
  return state.current.count;
}

/** Return, with nothing held that makes it a new line, and not on a button, which it presses. */
const isReturn = (event: KeyboardEvent) =>
  event.key === 'Enter' &&
  !event.shiftKey &&
  !event.altKey &&
  !event.nativeEvent.isComposing &&
  !(event.target as HTMLElement).closest('button');

// The form a server is added and edited with. Every field is the app's draft: a change
// is sent as it is typed, and what is wrong with the draft comes back in `message`.
export function ServerEditorSheet({ editor, strings }: { editor: ServerEditor | undefined; strings: ServerStrings }) {
  const store = useSettingsStore();
  const opening = useOpening(Boolean(editor));
  // The fields stay as they were while the sheet closes.
  const shown = useRef<ServerEditor | undefined>(undefined);
  if (editor) shown.current = editor;
  const last = shown.current;
  const act = (command: string, args: Record<string, unknown> = {}, key?: string) =>
    void store.act('settings.servers.editor.' + command, args, key);
  const save = () => act('save');
  const cancel = () => act('cancel');
  return (
    <Sheet
      key={opening}
      open={Boolean(editor)}
      onClose={cancel}
      data-testid="server-editor"
      title={last?.title}
      onKeyDown={(event) => {
        if (!isReturn(event)) return;
        event.preventDefault();
        save();
      }}
      footer={
        <>
          {last?.message ? (
            <InlineNote data-testid="server-editor-message" role="alert" className="mr-auto">
              {last.message}
            </InlineNote>
          ) : null}
          <Button variant="outline" data-testid="server-editor-cancel" onClick={cancel}>
            Cancel
          </Button>
          <Button data-testid="server-editor-save" onClick={save}>
            Save
          </Button>
        </>
      }
    >
      <Fieldset note={strings.commandNote + ' ' + strings.explanation}>
        <label className="grid grid-cols-[5rem_1fr] items-center gap-3">
          <span className="chrome text-sm font-medium">Name</span>
          <TextField
            data-testid="server-editor-name"
            value={last?.name ?? ''}
            onText={(text) => act('setName', { text }, 'name')}
          />
        </label>
        <label className="grid grid-cols-[5rem_1fr] items-center gap-3">
          <span className="chrome text-sm font-medium">Command</span>
          <TextField
            data-testid="server-editor-command"
            className="font-mono text-mono"
            placeholder={strings.commandExample}
            value={last?.command ?? ''}
            onText={(text) => act('setCommand', { text }, 'command')}
          />
        </label>
      </Fieldset>
      <Fieldset title="Arguments" note={strings.argumentsNote}>
        {last?.arguments.map((argument) => (
          <div key={argument.id} data-testid="server-editor-argument" data-id={argument.id} className="flex items-start gap-1">
            <TextArea
              aria-label="Argument"
              placeholder="Argument"
              rows={1}
              data-testid="server-editor-argument-text"
              className="min-h-7 py-1 font-mono text-mono"
              value={argument.text}
              onText={(text) => act('setArgument', { id: argument.id, text }, 'argument ' + argument.id)}
            />
            <IconButton
              label="Remove"
              tip="Remove this argument"
              data-testid="server-editor-argument-remove"
              onClick={() => act('removeArgument', { id: argument.id })}
            >
              <CircleMinusIcon />
            </IconButton>
          </div>
        ))}
        <Button
          variant="outline"
          size="sm"
          className="chrome self-start"
          data-testid="server-editor-add-argument"
          onClick={() => act('addArgument')}
        >
          Add Argument
        </Button>
      </Fieldset>
      <Fieldset title="Environment variables" note={strings.secretsNote}>
        {last?.variables.map((variable) => (
          <div key={variable.id} data-testid="server-editor-variable" data-id={variable.id} className="flex items-center gap-1">
            <TextField
              aria-label="Variable name"
              placeholder="NAME"
              data-testid="server-editor-variable-name"
              className="w-2/5 font-mono text-mono"
              value={variable.name}
              onText={(name) => act('setVariable', { id: variable.id, name }, 'variable name ' + variable.id)}
            />
            <TextField
              aria-label="Variable value"
              placeholder="value"
              data-testid="server-editor-variable-value"
              className="flex-1 font-mono text-mono"
              value={variable.value}
              onText={(value) => act('setVariable', { id: variable.id, value }, 'variable value ' + variable.id)}
            />
            <IconButton
              label="Remove"
              tip="Remove this variable"
              data-testid="server-editor-variable-remove"
              onClick={() => act('removeVariable', { id: variable.id })}
            >
              <CircleMinusIcon />
            </IconButton>
          </div>
        ))}
        <Button
          variant="outline"
          size="sm"
          className="chrome self-start"
          data-testid="server-editor-add-variable"
          onClick={() => act('addVariable')}
        >
          Add Variable
        </Button>
      </Fieldset>
    </Sheet>
  );
}

// What was pasted, and under it what the app understands it as. The app reads the
// clipboard; this only shows the text, which can be put right here before it is added.
export function ServerImportSheet({ sheet, strings }: { sheet: ServerImport | undefined; strings: ServerStrings }) {
  const store = useSettingsStore();
  const opening = useOpening(Boolean(sheet));
  const shown = useRef<ServerImport | undefined>(undefined);
  if (sheet) shown.current = sheet;
  const last = shown.current;
  const done = () => void store.act('settings.servers.import.done');
  const add = () => {
    // The app empties the text once it has been added: the field must be free to follow.
    if (document.activeElement instanceof HTMLTextAreaElement) document.activeElement.blur();
    if (sheet?.canAdd) void store.act('settings.servers.import.add');
  };
  const preview = last?.preview;
  return (
    <Sheet
      key={opening}
      open={Boolean(sheet)}
      onClose={done}
      data-testid="server-import"
      title="Add Pasted Servers"
      description={strings.importNote}
      onKeyDown={(event) => {
        // In the text, Return is a new line and ⌘Return adds.
        const typing = (event.target as HTMLElement).tagName === 'TEXTAREA';
        if (!isReturn(event) || (typing && !event.metaKey)) return;
        event.preventDefault();
        add();
      }}
      footer={
        <>
          <Button variant="outline" data-testid="server-import-done" onClick={done}>
            Done
          </Button>
          <Button data-testid="server-import-add" disabled={!last?.canAdd} onClick={add}>
            Add
          </Button>
        </>
      }
    >
      <p className="font-mono text-xs break-all text-muted-foreground select-text">{strings.importExample}</p>
      <TextArea
        aria-label="Pasted text"
        data-testid="server-import-text"
        className="h-28 min-h-28 shrink-0 overflow-y-auto font-mono text-mono [field-sizing:fixed]"
        value={last?.text ?? ''}
        onText={(text) => void store.act('settings.servers.import.setText', { text }, 'import-text')}
      />
      {preview ? (
        <div data-testid="server-import-preview" className="flex shrink-0 flex-col gap-2">
          <p className="flex items-start gap-1.5 text-sm">
            {preview.understood ? (
              <CircleCheckIcon className="mt-px size-4 shrink-0 text-success" aria-hidden />
            ) : (
              <CircleHelpIcon className="mt-px size-4 shrink-0 text-muted-foreground" aria-hidden />
            )}
            <span data-testid="server-import-summary" className="select-text">
              {preview.summary}
            </span>
          </p>
          {preview.servers.map((server) => (
            <div key={server.name} data-testid="server-import-server" className="flex flex-col gap-0.5 pl-5.5 select-text">
              <p className="text-sm font-semibold">
                {server.nameDerived ? server.name + ' (name made from the command)' : server.name}
              </p>
              <p className="font-mono text-xs break-all">{[server.command, ...server.arguments].join('  ')}</p>
              {server.variableNames.length ? (
                <p className="text-xs text-muted-foreground">Variables: {server.variableNames.join(', ')}</p>
              ) : null}
              {server.remark ? <p className="text-xs text-warning">{server.remark}</p> : null}
            </div>
          ))}
          {preview.skipped.map((skipped) => (
            <p key={skipped.name} data-testid="server-import-skipped" className="pl-5.5 text-xs text-muted-foreground select-text">
              {skipped.message}
            </p>
          ))}
        </div>
      ) : null}
      {last?.report ? (
        <div data-testid="server-import-report" role="status" className="flex flex-col gap-1 text-sm select-text">
          <p>{last.report.summary}</p>
          {last.report.notes.map((note, index) => (
            <p key={index} className="text-xs text-muted-foreground">
              {note}
            </p>
          ))}
        </div>
      ) : null}
      {last?.error ? (
        <InlineNote data-testid="server-import-error" role="alert">
          {last.error}
        </InlineNote>
      ) : null}
      <p className="text-xs text-muted-foreground select-text">{strings.explanation}</p>
    </Sheet>
  );
}
