import { cn } from 'cn';
import {
  BanIcon,
  ChevronRightIcon,
  CircleHelpIcon,
  CircleStopIcon,
  CircleXIcon,
  ClockIcon,
  EllipsisIcon,
  HandIcon,
  LoaderCircleIcon,
  ScissorsIcon,
  type LucideIcon,
} from 'lucide-react';
import { useLayoutEffect, useState } from 'react';
import { Hint } from '@/components/hint';
import { InlineNote } from '@/components/inline-note';
import { MiddleTruncate } from '@/components/middle-truncate';
import { toolIcons } from '@/components/tool-icons';
import { Button } from '@/components/ui/button';
import { useEnvironment } from './env';
import { useChatStore } from './store';
import { GeneratedImage, MediaVisibilityButton, ToolProgressBar } from './tool-image';
import { GeneratedVideo } from './tool-video';
import type { DiffLine, PermissionRequest, ToolCall, ToolState } from './types';

/**
 * How a call is doing: the mark beside its status, coloured only when the colour means
 * something. A call that went as it should has none: only how long it took is drawn.
 */
const stateIcons: Record<Exclude<ToolState, 'succeeded'>, { icon: LucideIcon; tone?: string }> = {
  writing: { icon: EllipsisIcon, tone: 'animate-pulse' },
  waiting: { icon: ClockIcon },
  running: { icon: LoaderCircleIcon, tone: 'animate-spin' },
  awaitingPermission: { icon: HandIcon, tone: 'text-warning' },
  failed: { icon: CircleXIcon, tone: 'text-destructive' },
  denied: { icon: BanIcon, tone: 'text-warning' },
  stopped: { icon: CircleStopIcon },
  unanswered: { icon: CircleHelpIcon },
};

function ToolStatus({ call }: { call: ToolCall }) {
  const done = call.state === 'succeeded';
  const look = call.state === 'succeeded' ? undefined : (stateIcons[call.state] ?? stateIcons.unanswered);
  return (
    <span
      data-testid="tool-call-status"
      data-state={call.state}
      className="flex shrink-0 items-center gap-1 text-xs tabular-nums"
    >
      {look ? <look.icon className={cn('size-3.5', look.tone)} aria-hidden /> : null}
      {/* The status and, once the call has finished, how long the tool ran. */}
      <span className={cn(done && 'sr-only')}>{call.status}</span>
      {call.duration ? (
        <span>
          <span className={cn(done && 'sr-only')}> · </span>
          {call.duration}
        </span>
      ) : null}
    </span>
  );
}

const diffStyle: Record<DiffLine['kind'], string> = {
  added: 'bg-success-subtle text-success',
  removed: 'bg-destructive-subtle text-destructive',
  fileHeader: 'font-semibold',
  hunkHeader: 'text-info',
  context: '',
  note: 'text-muted-foreground italic',
};

const block =
  'overflow-auto rounded-md border bg-background font-mono text-mono text-foreground select-text [overflow-wrap:anywhere]';

/**
 * Whether a diff's own line for the file (`--- a/path`, `+++ b/path`) names exactly the file
 * the prompt is already about, or the nothing a new file is made from. A line that names any
 * other file is never left out.
 */
export const repeatsSubject = (line: DiffLine, subject: string) =>
  line.kind === 'fileHeader' && ['--- a/' + subject, '+++ b/' + subject, '--- /dev/null'].includes(line.text);

// What the model wants to do, where the call is, before anything happens. Deny answers
// to Escape and Allow Once to Command-Return (app.tsx). "Always allow" has no key and is
// never the prominent button: it is what lets later calls run unreviewed. A prompt that
// carries no label for it (saving or removing a skill) has no such button at all.
export function PermissionPrompt({ call, permission }: { call: ToolCall; permission: PermissionRequest }) {
  const store = useChatStore();
  const decide = (decision: 'deny' | 'allowOnce' | 'alwaysAllow') =>
    void store.act('answerPermission', { id: call.id, decision });
  const caution = permission.caution ? (
    <InlineNote tone="warning" size="sm">
      {permission.caution}
    </InlineNote>
  ) : null;
  const detail = (limit: string) => (
    <pre data-testid="permission-detail" className={cn(block, limit, 'px-2.5 py-2 whitespace-pre-wrap')}>
      {permission.detail}
    </pre>
  );
  const lines = (permission.lines ?? []).filter((line) => !repeatsSubject(line, permission.subject));
  return (
    <section
      data-testid="permission-prompt"
      data-permission={call.id}
      data-kind={permission.kind}
      aria-label={permission.title}
      className="flex flex-col gap-2.5 rounded-lg border border-warning bg-warning-subtle/45 p-3"
    >
      <div className="flex flex-wrap items-baseline gap-x-2 gap-y-0.5">
        <HandIcon className="size-4 shrink-0 translate-y-[3px] text-warning" aria-hidden />
        <h3 className="text-sm font-semibold">{permission.title}</h3>
        {/* What it is about, on the same line: whose tool, then the file, the folder or the tool. */}
        {permission.server ? (
          <span data-testid="permission-server" className="text-sm font-medium">
            {permission.server}
          </span>
        ) : null}
        <span data-testid="permission-subject" className="min-w-0 font-mono text-mono break-all select-text">
          {permission.subject}
        </span>
        <span
          data-testid="permission-summary"
          className="ml-auto text-sm text-muted-foreground tabular-nums select-text"
        >
          {permission.summary}
        </span>
      </div>
      {permission.kind === 'diff' ? (
        <>
          <pre data-testid="permission-detail" className={cn(block, 'max-h-[340px] py-1.5')}>
            {lines.map((line, index) => (
              <div key={index} data-diff={line.kind} className={cn('px-2.5 whitespace-pre-wrap', diffStyle[line.kind])}>
                {/* An empty line keeps its height. */}
                {line.text || ' '}
              </div>
            ))}
          </pre>
          {permission.truncated && permission.truncatedNotice ? (
            <InlineNote icon={ScissorsIcon} size="sm">
              {permission.truncatedNotice}
            </InlineNote>
          ) : null}
          {permission.files?.length ? (
            // The files that come with a skill's SKILL.md, or go with it.
            <pre
              data-testid="permission-files"
              className={cn(block, 'max-h-[120px] px-2.5 py-2 whitespace-pre-wrap')}
            >
              {permission.files.join('\n')}
            </pre>
          ) : null}
          {caution}
        </>
      ) : (
        <>
          {detail('max-h-60')}
          {caution}
        </>
      )}
      <div className="chrome flex flex-wrap items-center gap-2 pt-0.5">
        <Hint text="Do not do this. The model is told it was denied." keys="Esc">
          <Button variant="outline" data-testid="permission-deny" onClick={() => decide('deny')}>
            {permission.denyLabel}
          </Button>
        </Hint>
        <span className="flex-1" />
        {permission.alwaysLabel ? (
          <Hint text={permission.explanation}>
            <Button variant="outline" data-testid="permission-always-allow" onClick={() => decide('alwaysAllow')}>
              {permission.alwaysLabel}
            </Button>
          </Hint>
        ) : null}
        <Hint text="Do this, and ask again next time." keys="⌘Return">
          <Button data-testid="permission-allow-once" onClick={() => decide('allowOnce')}>
            {permission.allowOnceLabel}
          </Button>
        </Hint>
      </div>
    </section>
  );
}

function CallSection({ title, mono, limit, children }: { title: string; mono?: boolean; limit: string; children: string }) {
  return (
    <div className="flex flex-col gap-1">
      <h4 className={cn('chrome text-xs font-medium text-muted-foreground', mono && 'font-mono')}>{title}</h4>
      <pre className={cn(block, limit, 'bg-code px-2.5 py-2 whitespace-pre-wrap text-code-foreground')}>{children}</pre>
    </div>
  );
}

/**
 * One tool call, on a line of its own with no box: the tool, what it acts on and how it
 * went. It opens to show the arguments and the output, and it is where the call's picture
 * or video appears. A call that waits for permission is its prompt, which says all of it.
 */
export function ToolCallRow({ call }: { call: ToolCall }) {
  const { openCalls, layout } = useEnvironment();
  const [open, setOpen] = useState(() => openCalls.has(call.id));
  const Icon = toolIcons[call.kind] ?? toolIcons.unknown;
  const prompt = call.permission;
  // From the moment the model starts writing the prompt until the picture or the video is there.
  const making = call.state === 'writing' || call.state === 'running';
  const makingImage = call.kind === 'generate_image' && making;
  const makingVideo = call.kind === 'generate_video' && making;
  useLayoutEffect(layout, [layout, open, Boolean(prompt), makingImage, makingVideo]);
  const toggle = () => {
    // Kept by the window, so the row is as it was left however often it is drawn again.
    if (open) openCalls.delete(call.id);
    else openCalls.add(call.id);
    setOpen(!open);
  };
  const row = { 'data-testid': 'tool-call', 'data-id': call.id, 'data-kind': call.kind, 'data-state': call.state };
  if (prompt) {
    return (
      <div {...row} className="py-1">
        <PermissionPrompt call={call} permission={prompt} />
      </div>
    );
  }
  return (
    <div {...row} className="-mx-2">
      <div className="flex items-center">
        <Hint text={open ? 'Hide the arguments and the output' : 'Show the arguments and the output'} side="top" align="start">
          <button
            type="button"
            data-testid="tool-call-toggle"
            aria-expanded={open}
            onClick={toggle}
            className="chrome group/call flex h-7 min-w-0 flex-1 items-center gap-2 rounded-md px-2 text-left text-sm text-muted-foreground hover:bg-accent hover:text-foreground"
          >
            <Icon className="size-4 shrink-0" aria-hidden />
            {call.server ? (
              // A tool of an MCP server: whose it is, then the tool's own name.
              <span data-testid="tool-call-server" className="max-w-40 shrink-0 truncate font-medium">
                {call.server}
              </span>
            ) : null}
            <span data-testid="tool-call-name" className="shrink-0 font-medium">
              {call.title ?? call.name}
            </span>
            <MiddleTruncate data-testid="tool-call-target" text={call.target} className="font-mono text-mono" />
            {/* Where the row opens: beside what it says, once it is pointed at. */}
            <ChevronRightIcon
              className={cn(
                'size-3.5 shrink-0 opacity-0 transition group-hover/call:opacity-100 group-focus-visible/call:opacity-100',
                open && 'rotate-90 opacity-100'
              )}
              aria-hidden
            />
            <span className="flex-1" />
            <ToolStatus call={call} />
          </button>
        </Hint>
        {/* Beside the line, not in it: a button inside a button is not allowed. */}
        {call.images?.length ? (
          <MediaVisibilityButton call={call} made={call.images} noun="Image" />
        ) : call.videos?.length ? (
          <MediaVisibilityButton call={call} made={call.videos} noun="Video" />
        ) : null}
      </div>
      {makingImage ? (
        <ToolProgressBar progress={call.imageProgress} label={call.status} testid="tool-image-progress" />
      ) : makingVideo ? (
        <ToolProgressBar progress={call.videoProgress} label={call.status} testid="tool-video-progress" />
      ) : null}
      {call.images?.map((image) => (
        <GeneratedImage key={image.id} image={image} />
      ))}
      {call.videos?.map((video) => (
        <GeneratedVideo key={video.id} video={video} />
      ))}
      {open ? (
        <div data-testid="tool-call-details" className="flex flex-col gap-2 pt-1 pr-2 pb-2 pl-8">
          {/* All of them, also the one on the line above, which a narrow window cuts. */}
          {call.arguments.map((argument) => (
            <CallSection key={argument.name} title={argument.name} mono limit="max-h-40">
              {argument.value}
            </CallSection>
          ))}
          {call.output !== undefined ? (
            <CallSection title="Output" limit="max-h-64">
              {call.output}
            </CallSection>
          ) : null}
        </div>
      ) : null}
    </div>
  );
}
