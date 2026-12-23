import { cn } from 'cn';
import { InlineNote } from '@/components/inline-note';
import { ResetButton, SettingField, SettingLine, SettingValue, settingGrid } from '@/components/setting-line';
import { Button } from '@/components/ui/button';
import { Checkbox } from '@/components/ui/checkbox';
import { Slider } from '@/components/ui/slider';
import { DigitsField, TextArea, useMoved } from './fields';
import { Line } from './form';
import { useSettings, useSettingsStore } from './store';
import type { SettingRow, SystemPrompt } from './types';

// The system prompt and the generation settings of what is open in Settings > Models: the
// defaults for every model, or one model. A setting is one line with one control, as in a
// chat's own settings: a number is off while its field is empty, and a slider that can be
// off is off at its lowest value.

const largestSeed = 18446744073709551615n;
const isSeed = (digits: string) => /^\d{1,20}$/.test(digits) && BigInt(digits) <= largestSeed;
const isCount = (digits: string) => /^\d{1,15}$/.test(digits);

function Prompt({ prompt }: { prompt: SystemPrompt }) {
  const store = useSettingsStore();
  return (
    <Line
      data-testid="generation-prompt"
      tall
      label={<span className={cn(prompt.overridden && 'font-semibold')}>System prompt</span>}
      htmlFor="generation-prompt-text"
      aside={
        prompt.overridden ? (
          <ResetButton
            tip="Go back to the inherited prompt"
            data-testid="generation-prompt-reset"
            onClick={() => void store.act('settings.generation.resetSystemPrompt')}
          />
        ) : null
      }
    >
      <div className="flex flex-col gap-1.5">
        <TextArea
          id="generation-prompt-text"
          data-testid="generation-prompt-text"
          value={prompt.text}
          placeholder={prompt.placeholder}
          disabled={prompt.off}
          className="max-h-60 min-h-14 overflow-y-auto"
          onText={(text) => void store.act('settings.generation.setSystemPrompt', { text }, 'prompt')}
        />
        {prompt.canTurnOff || prompt.overridden ? (
          <div className="chrome flex flex-wrap items-center justify-between gap-x-4 gap-y-1">
            {prompt.canTurnOff ? (
              <label className="flex items-center gap-2 text-sm">
                <Checkbox
                  data-testid="generation-prompt-off"
                  checked={prompt.off}
                  onCheckedChange={(on) => void store.act('settings.generation.setSystemPromptOff', { on: on === true })}
                />
                {prompt.offLabel}
              </label>
            ) : null}
            <p data-testid="generation-prompt-status" className="text-xs text-muted-foreground">
              {prompt.status}
            </p>
          </div>
        ) : null}
      </div>
    </Line>
  );
}

function Control({ row }: { row: SettingRow }) {
  const store = useSettingsStore();
  const off = row.optional === true && !row.on;
  const lowest = Number(row.min);
  // A slider follows the pointer; the app's answer catches up with it.
  const [shown, move] = useMoved(off && row.control === 'slider' ? lowest : row.value);
  const set = (value: number | string) =>
    void store.act('settings.generation.setValue', { setting: row.id, value }, 'value:' + row.id);
  const turnOff = () =>
    void store.act('settings.generation.setEnabled', { setting: row.id, on: false }, 'value:' + row.id);
  if (row.control === 'slider')
    return (
      <>
        <Slider
          aria-label={row.title}
          data-testid="generation-slider"
          min={row.min}
          max={row.max}
          step={row.step}
          value={[Number(shown)]}
          onValueChange={([value]) => {
            move(value);
            if (row.optional && value <= lowest) turnOff();
            else set(value);
          }}
        />
        <SettingValue data-testid="generation-value">{row.valueLabel}</SettingValue>
      </>
    );
  const seed = row.control === 'seed';
  return (
    <SettingField unit={seed ? undefined : 'tokens'}>
      <DigitsField
        aria-label={row.title}
        data-testid="generation-number"
        value={off ? '' : String(row.value)}
        // What an empty field means, in the app's words: "No limit", "Random".
        placeholder={off ? row.valueLabel : undefined}
        disabled={off && row.canTurnOn === false}
        accepts={(digits) => (digits === '' ? row.optional === true : seed ? isSeed(digits) : isCount(digits))}
        // A seed is too large for a JavaScript number, and stays digits.
        onCommit={(digits) => (digits === '' ? turnOff() : set(seed ? digits : Number(digits)))}
      />
    </SettingField>
  );
}

export function GenerationForm() {
  const store = useSettingsStore();
  const generation = useSettings((s) => s.generation);
  const files = generation.modelDefaults;
  return (
    // A scope's fields are its own: another scope starts with fresh ones.
    <div key={generation.model ?? ''} data-testid="generation" data-id={generation.model} className="flex flex-col gap-2">
      <Prompt prompt={generation.systemPrompt} />
      <div className="flex flex-col">
        {generation.settings.map((row) => (
          <SettingLine
            key={row.id}
            data-testid="generation-setting"
            data-id={row.id}
            title={row.title}
            help={row.help}
            sourceLabel={row.sourceLabel}
            overridden={row.overridden}
            testids={{ source: 'generation-source', reset: 'generation-reset' }}
            onReset={() => void store.act('settings.generation.reset', { setting: row.id })}
          >
            <Control row={row} />
          </SettingLine>
        ))}
        {files?.length ? (
          <div data-testid="generation-model-defaults" className={cn(settingGrid, 'text-xs text-muted-foreground')}>
            <span className="col-span-2 truncate">From the model’s files</span>
            <span className="flex flex-wrap justify-end gap-x-3 pl-2 select-text">
              {files.map((row) => (
                <span key={row.title}>
                  {row.title} <span className="text-foreground tabular-nums">{row.value}</span>
                </span>
              ))}
            </span>
          </div>
        ) : null}
      </div>
      <div className="flex min-h-7 items-center gap-4">
        <div className="flex-1 text-xs text-muted-foreground select-text">
          <p data-testid="generation-explanation">{generation.explanation}</p>
          {generation.error ? (
            <InlineNote tone="error" data-testid="generation-error" role="alert">
              {generation.error}
            </InlineNote>
          ) : null}
        </div>
        {generation.canReset ? (
          <Button
            variant="outline"
            size="sm"
            data-testid="generation-reset-all"
            className="chrome"
            onClick={() => void store.act('settings.generation.resetAll')}
          >
            {generation.model === undefined ? 'Reset to App Defaults' : 'Remove These Settings'}
          </Button>
        ) : null}
      </div>
    </div>
  );
}
