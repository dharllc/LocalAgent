import { CopyIcon, DownloadIcon, EyeIcon, EyeOffIcon, ImageOffIcon, XIcon } from 'lucide-react';
import { useEffect, useLayoutEffect, useState, useSyncExternalStore } from 'react';
import { Hint } from '@/components/hint';
import { IconButton } from '@/components/icon-button';
import { Button } from '@/components/ui/button';
import {
  ContextMenu,
  ContextMenuContent,
  ContextMenuItem,
  ContextMenuSeparator,
  ContextMenuTrigger,
} from '@/components/ui/context-menu';
import { Dialog, DialogClose, DialogContent, DialogDescription, DialogTitle } from '@/components/ui/dialog';
import { Progress } from '@/components/ui/progress';
import { useEnvironment, useNearby } from './env';
import { imageSource } from './state';
import { useChatStore } from './store';
import type { ImageProgress, ToolCall, ToolImage } from './types';

/**
 * How far the image or the video tool is, as a share of one bar. Nothing when the stage has
 * no measure. A video's stages are an image's, but for reading a picture.
 */
export function progressFraction(progress: ImageProgress | undefined): number | null {
  if (progress?.stage === 'loading') return Math.min(1, Math.max(0, progress.fraction));
  if (progress?.stage === 'denoising' && progress.total > 0)
    return Math.min(1, Math.max(0, progress.step / progress.total));
  return null;
}

/**
 * While an image or a video is being made: a bar under the row's header. The words are the
 * row's status.
 */
export function ToolProgressBar({
  progress,
  label,
  testid,
}: {
  progress: ImageProgress | undefined;
  label: string;
  testid: 'tool-image-progress' | 'tool-video-progress';
}) {
  const fraction = progressFraction(progress);
  return (
    <div data-testid={testid} data-stage={progress?.stage ?? 'starting'} className="px-2 pt-1 pb-2">
      <Progress
        aria-label={label}
        value={fraction === null ? null : Math.round(100 * fraction)}
        // A stage with no measure pulses instead of standing still at nothing.
        className={fraction === null ? 'h-1 animate-pulse bg-primary/40' : 'h-1'}
      />
    </div>
  );
}

/**
 * The eye at the end of the header of a call that made a picture or a video: it hides what
 * the call made, leaving a gray box of its size, or shows it again. Open while it is shown,
 * struck through while it is hidden. The app keeps the choice with each picture and video,
 * and says what the eye does in its own words when the row carries them (`visibility`).
 */
export function MediaVisibilityButton({
  call,
  made,
  noun,
}: {
  call: ToolCall;
  made: { id: string; hidden?: boolean }[];
  noun: 'Image' | 'Video';
}) {
  const store = useChatStore();
  const hidden = call.visibility?.hidden ?? made.every((item) => item.hidden);
  const Icon = hidden ? EyeOffIcon : EyeIcon;
  const toggle = () => {
    for (const item of made) void store.act('setImageHidden', { id: item.id, hidden: !hidden });
  };
  return (
    <IconButton
      label={call.visibility?.title ?? (hidden ? 'Show ' : 'Hide ') + noun}
      tip={call.visibility?.help ?? (hidden ? 'Show the ' : 'Hide the ') + noun.toLowerCase()}
      data-testid="tool-call-visibility"
      data-hidden={hidden}
      onClick={toggle}
      className="mr-0.5 text-muted-foreground"
    >
      <Icon />
    </IconButton>
  );
}

/**
 * The picture `generate_image` made, under its call's header whether or not the row is
 * open: at half its pixel size, or as wide as the transcript allows. The snapshot's small
 * stand-in is shown until the picture itself has arrived. Clicking opens it larger; the
 * menu on it copies it or saves it, both done by the app, or hides it. Hidden, a gray box
 * of the same size stands in its place, and the picture is neither drawn nor asked for.
 */
export function GeneratedImage({ image }: { image: ToolImage }) {
  const store = useChatStore();
  const { pictures, scroll, layout } = useEnvironment();
  const [node, near] = useNearby(scroll);
  const [viewing, setViewing] = useState(false);
  const picture = useSyncExternalStore(pictures.subscribe, () => pictures.get(image.id));
  const { width, height } = image;
  const sized = Boolean(width && height);
  const hidden = Boolean(image.hidden);
  useEffect(() => {
    if (sized && !hidden && (near || viewing)) pictures.load(image.id);
  }, [pictures, image.id, sized, hidden, near, viewing]);
  // A picture hidden while it was open larger is closed, and stays closed when shown again.
  useEffect(() => {
    if (hidden) setViewing(false);
  }, [hidden]);
  const failed = !sized || (!hidden && picture?.state === 'failed');
  useLayoutEffect(layout, [layout, failed]);
  if (failed) {
    return (
      <div
        ref={node}
        data-testid="tool-image-missing"
        className="flex items-center gap-2 px-2 pt-1 pb-2 text-sm text-muted-foreground"
      >
        <ImageOffIcon className="size-4 shrink-0" aria-hidden />
        The image could not be shown.
      </div>
    );
  }
  const full = picture?.state === 'ready' ? picture.source : null;
  // A model never supplies this address: only the app's own PNG or JPEG bytes are drawn.
  const source = hidden ? null : (full ?? imageSource(image.thumbnail));
  const copy = () => void store.act('copyImage', { id: image.id });
  const save = () => void store.act('saveImage', { id: image.id });
  const toggle = () => void store.act('setImageHidden', { id: image.id, hidden: !hidden });
  const points = { width: (width as number) / 2, height: (height as number) / 2 };
  const box = { width: `min(100%, ${points.width}px)`, aspectRatio: `${width} / ${height}` };
  return (
    <div ref={node} className="px-2 pt-1 pb-2">
      <ContextMenu>
        <ContextMenuTrigger asChild>
          {hidden ? (
            <div
              role="img"
              data-testid="tool-image-hidden"
              data-id={image.id}
              aria-label="Image hidden"
              style={box}
              className="chrome flex flex-col items-center justify-center gap-1.5 rounded-md bg-accent text-sm text-muted-foreground"
            >
              <EyeOffIcon className="size-5" aria-hidden />
              Image hidden
            </div>
          ) : (
            <Hint text="Show the image larger" side="top" align="start">
              <button
                type="button"
                data-testid="tool-image"
                data-id={image.id}
                data-full={Boolean(full)}
                aria-label={image.label}
                onClick={() => setViewing(true)}
                style={box}
                className="block cursor-zoom-in overflow-hidden rounded-md bg-muted"
              >
                {source ? (
                  <img src={source} alt="" draggable={false} className="size-full object-cover" />
                ) : (
                  <span className="block size-full animate-pulse bg-accent" />
                )}
              </button>
            </Hint>
          )}
        </ContextMenuTrigger>
        <ContextMenuContent data-testid="tool-image-menu">
          <ContextMenuItem data-testid="tool-image-copy" onSelect={copy}>
            <CopyIcon />
            Copy Image
          </ContextMenuItem>
          <ContextMenuItem data-testid="tool-image-save" onSelect={save}>
            <DownloadIcon />
            Save Image…
          </ContextMenuItem>
          <ContextMenuSeparator />
          <ContextMenuItem data-testid="tool-image-visibility" data-hidden={hidden} onSelect={toggle}>
            {hidden ? <EyeIcon /> : <EyeOffIcon />}
            {hidden ? 'Show Image' : 'Hide Image'}
          </ContextMenuItem>
        </ContextMenuContent>
      </ContextMenu>
      <Dialog open={viewing && !hidden} onOpenChange={setViewing}>
        <DialogContent
          data-testid="image-viewer"
          showCloseButton={false}
          className="flex w-fit max-w-none flex-col gap-0 overflow-hidden p-0"
        >
          <header className="chrome flex h-10 shrink-0 items-center gap-1 border-b pr-1.5 pl-4">
            <DialogTitle className="text-sm font-semibold">{image.label}</DialogTitle>
            <DialogDescription className="ml-1 text-xs tabular-nums">
              {width} × {height}
            </DialogDescription>
            <span className="min-w-4 flex-1" />
            <Button variant="ghost" size="sm" data-testid="image-viewer-copy" onClick={copy}>
              <CopyIcon />
              Copy Image
            </Button>
            <Button variant="ghost" size="sm" data-testid="image-viewer-save" onClick={save}>
              <DownloadIcon />
              Save Image…
            </Button>
            <DialogClose asChild>
              <IconButton label="Close" data-testid="image-viewer-close">
                <XIcon />
              </IconButton>
            </DialogClose>
          </header>
          <div className="bg-muted p-3">
            <div
              // Its own pixels at most, and never more than the window can show whole.
              style={{
                width: `min(${width}px, 100vw - 4rem, (100vh - 8rem) * ${(width as number) / (height as number)})`,
                aspectRatio: `${width} / ${height}`,
              }}
              className="overflow-hidden rounded-md bg-accent"
            >
              {source ? (
                <img
                  data-testid="image-viewer-image"
                  data-full={Boolean(full)}
                  src={source}
                  alt={image.label}
                  draggable={false}
                  className="size-full object-cover"
                />
              ) : null}
            </div>
          </div>
        </DialogContent>
      </Dialog>
    </div>
  );
}
