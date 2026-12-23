// What main/preload.cjs exposes to every window. A surface sends UI intents and
// rereads its state when told that something changed; it holds no model of its own.
export interface Bridge {
  request<T = unknown>(command: string, args?: Record<string, unknown>): Promise<T>;
  attachFiles(files: File[], editing?: boolean, expectedChatID?: string): Promise<unknown>;
  onChange(listener: () => void): () => void;
  onCommand(listener: (name: string, args?: Record<string, unknown>) => void): () => void;
}

declare global {
  interface Window {
    localAgent: Bridge;
  }
}

export const bridge = (): Bridge => window.localAgent;
