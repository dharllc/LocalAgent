import { cn } from 'cn';
import {
  BookIcon,
  CircleCheckIcon,
  FolderIcon,
  FolderXIcon,
  OctagonXIcon,
  PuzzleIcon,
  ShieldCheckIcon,
  ShieldQuestionIcon,
  WrenchIcon,
} from 'lucide-react';
import type { ComponentProps, ReactNode } from 'react';
import { Hint } from '@/components/hint';
import { InlineNote } from '@/components/inline-note';
import { MiddleTruncate } from '@/components/middle-truncate';
import { StatusMark } from '@/components/status-mark';
import { Button } from '@/components/ui/button';
import {
  DropdownMenu,
  DropdownMenuCheckboxItem,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuRadioGroup,
  DropdownMenuRadioItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu';
import { useEnvironment } from './env';
import { useChat, useChatStore } from './store';

// What the next message is sent with, on the composer's own line: where the agent works,
// whether it asks first, and the tools it has. A plain chat has none of these. Each opens
// upward, over the conversation. In a narrow window they are their icons alone.

/**
 * A control on the composer's line that opens a menu. Its tooltip is attached here, next to
 * the button, so that the menu's own state (open or closed) is what the button shows.
 */
function ComposerButton({
  icon,
  hint,
  children,
  className,
  ...props
}: ComponentProps<typeof Button> & { icon: ReactNode; hint?: string }) {
  return (
    <Hint text={hint} side="top">
      <Button
        variant="ghost"
        className={cn('font-normal has-[>svg]:px-2 @max-[540px]/composer:has-[>svg]:px-1.5', className)}
        {...props}
      >
        {icon}
        <span className="flex min-w-0 @max-[540px]/composer:sr-only">{children}</span>
      </Button>
    </Hint>
  );
}

/** A line of a menu that says something and does nothing. */
function MenuNote({ className, ...props }: ComponentProps<'div'>) {
  return <div className={cn('px-2 py-1.5 text-xs text-muted-foreground', className)} {...props} />;
}

/** Where the agent works. Until the first message it is also where the folder is chosen. */
export function FolderMenu() {
  const store = useChatStore();
  const agent = useChat((s) => s.sessionType === 'agent');
  const canChooseFolder = useChat((s) => s.canChooseFolder);
  const hasWorkingFolder = useChat((s) => s.hasWorkingFolder);
  const folder = useChat((s) => s.folder);
  const folderName = useChat((s) => s.folderName);
  const help = useChat((s) => s.sessionHelp);
  const choose = () => void store.act('chooseFolder');
  if (!agent) return null;
  if (!folder) {
    // Nothing to open a menu on: the button asks for the folder itself.
    return canChooseFolder ? (
      <ComposerButton variant="outline" data-testid="session-folder-choose" icon={<FolderIcon />} onClick={choose}>
        Choose Folder…
      </ComposerButton>
    ) : null;
  }
  return (
    <DropdownMenu>
      <DropdownMenuTrigger asChild>
        <ComposerButton
          data-testid="session-trigger"
          hint={help}
          // Its name, like the model's, gives way when the line is short: it takes what room there
          // is up to its own width, and needs only its least. The other two are words.
          className="w-0 max-w-max min-w-20 grow @max-[540px]/composer:w-auto @max-[540px]/composer:min-w-0 @max-[540px]/composer:grow-0"
          // A saved folder that is gone can be named, and cannot be worked in.
          icon={hasWorkingFolder ? <FolderIcon /> : <FolderXIcon className="text-warning" />}
        >
          <MiddleTruncate data-testid="session-folder-name" text={folderName ?? folder} tail={8} className="max-w-34" />
        </ComposerButton>
      </DropdownMenuTrigger>
      <DropdownMenuContent side="top" align="start" data-testid="session-menu" className="max-w-80 min-w-56">
        <DropdownMenuLabel>Working Folder</DropdownMenuLabel>
        <MenuNote data-testid="session-folder" className="pt-0 wrap-anywhere select-text">
          {folder}
        </MenuNote>
        {canChooseFolder ? (
          <DropdownMenuItem data-testid="session-choose-folder" onSelect={choose}>
            Choose Working Folder…
          </DropdownMenuItem>
        ) : null}
        <DropdownMenuItem
          data-testid="session-reveal-folder"
          disabled={!hasWorkingFolder}
          onSelect={() => void store.act('revealFolder')}
        >
          Show Working Folder in Finder
        </DropdownMenuItem>
      </DropdownMenuContent>
    </DropdownMenu>
  );
}

/** Whether the agent asks before it changes files or runs commands in its folder. */
export function PermissionMenu() {
  const store = useChatStore();
  const agent = useChat((s) => s.sessionType === 'agent');
  const mode = useChat((s) => s.permissionMode);
  const label = useChat((s) => s.permissionLabel);
  const help = useChat((s) => s.permissionHelp);
  const hasWorkingFolder = useChat((s) => s.hasWorkingFolder);
  const error = useChat((s) => s.toolError);
  // Without a folder there is nothing to set: every call to a server's tool asks.
  if (!agent || !hasWorkingFolder) return null;
  const always = mode === 'alwaysAllow';
  return (
    <DropdownMenu>
      <DropdownMenuTrigger asChild>
        <ComposerButton
          data-testid="permission-trigger"
          hint={help}
          className={always ? 'text-warning hover:text-warning data-[state=open]:text-warning' : undefined}
          icon={always ? <ShieldCheckIcon /> : <ShieldQuestionIcon />}
        >
          {label}
        </ComposerButton>
      </DropdownMenuTrigger>
      <DropdownMenuContent side="top" align="start" data-testid="permission-menu" className="max-w-80 min-w-56">
        <DropdownMenuLabel>Changes in This Folder</DropdownMenuLabel>
        <DropdownMenuRadioGroup value={mode} onValueChange={(value) => void store.act('permissionMode', { mode: value })}>
          <DropdownMenuRadioItem value="ask" data-testid="permission-ask">
            Ask Before Each Change
          </DropdownMenuRadioItem>
          <DropdownMenuRadioItem value="alwaysAllow" data-testid="permission-always">
            Always Allow in This Folder…
          </DropdownMenuRadioItem>
        </DropdownMenuRadioGroup>
        {error ? (
          <>
            <DropdownMenuSeparator />
            <InlineNote tone="warning" data-testid="permission-error" className="px-2 py-1.5">
              {error}
            </InlineNote>
          </>
        ) : null}
      </DropdownMenuContent>
    </DropdownMenu>
  );
}

function ServerItems() {
  const store = useChatStore();
  const servers = useChat((s) => s.servers);
  if (!servers.length) return null;
  return (
    <>
      <DropdownMenuLabel>MCP Servers</DropdownMenuLabel>
      {servers.map((server) => {
        const failed = server.state === 'failed';
        return (
          <DropdownMenuCheckboxItem
            key={server.id}
            data-testid="server-option"
            data-id={server.id}
            checked={server.on}
            // A saved choice for a removed server can still be unchecked.
            disabled={!server.available && !server.on}
            // The menu stays open: several servers are often switched at once.
            onSelect={(event) => event.preventDefault()}
            onCheckedChange={(on) => void store.act('setServer', { id: server.id, on })}
            className={cn(failed && 'flex-wrap gap-y-0')}
          >
            <StatusMark
              kind={server.state}
              data-testid="server-state"
              data-state={server.state}
              className={cn('size-3.5', server.state === 'running' && 'hidden')}
            />
            <span className={cn('max-w-48 truncate', !server.available && 'text-muted-foreground')}>{server.name}</span>
            {server.detail ? (
              // Why one failed is said whole, under its name; what another offers is an aside.
              <span className={cn('text-xs text-muted-foreground', failed ? 'basis-full' : 'ml-auto truncate pl-6')}>
                {server.detail}
              </span>
            ) : null}
          </DropdownMenuCheckboxItem>
        );
      })}
      <DropdownMenuItem inset data-testid="servers-reset-grants" onSelect={() => void store.act('resetServerGrants')}>
        Ask Again for Every Tool
      </DropdownMenuItem>
      <DropdownMenuSeparator />
    </>
  );
}

// Every skill that is on is offered: there is nothing to choose per chat. A row says what
// a skill is for and whether the model has read it, and opens it in Settings.
function SkillItems() {
  const env = useEnvironment();
  const skills = useChat((s) => s.skills);
  if (!skills || (!skills.rows.length && !skills.notice)) return null;
  return (
    <>
      <DropdownMenuLabel>Skills</DropdownMenuLabel>
      {skills.notice ? <MenuNote data-testid="skills-notice">{skills.notice}</MenuNote> : null}
      {skills.rows.map((skill) => (
        <DropdownMenuItem
          key={skill.name}
          data-testid="skill-option"
          data-id={skill.name}
          data-used={skill.used}
          onSelect={() => env.openSkillSettings(skill.name)}
        >
          {skill.used ? <CircleCheckIcon className="text-success" /> : <BookIcon />}
          <span className="max-w-48 shrink-0 truncate">{skill.name}</span>
          <span className="ml-auto min-w-0 truncate pl-6 text-xs text-muted-foreground">{skill.detail}</span>
        </DropdownMenuItem>
      ))}
      <DropdownMenuSeparator />
    </>
  );
}

/** What the agent may use besides its folder: the MCP servers, each with a switch, and the skills. */
export function ToolsMenu() {
  const env = useEnvironment();
  const agent = useChat((s) => s.sessionType === 'agent');
  const servers = useChat((s) => s.serversLabel);
  const skills = useChat((s) => s.skills?.label);
  const failed = useChat((s) => s.hasFailedServer);
  if (!agent) return null;
  return (
    <DropdownMenu>
      <DropdownMenuTrigger asChild>
        <ComposerButton
          data-testid="tools-trigger"
          hint={[servers, skills].filter(Boolean).join(' · ')}
          data-problem={failed || undefined}
          // A red mark when a server this chat uses does not work.
          icon={
            failed ? (
              <OctagonXIcon role="img" aria-label="A server has failed" className="text-destructive" />
            ) : (
              <WrenchIcon />
            )
          }
        >
          Tools
        </ComposerButton>
      </DropdownMenuTrigger>
      <DropdownMenuContent side="top" align="start" data-testid="tools-menu" className="w-[min(420px,calc(100vw-2rem))]">
        <ServerItems />
        <SkillItems />
        <DropdownMenuItem data-testid="servers-settings" onSelect={() => env.openServerSettings()}>
          <PuzzleIcon />
          MCP Servers…
        </DropdownMenuItem>
        {skills ? (
          <DropdownMenuItem data-testid="skills-settings" onSelect={() => env.openSkillSettings()}>
            <BookIcon />
            Skills…
          </DropdownMenuItem>
        ) : null}
      </DropdownMenuContent>
    </DropdownMenu>
  );
}
