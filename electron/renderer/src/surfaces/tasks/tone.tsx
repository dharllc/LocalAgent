import { Spinner } from '@/components/spinner';
import { StatusMark, type StatusKind } from '@/components/status-mark';
import type { Tone } from './types';

// The app says how a state reads; the window only draws the mark for it. The words
// beside the mark say the state, so the mark is not read out.
const marks: Record<Exclude<Tone, 'running'>, StatusKind> = {
  off: 'off',
  ok: 'running',
  warning: 'warning',
  error: 'failed',
};

/** The mark before the task's state, a run, or one screenshot of a run. */
export function ToneMark({ tone, className }: { tone: Tone; className?: string }) {
  if (tone === 'running') return <Spinner className={className ? 'size-4 ' + className : 'size-4'} />;
  return <StatusMark kind={marks[tone]} className={className} />;
}
