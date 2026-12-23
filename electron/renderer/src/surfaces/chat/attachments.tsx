import { cn } from 'cn';
import { FileTextIcon, FileTypeIcon, ImageIcon, XIcon, type LucideIcon } from 'lucide-react';
import { useEffect, useState } from 'react';
import { IconButton } from '@/components/icon-button';
import { Spinner } from '@/components/spinner';
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/popover';
import { imageSource } from './state';
import { useChatStore } from './store';
import type { AttachmentChip, AttachmentKind, AttachmentPreview } from './types';

function Preview({ file }: { file: AttachmentChip }) {
  const store = useChatStore();
  const [info, setInfo] = useState<AttachmentPreview | null>(null);
  useEffect(() => {
    let current = true;
    // The bytes cross to this window only now, when the chip is opened.
    store.request<AttachmentPreview>('attachmentPreview', { id: file.id }).then(
      (preview) => current && preview && setInfo(preview),
      () => current && store.failure()
    );
    return () => {
      current = false;
    };
  }, [store, file.id]);
  const image = imageSource(info?.image);
  return (
    <div data-testid="attachment-preview" className="flex flex-col gap-2">
      <div>
        <div className="font-medium break-all">{file.name}</div>
        <div className="text-xs text-muted-foreground">{file.detail}</div>
        {info?.note ? <div className="text-xs text-muted-foreground">{info.note}</div> : null}
      </div>
      {image ? (
        <img
          data-testid="preview-image"
          src={image}
          alt={file.name}
          className="max-h-[60vh] max-w-full self-start rounded-md border object-contain"
        />
      ) : info ? (
        <pre
          data-testid="preview-text"
          className="max-h-[50vh] overflow-auto rounded-md border bg-code p-2 font-mono text-mono whitespace-pre-wrap text-code-foreground select-text"
        >
          {info.text || ''}
        </pre>
      ) : null}
    </div>
  );
}

/** What a file is: text, a PDF, or an image whose small picture could not be made. */
const kindIcons: Record<AttachmentKind, LucideIcon> = { text: FileTextIcon, pdf: FileTypeIcon, image: ImageIcon };

function Chip({ file, onRemove }: { file: AttachmentChip; onRemove?: () => void }) {
  const [open, setOpen] = useState(false);
  const thumbnail = imageSource(file.image);
  const KindIcon = kindIcons[file.kind] ?? FileTextIcon;
  return (
    <div
      data-testid="attachment-chip"
      data-id={file.id}
      className="chrome flex h-9 max-w-64 items-center rounded-lg border bg-card text-card-foreground"
    >
      <Popover open={open} onOpenChange={setOpen}>
        <PopoverTrigger asChild>
          <button
            type="button"
            data-testid="attachment-open"
            className={cn(
              'flex h-full min-w-0 items-center gap-2 rounded-lg pr-2 pl-1 text-left hover:bg-accent',
              !onRemove && 'pr-3'
            )}
          >
            {thumbnail ? (
              <img src={thumbnail} alt="" className="size-7 shrink-0 rounded-md object-cover" />
            ) : (
              <span
                data-testid="attachment-icon"
                data-kind={file.kind}
                className="grid size-7 shrink-0 place-items-center rounded-md bg-muted text-muted-foreground"
              >
                <KindIcon className="size-4" aria-hidden />
              </span>
            )}
            <span className="flex min-w-0 flex-col">
              <span className="truncate text-xs leading-4 font-medium">{file.name}</span>
              <span className="truncate text-xs leading-4 text-muted-foreground">{file.detail}</span>
            </span>
          </button>
        </PopoverTrigger>
        <PopoverContent align="start" className="w-[min(34rem,calc(100vw-2rem))] p-3">
          <Preview file={file} />
        </PopoverContent>
      </Popover>
      {onRemove ? (
        <IconButton
          label={'Remove ' + file.name}
          size="icon-sm"
          className="mr-1"
          data-testid="attachment-remove"
          onClick={onRemove}
        >
          <XIcon />
        </IconButton>
      ) : null}
    </div>
  );
}

/** The files on a message, in the composer, or in the message being edited. */
export function Chips({
  files,
  reading = false,
  owner,
  className,
  ...props
}: {
  files: AttachmentChip[] | undefined;
  reading?: boolean;
  /** Whose files these are, if they can still be removed. */
  owner?: 'composer' | 'edit';
  className?: string;
} & React.ComponentProps<'div'>) {
  const store = useChatStore();
  if (!files?.length && !reading) return null;
  return (
    <div className={cn('flex flex-wrap items-center gap-2', className)} {...props}>
      {(files ?? []).map((file) => (
        <Chip
          key={file.id}
          file={file}
          onRemove={
            owner
              ? () => void store.act('removeAttachment', { id: file.id, edit: owner === 'edit' })
              : undefined
          }
        />
      ))}
      {reading ? (
        // A PDF of very many pages can take a long while, and Send waits for it: the button
        // stops reading, and the files still being read are not attached.
        <span data-testid="attachments-reading" className="flex items-center gap-1 text-xs text-muted-foreground">
          <Spinner />
          Reading…
          {owner ? (
            <IconButton
              label="Stop Reading"
              tip="Stop reading. The files still being read are not attached."
              size="icon-sm"
              data-testid="attachments-stop-reading"
              onClick={() => void store.act('cancelReading', { edit: owner === 'edit' })}
            >
              <XIcon />
            </IconButton>
          ) : null}
        </span>
      ) : null}
    </div>
  );
}
