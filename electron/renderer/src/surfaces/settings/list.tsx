import { ChevronDownIcon, EllipsisIcon, type LucideIcon } from 'lucide-react';
import type { ReactNode } from 'react';
import { EmptyState } from '@/components/empty-state';
import { IconButton } from '@/components/icon-button';
import { Button } from '@/components/ui/button';
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu';
import { useSettingsStore } from './store';

// What the MCP Servers and Skills tabs share: the ways to add to their list, in one menu
// at the top of the page, or as buttons in the middle of it while the list is empty; and
// a menu for the file or the folder the list is kept in.

/** One way to add to a list, and the command that does it. */
export interface Way {
  id: string;
  icon: LucideIcon;
  name: string;
  /** What it takes. */
  note: string;
  command: string;
  disabled?: boolean;
}

export function AddMenu({ ways, ...props }: { ways: Way[]; 'data-testid': string }) {
  const store = useSettingsStore();
  return (
    <DropdownMenu>
      <DropdownMenuTrigger asChild>
        <Button variant="outline" {...props}>
          Add
          <ChevronDownIcon className="size-3.5" />
        </Button>
      </DropdownMenuTrigger>
      <DropdownMenuContent align="end" className="w-76">
        {ways.map(({ id, icon: Icon, name, note, command, disabled }) => (
          <DropdownMenuItem
            key={id}
            data-testid={id}
            disabled={disabled}
            onSelect={() => void store.act(command)}
            className="items-start gap-2.5"
          >
            <Icon className="mt-px" />
            <span className="flex flex-col">
              {name}
              <span className="text-xs text-muted-foreground">{note}</span>
            </span>
          </DropdownMenuItem>
        ))}
      </DropdownMenuContent>
    </DropdownMenu>
  );
}

/** What is done with the file or the folder itself, which is not often, under where it is. */
export function MoreMenu({
  label,
  path,
  children,
  ...props
}: {
  label: string;
  path: string | undefined;
  children: ReactNode;
  'data-testid': string;
}) {
  return (
    <DropdownMenu>
      <DropdownMenuTrigger asChild>
        <IconButton label={label} {...props}>
          <EllipsisIcon />
        </IconButton>
      </DropdownMenuTrigger>
      <DropdownMenuContent align="end" className="max-w-80">
        {path ? (
          <DropdownMenuLabel data-testid="list-path" className="font-normal wrap-anywhere select-text">
            {path}
          </DropdownMenuLabel>
        ) : null}
        {children}
      </DropdownMenuContent>
    </DropdownMenu>
  );
}

/** An empty list says what goes in it, and has the ways to add to it as buttons. */
export function EmptyList({
  icon,
  headline,
  note,
  ways,
  ...props
}: {
  icon: LucideIcon;
  headline: string;
  note: string;
  ways: Way[];
  'data-testid': string;
}) {
  const store = useSettingsStore();
  return (
    <EmptyState
      size="card"
      icon={icon}
      title={headline}
      description={note}
      actions={ways.map(({ id, icon: Icon, name, command, disabled }, index) => (
        <Button
          key={id}
          size="lg"
          variant={index ? 'outline' : 'default'}
          data-testid={id}
          disabled={disabled}
          onClick={() => void store.act(command)}
        >
          <Icon />
          {name}
        </Button>
      ))}
      {...props}
    />
  );
}

/** What the last thing done to the list came to. */
export function Notice({ children, ...props }: { children: ReactNode; 'data-testid': string }) {
  return (
    <p role="status" className="-mt-2 text-sm text-muted-foreground select-text" {...props}>
      {children}
    </p>
  );
}
