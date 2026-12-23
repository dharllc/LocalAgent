import { CheckIcon, CopyIcon } from 'lucide-react';
import { useEffect, useRef, useState, type ComponentProps } from 'react';
import { IconButton } from '@/components/icon-button';

/** Confirms a copy at once: a green check for two seconds, started again by another click. */
export function CopyButton({
  copy,
  ...props
}: Omit<ComponentProps<typeof IconButton>, 'children' | 'onClick'> & { copy: () => Promise<unknown> }) {
  const [copied, setCopied] = useState(false);
  const timer = useRef(0);
  useEffect(() => () => window.clearTimeout(timer.current), []);
  return (
    <IconButton
      {...props}
      data-copied={copied || undefined}
      onClick={() => {
        copy()
          .then(() => {
            setCopied(true);
            window.clearTimeout(timer.current);
            timer.current = window.setTimeout(() => setCopied(false), 2000);
          })
          .catch(() => {});
      }}
    >
      {copied ? <CheckIcon className="text-success" /> : <CopyIcon />}
    </IconButton>
  );
}
