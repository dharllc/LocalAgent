import { FolderIcon } from 'lucide-react';
import { Hint } from '@/components/hint';
import { InlineNote } from '@/components/inline-note';
import { MiddleTruncate } from '@/components/middle-truncate';
import { ResetButton } from '@/components/setting-line';
import { toolIcons } from '@/components/tool-icons';
import { Button } from '@/components/ui/button';
import { Switch } from '@/components/ui/switch';
import { DigitsField, useMoved } from './fields';
import { Cell, Pane, Quiet, Row, Section } from './form';
import { useSettings, useSettingsStore } from './store';
import type { MediaToolRow, ToolRow } from './types';

/** A tool on one line: what it does, the name the model calls it by, and whether it is offered. */
function Tool({
  tool,
  media,
  onSwitch,
}: {
  tool: ToolRow | MediaToolRow;
  /** The image and the video tool each have more to say: which model they use. */
  media?: 'image' | 'video';
  onSwitch: (on: boolean) => void;
}) {
  const id = 'agent-tool-' + tool.id;
  const [on, setOn] = useMoved(tool.on);
  const Icon = toolIcons[tool.id as keyof typeof toolIcons] ?? toolIcons.unknown;
  const needsModel = 'needsModel' in tool && tool.needsModel;
  return (
    <div data-testid={media ? `agent-${media}-tool` : 'agent-tool'} data-id={tool.id} className="flex flex-col px-4">
      <div className="chrome flex min-h-10 items-center gap-3">
        <Hint text={media && !needsModel ? tool.note : undefined} side="top" align="start">
          <label htmlFor={id} className="flex min-w-0 flex-1 items-center gap-2.5">
            <Icon className="size-4 shrink-0 text-muted-foreground" aria-hidden />
            <span className="truncate text-sm">{tool.summary}</span>
            <span className="font-mono text-xs text-muted-foreground">{tool.id}</span>
          </label>
        </Hint>
        {tool.note && !media ? <span className="text-xs text-muted-foreground">{tool.note}</span> : null}
        <Switch
          id={id}
          size="sm"
          data-testid="agent-tool-on"
          checked={on}
          onCheckedChange={(next) => {
            setOn(next);
            onSwitch(next);
          }}
        />
      </div>
      {needsModel ? (
        <InlineNote data-testid="agent-tool-needs-model" className="pb-2.5 pl-6.5">
          {tool.note}
        </InlineNote>
      ) : null}
    </div>
  );
}

export function AgentTab({ title }: { title: string }) {
  const store = useSettingsStore();
  const agent = useSettings((s) => s.agent);
  const steps = agent.stepLimit;
  return (
    <Pane title={title} data-testid="agent">
      <Section
        title="Tools"
        aside={
          agent.canResetTools ? (
            <Button
              variant="ghost"
              size="sm"
              data-testid="agent-reset-tools"
              onClick={() => void store.act('settings.agent.resetTools')}
            >
              Turn All On
            </Button>
          ) : null
        }
        footer="These choices apply from the next message. Always Allow in a folder covers file changes and commands. MCP tools have separate permissions."
      >
        {agent.tools.map((tool) => (
          <Tool
            key={tool.id}
            tool={tool}
            onSwitch={(on) => void store.act('settings.agent.setTool', { tool: tool.id, on })}
          />
        ))}
        {agent.imageTool ? (
          <Tool
            tool={agent.imageTool}
            media="image"
            onSwitch={(on) => void store.act('settings.agent.setImageTool', { on })}
          />
        ) : null}
        {agent.videoTool ? (
          <Tool
            tool={agent.videoTool}
            media="video"
            onSwitch={(on) => void store.act('settings.agent.setVideoTool', { on })}
          />
        ) : null}
        {agent.toolsNote ? (
          <Cell>
            <InlineNote data-testid="agent-tools-note" role="status">
              {agent.toolsNote}
            </InlineNote>
          </Cell>
        ) : null}
      </Section>
      <Section
        title="Folders set to always allow"
        footer={
          agent.folders.length ? 'In these folders the model changes files and runs commands without asking.' : undefined
        }
      >
        {agent.foldersEmptyMessage ? (
          <Cell>
            <Quiet data-testid="agent-folders-empty">{agent.foldersEmptyMessage}</Quiet>
          </Cell>
        ) : null}
        {agent.foldersError ? (
          <Cell>
            <InlineNote data-testid="agent-folders-error">{agent.foldersError}</InlineNote>
          </Cell>
        ) : null}
        {agent.folders.map((folder) => (
          <div
            key={folder.path}
            data-testid="agent-folder"
            data-id={folder.path}
            className="flex h-10 items-center gap-2.5 pr-3 pl-4"
          >
            <FolderIcon className="size-4 shrink-0 text-muted-foreground" aria-hidden />
            <Hint text={folder.path} side="top" align="start">
              <MiddleTruncate text={folder.display} tail={24} className="flex-1 text-sm select-text" />
            </Hint>
            <Hint text="Ask again before changes in this folder, from the next one on">
              <Button
                variant="ghost"
                size="sm"
                data-testid="agent-folder-revoke"
                onClick={() => void store.act('settings.agent.revoke', { path: folder.path })}
              >
                Revoke
              </Button>
            </Hint>
          </div>
        ))}
      </Section>
      <Section>
        <Row
          label="Steps in one turn"
          htmlFor="agent-steps"
          description="A step is a response and its tool calls. At the limit, the chat asks to go on."
        >
          {steps.canReset ? (
            <ResetButton
              tip="Go back to the app’s default"
              data-testid="agent-reset-steps"
              onClick={() => void store.act('settings.agent.resetStepLimit')}
            />
          ) : null}
          <Hint text={steps.rangeLabel} around>
            <DigitsField
              id="agent-steps"
              data-testid="agent-steps"
              className="w-20"
              value={String(steps.value)}
              accepts={(digits) => digits !== ''}
              onCommit={(digits) =>
                void store.act(
                  'settings.agent.setStepLimit',
                  { value: Math.min(steps.max, Math.max(steps.min, Number(digits))) },
                  'steps'
                )
              }
            />
          </Hint>
        </Row>
      </Section>
    </Pane>
  );
}
