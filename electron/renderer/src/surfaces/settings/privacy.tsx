import { Spinner } from '@/components/spinner';
import { Button } from '@/components/ui/button';
import { Confirmation } from './confirm';
import { Pane, Section } from './form';
import { useSettings, useSettingsStore } from './store';

export function PrivacyTab({ title }: { title: string }) {
  const store = useSettingsStore();
  const privacy = useSettings((s) => s.privacy);
  const asked = privacy.confirmation;
  return (
    <Pane title={title} data-testid="privacy">
      <Section
        footer={
          privacy.statusMessage || privacy.deleting ? (
            <p data-testid="privacy-status" role="status" className="flex items-center gap-1.5">
              {privacy.deleting ? <Spinner label="Deleting" /> : null}
              {privacy.statusMessage}
            </p>
          ) : null
        }
      >
        {privacy.actions.map((action) => (
          <div
            key={action.id}
            data-testid="privacy-action"
            data-id={action.id}
            className="flex min-h-12 items-center gap-6 px-4 py-2.5"
          >
            <p className="min-w-0 flex-1 text-sm select-text">{action.explanation}</p>
            <Button
              variant="destructive-outline"
              data-testid="privacy-delete"
              disabled={privacy.deleting}
              className="chrome"
              onClick={() => void store.act('settings.privacy.request', { action: action.id })}
            >
              {action.buttonTitle}
            </Button>
          </div>
        ))}
      </Section>
      <Confirmation
        name="privacy-confirmation"
        question={asked ? { title: asked.title, message: asked.message, confirm: asked.confirmLabel } : undefined}
        confirm="settings.privacy.confirm"
        cancel="settings.privacy.cancel"
        busy={privacy.deleting}
      />
    </Pane>
  );
}
