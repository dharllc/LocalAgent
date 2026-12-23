import { cn } from 'cn';
import { BookIcon, ClipboardIcon, FolderPlusIcon, PencilIcon } from 'lucide-react';
import { useRef } from 'react';
import { Hint } from '@/components/hint';
import { InlineNote } from '@/components/inline-note';
import { StatusMark } from '@/components/status-mark';
import { Button } from '@/components/ui/button';
import {
  ContextMenu,
  ContextMenuContent,
  ContextMenuItem,
  ContextMenuSeparator,
  ContextMenuTrigger,
} from '@/components/ui/context-menu';
import { DropdownMenuItem } from '@/components/ui/dropdown-menu';
import { Switch } from '@/components/ui/switch';
import { Confirmation } from './confirm';
import { TextArea } from './fields';
import { Actions, Fold, Pane, Row, Section } from './form';
import { AddMenu, EmptyList, MoreMenu, Notice, type Way } from './list';
import { Sheet } from './sheet';
import { SkillMarkdown } from './skill-markdown';
import { useSettings, useSettingsStore } from './store';
import type { SelectedSkill, SkillEditor, SkillRow, Skills } from './types';

const ways = (choosing: boolean): Way[] => [
  {
    id: 'skills-new',
    icon: PencilIcon,
    name: 'New Skill…',
    note: 'Write what it is for, and its instructions',
    command: 'settings.skills.new',
  },
  {
    id: 'skills-paste',
    icon: ClipboardIcon,
    name: 'Paste from Clipboard',
    note: 'The text of a SKILL.md',
    command: 'settings.skills.paste',
  },
  {
    id: 'skills-add-folder',
    icon: FolderPlusIcon,
    name: 'Add from Folder…',
    note: 'A skill’s folder, or every skill in a project',
    command: 'settings.skills.addFolder',
    disabled: choosing,
  },
];

/** What an opened skill has: its instructions as they read, its other files, and what can be done to it. */
function Detail({ skill }: { skill: SelectedSkill }) {
  const store = useSettingsStore();
  const act = (command: string) => () => void store.act(command, { name: skill.name });
  return (
    <div data-testid="skill-detail" className="flex flex-col gap-3">
      {skill.blocks ? (
        <div tabIndex={0} aria-label="SKILL.md" role="region" className="max-h-65 overflow-y-auto">
          <SkillMarkdown blocks={skill.blocks} name={skill.name} />
        </div>
      ) : skill.text ? (
        <pre
          data-testid="skill-text"
          tabIndex={0}
          className="max-h-50 overflow-y-auto font-mono text-mono whitespace-pre-wrap select-text"
        >
          {skill.text}
        </pre>
      ) : null}
      {skill.files ? (
        <div className="flex gap-4 border-t pt-2.5 text-xs text-muted-foreground">
          <span className="chrome shrink-0">Other files</span>
          <span data-testid="skill-files" className="min-w-0 font-mono whitespace-pre-line select-text">
            {skill.files}
          </span>
        </div>
      ) : null}
      <Actions>
        <Button variant="outline" size="sm" data-testid="skill-edit" onClick={act('settings.skills.edit')}>
          Edit…
        </Button>
        <Button variant="outline" size="sm" data-testid="skill-reveal" onClick={act('settings.skills.reveal')}>
          Show in Finder
        </Button>
        <span className="flex-1" />
        <Button
          variant="ghost"
          size="sm"
          data-testid="skill-remove"
          className="text-destructive hover:text-destructive"
          onClick={act('settings.skills.remove')}
        >
          Remove…
        </Button>
      </Actions>
    </div>
  );
}

function Skill({ row, selected }: { row: SkillRow; selected: SelectedSkill | undefined }) {
  const store = useSettingsStore();
  const act = (command: string) => () => void store.act(command, { name: row.name });
  return (
    <ContextMenu>
      <ContextMenuTrigger asChild>
        <Fold
          data-testid="skill-row"
          data-id={row.name}
          open={row.selected}
          onToggle={() => void store.act('settings.skills.select', row.selected ? {} : { name: row.name })}
          // Only one that cannot be used is marked: the switch says whether the others are on.
          lead={row.problem ? <StatusMark kind="failed" /> : null}
          name={<span className={cn('truncate', !row.on && 'text-muted-foreground')}>{row.name}</span>}
          detail={
            row.problem ? (
              <>
                <span className="shrink-0 text-destructive">{row.status}</span>
                {row.selected ? null : <span className="truncate">{row.problem}</span>}
              </>
            ) : row.selected ? null : (
              <span className="truncate">{row.description}</span>
            )
          }
          controls={
            row.problem ? null : (
              <Hint around text="A skill that is switched off is not offered to the model">
                <Switch
                  size="sm"
                  aria-label={'Use ' + row.name}
                  data-testid="skill-on"
                  checked={row.on}
                  onCheckedChange={(on) => void store.act('settings.skills.setOn', { name: row.name, on })}
                />
              </Hint>
            )
          }
        >
          {row.problem ? (
            <p data-testid="skill-problem" className="text-sm select-text">
              {row.problem}
            </p>
          ) : row.description ? (
            <p data-testid="skill-description" className="text-sm select-text">
              {row.description}
            </p>
          ) : null}
          {selected?.name === row.name ? <Detail skill={selected} /> : null}
        </Fold>
      </ContextMenuTrigger>
      <ContextMenuContent data-testid="skill-menu">
        <ContextMenuItem data-testid="skill-menu-edit" onSelect={act('settings.skills.edit')}>
          Edit…
        </ContextMenuItem>
        <ContextMenuItem data-testid="skill-menu-reveal" onSelect={act('settings.skills.reveal')}>
          Show in Finder
        </ContextMenuItem>
        <ContextMenuSeparator />
        <ContextMenuItem
          variant="destructive"
          data-testid="skill-menu-remove"
          onSelect={act('settings.skills.remove')}
        >
          Remove…
        </ContextMenuItem>
      </ContextMenuContent>
    </ContextMenu>
  );
}

function Editor({ editor }: { editor: SkillEditor | undefined }) {
  const store = useSettingsStore();
  // What was being written stays in the sheet while it closes.
  const shown = useRef<SkillEditor | undefined>(undefined);
  if (editor) shown.current = editor;
  const last = shown.current;
  const save = () => void store.act('settings.skills.editor.save');
  const cancel = () => void store.act('settings.skills.editor.cancel');
  return (
    <Sheet
      // Each opening is a new editor, with nothing of the one before it.
      key={last?.id}
      open={Boolean(editor)}
      onClose={cancel}
      data-testid="skill-editor"
      className="w-[600px]"
      title={last?.title}
      description="A skill is one Markdown file. Between the two lines of three hyphens it gives its name (lowercase letters, digits and hyphens) and a description that says when to use it. The instructions follow."
      footer={
        <>
          <Button variant="outline" data-testid="skill-editor-cancel" onClick={cancel}>
            Cancel
          </Button>
          <Button data-testid="skill-editor-save" onClick={save}>
            Save
            <kbd className="font-sans text-xs opacity-70">⌘↩</kbd>
          </Button>
        </>
      }
    >
      <TextArea
        aria-label="SKILL.md"
        data-testid="skill-editor-text"
        value={last?.text ?? ''}
        className="h-80 min-h-40 shrink overflow-y-auto font-mono text-mono [field-sizing:fixed]"
        onText={(text) => void store.act('settings.skills.editor.setText', { text }, 'skill-text')}
        onKeyDown={(event) => {
          // Return alone is a new line.
          if (event.key === 'Enter' && event.metaKey) {
            event.preventDefault();
            save();
          }
        }}
      />
      {last?.error ? (
        <InlineNote tone="error" data-testid="skill-editor-error" role="alert">
          {last.error}
        </InlineNote>
      ) : null}
    </Sheet>
  );
}

/** What a skill is, for as long as there is none; after that, only what the ones that are on cost. */
function SkillsNote({ skills }: { skills: Skills }) {
  if (!skills.isEmpty) return skills.costNote ? <p data-testid="skills-cost">{skills.costNote}</p> : null;
  return (
    <>
      <p>{skills.strings.footer}</p>
      <p>{skills.strings.agentNote}</p>
    </>
  );
}

export function SkillsTab({ title }: { title: string }) {
  const store = useSettingsStore();
  const skills = useSettings((s) => s.skills);
  const choosing = useSettings((s) => Boolean(s.choosing));
  if (!skills) return null;
  const { strings } = skills;
  return (
    <Pane
      title={title}
      data-testid="skills"
      actions={
        <>
          {skills.isEmpty ? null : <AddMenu ways={ways(choosing)} data-testid="skills-add-menu" />}
          <MoreMenu label="The skills folder" path={skills.folderPath} data-testid="skills-more">
            <DropdownMenuItem data-testid="skills-reveal-folder" onSelect={() => void store.act('settings.skills.reveal')}>
              Show Skills Folder in Finder
            </DropdownMenuItem>
            <DropdownMenuItem
              data-testid="skills-copy-path"
              onSelect={() => void store.act('settings.skills.copyFolderPath')}
            >
              Copy Path
            </DropdownMenuItem>
          </MoreMenu>
        </>
      }
    >
      {skills.statusMessage ? <Notice data-testid="skills-status">{skills.statusMessage}</Notice> : null}
      <Section data-testid="skills-list" aria-label={title} footer={<SkillsNote skills={skills} />}>
        {skills.rows.map((row) => (
          <Skill key={row.name} row={row} selected={skills.selected} />
        ))}
        {skills.isEmpty ? (
          <EmptyList
            data-testid="skills-setup"
            icon={BookIcon}
            headline={strings.emptyMessage}
            note={strings.setupNote}
            ways={ways(choosing)}
          />
        ) : null}
      </Section>
      <Section>
        <Row
          label={skills.strings.agentToggleTitle}
          description={skills.strings.agentToggleNote}
          htmlFor="skills-agent-saves"
        >
          <Switch
            id="skills-agent-saves"
            data-testid="skills-agent-saves"
            checked={skills.agentSavesSkills}
            onCheckedChange={(on) => void store.act('settings.skills.setAgentSaves', { on })}
          />
        </Row>
      </Section>
      <Editor editor={skills.editor} />
      <Confirmation
        name="skill-replacement"
        question={
          skills.replacement
            ? { title: 'Replace the skill?', message: skills.replacement.message, confirm: 'Replace Skill' }
            : undefined
        }
        confirm="settings.skills.confirmReplacement"
        cancel="settings.skills.cancelReplacement"
      />
      <Confirmation
        name="skill-removal"
        question={
          skills.removal
            ? {
                title: 'Remove the skill?',
                message:
                  'The folder of "' + skills.removal.name + '" and everything in it is removed. This cannot be undone.',
                confirm: 'Remove Skill',
              }
            : undefined
        }
        confirm="settings.skills.confirmRemoval"
        cancel="settings.skills.cancelRemoval"
      />
    </Pane>
  );
}
