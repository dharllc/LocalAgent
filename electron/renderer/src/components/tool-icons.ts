import {
  BookIcon,
  DownloadIcon,
  FileTextIcon,
  FilmIcon,
  FolderIcon,
  ImageIcon,
  PencilLineIcon,
  PuzzleIcon,
  SearchIcon,
  SquareDashedIcon,
  SquarePenIcon,
  SquareTerminalIcon,
  Trash2Icon,
  type LucideIcon,
} from 'lucide-react';

/**
 * The icon of each tool, the same beside a call in a chat and beside the tool in Settings >
 * Agent. The app says which tool it is; a window never guesses from a name.
 */
export const toolIcons = {
  list_files: FolderIcon,
  read_file: FileTextIcon,
  search: SearchIcon,
  write_file: SquarePenIcon,
  edit_file: PencilLineIcon,
  run_command: SquareTerminalIcon,
  use_skill: BookIcon,
  save_skill: DownloadIcon,
  remove_skill: Trash2Icon,
  generate_image: ImageIcon,
  generate_video: FilmIcon,
  server: PuzzleIcon,
  unknown: SquareDashedIcon,
} satisfies Record<string, LucideIcon>;
