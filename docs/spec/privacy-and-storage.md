# Privacy and storage

LocalAgent runs models on your Mac. It has no telemetry and never logs conversation content. The app stays offline unless you enable [Remote Control](remote-control.md). Commands and MCP servers run as separate programs and can use the network.

## The two modes

Choose a mode when you start a chat. It stays fixed for that chat.

| | Saved chat (⌘N) | Zero retention chat (⇧⌘N) |
|---|---|---|
| Messages, thinking, attachments, generated media and tool results | Saved locally | In memory until the window closes |
| Chat settings, working folder and selected servers | Saved locally | In memory only |
| Always Allow | Applies across saved chats and scheduled agents within its scope | Starts with no grants. New grants last for this chat only. |
| Local usage metrics | Kept | Kept |
| Sidebar, Remote Control and trace export | Available | Unavailable |

Neither mode saves drafts or queued messages. [Attachments](attachments.md) include the file name and extracted text or a normalized image. LocalAgent omits the original path and image metadata.

## How zero retention chats are held

Closing the window discards the conversation and its prompt cache. The chat cannot change the default folder or save or remove skills. macOS can page memory to disk.

Both modes record [usage metrics](analytics.md) such as timestamps, model, privacy mode, token counts, speed, tool category and outcome. These records can show when you used a model. They contain no conversation content, chat identifier, file name, server name or tool arguments. Analytics exports include the privacy mode in the `anonymous` column.

## Tool calls and results

An agent can read and search the folder you choose without asking. [Permissions](agent-tools.md#permissions) cover writes, edits, commands and MCP calls. Closing or deleting a chat does not undo changes. Commands can access files outside the folder. [MCP servers](mcp.md#privacy) receive the arguments of each call and may keep them.

A saved chat includes tool arguments and results. **Copy Trace (Unredacted)** copies the whole [trace](trace-export.md) to the clipboard, including any secrets in those messages or results. Keep it private.

## Database

The app stores saved chats and analytics in `~/Library/Application Support/LocalAgent Electron/`. Treat this folder as private. It also holds skills, task files, screenshot organizer history and MCP configuration. Environment values in `mcp.json` are plain text. Organizer names and reasons may reveal screenshot contents.

### Search

Sidebar search matches titles, message text and thinking. It skips tool calls, results and attachments. Case-insensitive matching covers ASCII letters only.

## Deleting data

Delete an individual saved chat from the sidebar. **Settings → Privacy** offers three broader choices.

- **Delete All Chats** removes saved chats, including attachments, generated media and tool results. Analytics and saved permissions remain.
- **Delete All Analytics** removes response and tool metrics. Saved chats remain.
- **Delete Everything** does both and removes saved model choices and settings, prompts, aliases, permissions, the default working folder, MCP configuration, skills, tasks, task history and files in each task's own folder. It stops the screenshot organizer and removes its settings and history.

Deleting a task separately leaves its chats. **Delete Everything** leaves zero retention chats open. It preserves model downloads, external working folders, filed screenshots, exported files and phone pairing. To [revoke phone access](remote-control.md#revoking-access), choose **LocalAgent → Remote Control… → Turn Off and Forget**.

If a deletion fails, some data may already be gone. Deleting data from the app does not guarantee physical erasure from an SSD or remove backups.

## Tests that must exist

Verify that zero retention chats persist only content-free metrics, that deleting chats and analytics works independently, and that desktop pages and model inference stay offline. Network tests cover the processes and actions exercised, excluding separate commands and MCP servers.
