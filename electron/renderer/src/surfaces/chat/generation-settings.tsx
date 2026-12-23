import { cn } from 'cn';
import { useId, useLayoutEffect, useRef, useState, type RefObject } from 'react';
import { Hint } from '@/components/hint';
import { ResetButton, SettingField, SettingLine, SettingValue } from '@/components/setting-line';
import { Button } from '@/components/ui/button';
import { Checkbox } from '@/components/ui/checkbox';
import { Input } from '@/components/ui/input';
import { Slider } from '@/components/ui/slider';
import { Textarea } from '@/components/ui/textarea';
import { syncInput } from './env';
import { useChatStore, useChatView } from './store';
import type { ChatSettings, GenerationSetting, SystemPrompt } from './types';

// This chat's own system prompt and generation settings: what the toolbar's settings
// button opens. Nothing is kept here. Each control shows the value in effect, as the app
// says; a change is sent as it is made and applies from the next message. What the app
// made of it (a value kept in range, rounded) comes back in the next snapshot.
//
// A setting is one line with one control. One that can be off has no switch of its own: a
// number is off while its field is empty, and a slider at its lowest value.

/** Whole numbers only, with no separators: what the token fields take. */
export function wholeNumber(text: string): number | null {
  if (!/^\d+$/.test(text.trim())) return null;
  const value = Number(text.trim());
  return Number.isSafeInteger(value) ? value : null;
}

/** A seed is 64 bits wide, more than a number here can hold, so it travels as its digits. */
export function seedText(text: string): string | null {
  const digits = text.trim();
  if (!/^\d{1,20}$/.test(digits) || BigInt(digits) > 18446744073709551615n) return null;
  return BigInt(digits).toString();
}

// A field belongs to the user while it has the keyboard. What the app holds is written
// into it when it does not, and when the window has moved to another chat.
function useEchoedField(field: RefObject<HTMLTextAreaElement | HTMLInputElement | null>, value: string) {
  const store = useChatStore();
  const snapshot = useChatView((view) => view.snapshot);
  useLayoutEffect(() => {
    const node = field.current;
    if (!node || !snapshot) return;
    if (document.activeElement === node && node.dataset.chat === snapshot.chatID) return;
    syncInput(node, snapshot.chatID, value, store.canSync());
  }, [field, snapshot, value, store]);
}

// A slider shows where the user has put it until the app has answered with nothing of
// theirs still on its way: an older answer must not pull the thumb back mid-drag.
function useEchoedValue(value: number): [number, (next: number) => void] {
  const store = useChatStore();
  const snapshot = useChatView((view) => view.snapshot);
  const [moved, setMoved] = useState<number | null>(null);
  useLayoutEffect(() => {
    if (store.canSync()) setMoved(null);
  }, [snapshot, store]);
  return [moved ?? value, setMoved];
}

function SystemPromptField({ prompt }: { prompt: SystemPrompt }) {
  const store = useChatStore();
  const field = useRef<HTMLTextAreaElement>(null);
  const id = useId();
  useEchoedField(field, prompt.text);
  const change = (args: Record<string, unknown>) => void store.act('setSystemPrompt', args);
  // With no prompt anywhere there is none to turn off, and the empty field says so itself.
  const applies = prompt.overridden || prompt.canTurnOff;
  return (
    <section data-testid="system-prompt" className="flex flex-col gap-1.5">
      <div className="flex h-6 items-center gap-1">
        <label htmlFor={id} className={cn('text-sm', prompt.overridden && 'font-semibold')}>
          System prompt
        </label>
        {prompt.overridden ? (
          <ResetButton
            tip="Go back to the inherited prompt"
            data-testid="system-prompt-reset"
            onClick={() => change({ reset: true })}
          />
        ) : null}
      </div>
      <Textarea
        ref={field}
        id={id}
        data-testid="system-prompt-text"
        // The inherited prompt, dimmed, while this chat has none of its own.
        placeholder={prompt.placeholder}
        disabled={prompt.off}
        spellCheck={false}
        autoComplete="off"
        defaultValue=""
        className="field-sizing-content max-h-40 min-h-14 overflow-y-auto select-text"
        onInput={(event) => change({ text: event.currentTarget.value })}
      />
      {applies ? (
        <div className="chrome flex flex-wrap items-center justify-between gap-x-4 gap-y-1">
          {prompt.canTurnOff ? (
            <label className="flex items-center gap-2 text-sm">
              <Checkbox
                data-testid="system-prompt-off"
                checked={prompt.off}
                onCheckedChange={(checked) => change({ off: checked === true })}
              />
              {prompt.offLabel}
            </label>
          ) : null}
          <p data-testid="system-prompt-status" className="text-xs text-muted-foreground">
            {prompt.status}
          </p>
        </div>
      ) : null}
    </section>
  );
}

function NumberField({ row }: { row: GenerationSetting }) {
  const store = useChatStore();
  const field = useRef<HTMLInputElement>(null);
  const seed = row.control === 'optionalSeed';
  useEchoedField(field, row.on ? String(row.value) : '');
  const read = (text: string) => (seed ? seedText(text) : wholeNumber(text));
  return (
    <SettingField unit={row.unit}>
      <Input
        ref={field}
        type="text"
        inputMode="numeric"
        data-testid="setting-field"
        aria-label={row.title}
        autoComplete="off"
        spellCheck={false}
        defaultValue=""
        disabled={row.canTurnOn === false && !row.on}
        // What an empty field means, in the app's words: "No limit", "Random".
        placeholder={row.on ? undefined : row.valueLabel}
        className="select-text"
        onInput={(event) => {
          const text = event.currentTarget.value;
          if (!text.trim()) {
            void store.act('setChatSetting', { setting: row.id, on: false });
            return;
          }
          const value = read(text);
          // Anything that is not a number is not sent: the app would refuse it.
          if (value !== null) void store.act('setChatSetting', { setting: row.id, value });
        }}
        onKeyDown={(event) => {
          if (event.key === 'Enter') event.currentTarget.blur();
        }}
        // Left alone, the field says what the app holds: the number kept in range, or the
        // last one it accepted. Reading again writes that into it (useEchoedField).
        onBlur={store.refresh}
      />
    </SettingField>
  );
}

function SettingSlider({ row }: { row: GenerationSetting }) {
  const store = useChatStore();
  const optional = row.control === 'optionalSlider';
  const lowest = Number(row.min);
  const [value, setMoved] = useEchoedValue(optional && !row.on ? lowest : Number(row.value));
  return (
    <>
      <Slider
        data-testid="setting-slider"
        thumbLabel={row.title}
        min={row.min}
        max={row.max}
        step={row.step}
        value={[value]}
        onValueChange={([next]) => {
          setMoved(next);
          // A setting that can be off is off at its lowest value, where it changes nothing.
          void store.act(
            'setChatSetting',
            optional && next <= lowest ? { setting: row.id, on: false } : { setting: row.id, value: next }
          );
        }}
      />
      <SettingValue data-testid="setting-value">{row.valueLabel}</SettingValue>
    </>
  );
}

function SettingRow({ row }: { row: GenerationSetting }) {
  const store = useChatStore();
  return (
    <SettingLine
      data-testid="chat-setting"
      data-id={row.id}
      data-overridden={row.overridden}
      title={row.title}
      help={row.help}
      sourceLabel={row.sourceLabel}
      overridden={row.overridden}
      testids={{ source: 'setting-source', reset: 'setting-reset' }}
      onReset={() => void store.act('setChatSetting', { setting: row.id, reset: true })}
    >
      {row.control === 'slider' || row.control === 'optionalSlider' ? (
        <SettingSlider row={row} />
      ) : (
        <NumberField row={row} />
      )}
    </SettingLine>
  );
}

export function GenerationSettings({ settings, onDefaults }: { settings: ChatSettings; onDefaults: () => void }) {
  const store = useChatStore();
  return (
    <div className="flex max-h-[560px] min-h-0 flex-col">
      <div className="flex min-h-0 flex-col gap-3 overflow-y-auto p-4">
        <SystemPromptField prompt={settings.systemPrompt} />
        <div className="flex flex-col">
          {settings.settings.map((row) => (
            <SettingRow key={row.id} row={row} />
          ))}
        </div>
      </div>
      <footer className="chrome flex shrink-0 items-center justify-end gap-1 border-t p-1.5">
        {settings.canResetAll ? (
          <Hint text="Go back to the inherited values for everything in this chat">
            <Button variant="ghost" data-testid="chat-settings-reset-all" onClick={() => void store.act('resetChatSettings')}>
              Reset All
            </Button>
          </Hint>
        ) : null}
        <span className="flex-1" />
        <Hint text="What every chat starts from, and each model’s own settings (Settings > Models)">
          <Button variant="ghost" data-testid="chat-settings-defaults" onClick={onDefaults}>
            Defaults…
          </Button>
        </Hint>
      </footer>
    </div>
  );
}
