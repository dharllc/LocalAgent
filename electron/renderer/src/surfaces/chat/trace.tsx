import { XIcon } from 'lucide-react';
import { IconButton } from '@/components/icon-button';
import { Notice } from '@/components/notice';
import { useChat, useChatStore } from './store';

/**
 * The line across the conversation that says how the last Copy Trace went
 * (docs/spec/trace-export.md). Copy Trace itself asks nothing: the page sends the chat's id,
 * the app reads the chat, builds the trace and puts it on the clipboard.
 */
export function TraceBanner() {
  const store = useChatStore();
  const notice = useChat((s) => s.trace?.notice);
  // While the trace is made, the line says so until it is done: there is nothing to dismiss.
  const busy = useChat((s) => Boolean(s.trace?.busy));
  if (!notice) return null;
  return (
    <div className="overflow-hidden [scrollbar-gutter:stable_both-edges]">
      <div className="mx-auto w-full max-w-[800px] px-6 pt-2">
        <Notice
          tone={notice.tone}
          role="status"
          data-testid="banner-trace"
          actions={
            busy ? null : (
              <IconButton
                label="Dismiss"
                size="icon-sm"
                data-testid="trace-dismiss"
                onClick={() => void store.act('dismissTrace')}
              >
                <XIcon />
              </IconButton>
            )
          }
        >
          {notice.text}
        </Notice>
      </div>
    </div>
  );
}
