import type {
  Generation,
  SelectedServer,
  ServerEditor,
  ServerImport,
  ServerRow,
  Servers,
  SettingID,
  SettingRow,
  SettingsSnapshot,
  SkillEditor,
  SkillRow,
  Skills,
} from '../../renderer/src/surfaces/settings/types';

// The unit tests in tests/renderer build their snapshots with the same helpers.
type Sections = 'general' | 'models' | 'generation' | 'agent' | 'servers' | 'skills' | 'privacy';
export type SettingsOverrides = Partial<Omit<SettingsSnapshot, Sections>> & {
  [Section in Sections]?: Partial<NonNullable<SettingsSnapshot[Section]>> | (Section extends 'skills' ? null : never);
};

export function settings(overrides?: SettingsOverrides): SettingsSnapshot;
export function setting(id: SettingID, extra?: Partial<SettingRow>): SettingRow;
export const modelGeneration: Generation;
export const videoToolOff: Agent & { videoTool: NonNullable<Agent['videoTool']> };
export const noServers: Servers;
export const serverEditor: ServerEditor;
export const serverImport: ServerImport;
export const serverRows: ServerRow[];
export const selectedServer: SelectedServer;
export const noSkills: Skills;
export const skillEditor: SkillEditor;
export const skillRows: SkillRow[];
export const skillSource: string;
export const filesystemID: string;
export const githubID: string;
