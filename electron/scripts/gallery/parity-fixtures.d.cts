import type { ChatSettings, GenerationSetting, GenerationSettingID, SystemPrompt } from '../../renderer/src/surfaces/chat/types';

// The unit tests in tests/renderer build their snapshots with the same helpers.
export function chatSettings(
  rows?: Partial<Record<GenerationSettingID, Partial<GenerationSetting>>>,
  systemPrompt?: Partial<SystemPrompt>
): ChatSettings;
/** What a row says when this chat sets it. */
export const own: { sourceLabel: string; overridden: true };
