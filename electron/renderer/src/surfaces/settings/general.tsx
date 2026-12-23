import { Segmented } from '@/components/segmented';
import { Switch } from '@/components/ui/switch';
import { Pane, Row, Section } from './form';
import { useSettings, useSettingsStore } from './store';

export function GeneralTab({ title }: { title: string }) {
  const store = useSettingsStore();
  const general = useSettings((s) => s.general);
  return (
    <Pane title={title} data-testid="general">
      <Section>
        <Row label="Appearance">
          <Segmented
            label="Appearance"
            data-testid="general-appearance"
            value={general.appearance}
            options={general.appearanceOptions}
            onChange={(value) => void store.act('settings.general.setAppearance', { value })}
          />
        </Row>
        <Row label="New chats start as" description="Also changes when you choose a mode in a saved chat.">
          <Segmented
            label="New chats start as"
            data-testid="general-default-mode"
            value={general.defaultSessionType}
            options={general.sessionTypeOptions}
            onChange={(value) => void store.act('settings.general.setDefaultSessionType', { value })}
          />
        </Row>
        <Row label="Show LocalAgent in the menu bar" htmlFor="general-menu-bar">
          <Switch
            id="general-menu-bar"
            data-testid="general-menu-bar"
            checked={general.showMenuBarIcon}
            onCheckedChange={(on) => void store.act('settings.general.setShowMenuBarIcon', { on })}
          />
        </Row>
      </Section>
      <Section title="Responses">
        <Row label="Show speed and token counts" htmlFor="general-stats-line">
          <Switch
            id="general-stats-line"
            data-testid="general-stats-line"
            checked={general.showStatsLine}
            onCheckedChange={(on) => void store.act('settings.general.setShowStatsLine', { on })}
          />
        </Row>
        <Row
          label="Show thinking as it arrives"
          htmlFor="general-display-thinking"
          description="It folds away when the answer starts, and opens again with a click."
        >
          <Switch
            id="general-display-thinking"
            data-testid="general-display-thinking"
            checked={general.displayThinking}
            onCheckedChange={(on) => void store.act('settings.general.setDisplayThinking', { on })}
          />
        </Row>
        <Row
          label="Show HTML as a page"
          htmlFor="general-render-html"
          description="Runs its scripts in a sandbox with no network. Otherwise it is shown as code."
        >
          <Switch
            id="general-render-html"
            data-testid="general-render-html"
            checked={general.renderHTML}
            onCheckedChange={(on) => void store.act('settings.general.setRenderHTML', { on })}
          />
        </Row>
      </Section>
    </Pane>
  );
}
