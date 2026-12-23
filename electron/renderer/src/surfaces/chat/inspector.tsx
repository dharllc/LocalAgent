import { PencilIcon, SquarePlusIcon } from 'lucide-react';
import { useRef } from 'react';
import { Hint } from '@/components/hint';
import { MiddleTruncate } from '@/components/middle-truncate';
import { useChat, useChatStore } from './store';
import type { ChangedFile } from './types';

/** The width the pane starts at, and how far it can be dragged either way. */
export const inspectorWidth = { ideal: 260, min: 200, max: 420 };

function ChangedFileRow({ file }: { file: ChangedFile }) {
  const store = useChatStore();
  const Icon = file.change === 'created' ? SquarePlusIcon : PencilIcon;
  return (
    <Hint text={file.help} side="left">
      <button
        type="button"
        data-testid="inspector-file"
        data-id={file.path}
        data-change={file.change}
        // Only a path the app itself reported: it shows that file in the Finder.
        onClick={() => void store.act('revealChangedFile', { path: file.path })}
        className="-mx-1.5 flex items-start gap-2 rounded-md px-1.5 py-1 text-left hover:bg-sidebar-accent"
      >
        <Icon className="mt-0.5 size-3.5 shrink-0 text-muted-foreground" aria-hidden />
        <span className="flex min-w-0 flex-1 flex-col">
          <span className="flex items-baseline gap-2">
            <MiddleTruncate text={file.name} className="flex-1" />
            <span className="shrink-0 text-xs text-muted-foreground">{file.label}</span>
          </span>
          {file.folder ? <MiddleTruncate text={file.folder} className="text-xs text-muted-foreground" /> : null}
        </span>
      </button>
    </Hint>
  );
}

/** What the right-hand pane of an agent chat shows: the files the chat changed. */
export function InspectorContent() {
  const inspector = useChat((s) => s.inspector);
  if (!inspector) return null;
  const { changedFiles } = inspector;
  return (
    <section
      aria-label="Changed files"
      data-testid="inspector-files"
      className="flex h-full flex-col gap-2 overflow-y-auto px-4 py-3 text-sm"
    >
      <h2 className="chrome group-label">Changed files</h2>
      {changedFiles.length ? (
        <>
          <div className="flex flex-col">
            {changedFiles.map((file) => (
              <ChangedFileRow key={file.path} file={file} />
            ))}
          </div>
          <p className="text-xs text-muted-foreground">{inspector.changedNote}</p>
        </>
      ) : (
        <p data-testid="inspector-files-empty" className="text-muted-foreground">
          {inspector.changedEmpty}
        </p>
      )}
    </section>
  );
}

/** The pane's left edge: drag it, or use the arrow keys, to make the pane wider or narrower. */
export function InspectorResizer({ width, onResize }: { width: number; onResize: (width: number) => void }) {
  const drag = useRef<{ x: number; width: number } | null>(null);
  const clamp = (value: number) => Math.round(Math.min(inspectorWidth.max, Math.max(inspectorWidth.min, value)));
  return (
    <div
      role="separator"
      aria-orientation="vertical"
      aria-label="Resize inspector"
      aria-valuemin={inspectorWidth.min}
      aria-valuemax={inspectorWidth.max}
      aria-valuenow={width}
      tabIndex={0}
      data-testid="inspector-resizer"
      className="absolute inset-y-0 -left-1 z-10 w-2 cursor-col-resize -outline-offset-2 hover:bg-primary/20 active:bg-primary/30"
      onPointerDown={(event) => {
        if (event.button !== 0) return;
        event.preventDefault();
        event.currentTarget.setPointerCapture(event.pointerId);
        drag.current = { x: event.clientX, width };
      }}
      onPointerMove={(event) => {
        if (drag.current) onResize(clamp(drag.current.width + drag.current.x - event.clientX));
      }}
      onPointerUp={() => {
        drag.current = null;
      }}
      onPointerCancel={() => {
        drag.current = null;
      }}
      onDoubleClick={() => onResize(inspectorWidth.ideal)}
      onKeyDown={(event) => {
        if (event.key === 'ArrowLeft') onResize(clamp(width + 16));
        else if (event.key === 'ArrowRight') onResize(clamp(width - 16));
        else return;
        event.preventDefault();
      }}
    />
  );
}
