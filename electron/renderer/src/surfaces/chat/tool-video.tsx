import { DownloadIcon, EyeIcon, EyeOffIcon, VideoOffIcon } from 'lucide-react';
import { useEffect, useLayoutEffect, useSyncExternalStore } from 'react';
import {
  ContextMenu,
  ContextMenuContent,
  ContextMenuItem,
  ContextMenuSeparator,
  ContextMenuTrigger,
} from '@/components/ui/context-menu';
import { useEnvironment, useNearby } from './env';
import { useChatStore } from './store';
import type { ToolVideo } from './types';

/**
 * The video `generate_video` made, under its call's header whether or not the row is
 * open: at half its pixel size, or as wide as the transcript allows. A box of that size
 * stands in for it until its bytes have arrived; then it plays from an object URL, never
 * by itself. The menu on it saves it, which the app does, or hides it. Hidden, a gray box
 * of the same size stands in its place, and the video is neither drawn nor asked for.
 */
export function GeneratedVideo({ video }: { video: ToolVideo }) {
  const store = useChatStore();
  const { videos, scroll, layout } = useEnvironment();
  const [node, near] = useNearby(scroll);
  const clip = useSyncExternalStore(videos.subscribe, () => videos.get(video.id));
  const width = video.width ?? 0;
  const height = video.height ?? 0;
  const sized = width > 0 && height > 0;
  const hidden = Boolean(video.hidden);
  // Held from the moment the row is drawn, so the video is let go when the row goes.
  useEffect(() => videos.hold(video.id), [videos, video.id]);
  useEffect(() => {
    if (sized && !hidden && near) videos.load(video.id);
  }, [videos, video.id, sized, hidden, near]);
  const failed = !sized || (!hidden && clip?.state === 'failed');
  useLayoutEffect(layout, [layout, failed]);
  if (failed) {
    return (
      <div
        ref={node}
        data-testid="tool-video-missing"
        className="flex items-center gap-2 px-2 pt-1 pb-2 text-sm text-muted-foreground"
      >
        <VideoOffIcon className="size-4 shrink-0" aria-hidden />
        The video could not be shown.
      </div>
    );
  }
  const source = !hidden && clip?.state === 'ready' ? clip.source : null;
  const save = () => void store.act('saveVideo', { id: video.id });
  const toggle = () => void store.act('setImageHidden', { id: video.id, hidden: !hidden });
  const box = { width: `min(100%, ${width / 2}px)`, aspectRatio: `${width} / ${height}` };
  return (
    <div ref={node} className="px-2 pt-1 pb-2">
      <ContextMenu>
        <ContextMenuTrigger asChild>
          {hidden ? (
            <div
              role="img"
              data-testid="tool-video-hidden"
              data-id={video.id}
              aria-label="Video hidden"
              style={box}
              className="chrome flex flex-col items-center justify-center gap-1.5 rounded-md bg-accent text-sm text-muted-foreground"
            >
              <EyeOffIcon className="size-5" aria-hidden />
              Video hidden
            </div>
          ) : (
            <div
              data-testid="tool-video"
              data-id={video.id}
              data-ready={Boolean(source)}
              style={box}
              className="overflow-hidden rounded-md bg-muted"
            >
              {source ? (
                // The app's own MP4, from memory. It plays when the user starts it, and the
                // controls Chromium would add for saving it, casting it or taking it out of
                // the window are left out: Save Video… is the app's.
                <video
                  data-testid="tool-video-player"
                  src={source}
                  controls
                  playsInline
                  preload="metadata"
                  controlsList="nodownload nofullscreen noremoteplayback"
                  disablePictureInPicture
                  disableRemotePlayback
                  aria-label={video.label}
                  onError={() => videos.fail(video.id)}
                  className="size-full object-contain"
                />
              ) : (
                <span className="block size-full animate-pulse bg-accent" />
              )}
            </div>
          )}
        </ContextMenuTrigger>
        <ContextMenuContent data-testid="tool-video-menu">
          <ContextMenuItem data-testid="tool-video-save" onSelect={save}>
            <DownloadIcon />
            Save Video…
          </ContextMenuItem>
          <ContextMenuSeparator />
          <ContextMenuItem data-testid="tool-video-visibility" data-hidden={hidden} onSelect={toggle}>
            {hidden ? <EyeIcon /> : <EyeOffIcon />}
            {hidden ? 'Show Video' : 'Hide Video'}
          </ContextMenuItem>
        </ContextMenuContent>
      </ContextMenu>
    </div>
  );
}
