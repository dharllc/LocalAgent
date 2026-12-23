# User interface

The chat, Settings, Analytics and Tasks windows are drawn in Chromium with React and shadcn/ui from snapshots the Swift view models supply. Every label and count comes from a view model, and the renderer sends one command per control. macOS draws the menu-bar icon, the application menus, file and folder panels, the link confirmation and the WebKit viewer for model HTML. [Architecture](architecture.md#the-app) · [Decisions](../decisions.md)

Light and dark follow Settings > General > Appearance. A zero retention window is always dark. Colors come from the tokens in `electron/renderer/src/styles/`.

## Windows

| Window | Opens from |
|---|---|
| Chat, several, with macOS tabs | File > New Chat, New Zero Retention Chat, New Agent Chat…, New Tab |
| Settings, one | LocalAgent > Settings…, the sidebar, the menu-bar icon, chat buttons that lead to a section |
| Analytics, one | Window > Analytics, the sidebar, the menu-bar icon |
| Tasks, one | Window > Tasks, **Scheduled** in the sidebar |

Opening a single window again brings it forward. Saved chat windows reopen on relaunch, and zero retention ones do not. Closing the last window leaves the app running, so scheduled tasks still start. **LocalAgent > Remote Control…** opens the pairing dialog ([remote-control.md](remote-control.md)). The menu-bar icon (on by default) offers New Chat, New Zero Retention Chat, Analytics, Settings… and Quit.

## Chat window

**Sidebar.** Under **New Chat**, **Scheduled** and search are the saved chats grouped by date. At the foot are **Settings**, the version (it opens a changelog page) and the Analytics button. It is 240 points wide (200 to 360) and collapsible. Zero retention windows have none. A row has the title and at most one mark ([Chats that keep working](#chats-that-keep-working)). Its menu has **Copy Trace (Unredacted)**, which puts the chat's whole saved conversation on the clipboard ([trace-export.md](trace-export.md)), and **Delete Chat…**, which asks first.

**Toolbar.** The sidebar button or the **Zero retention** badge; at the right the chat's settings (a sliders button) and, in an agent chat that changed files, the inspector button.

**Transcript.**

- Markdown with highlighted code. Links ask before they open. Model output is drawn as text, never as markup.
- A fenced `html` block has a **Page / Text / Code** switch. Page uses the isolated native viewer, and Settings > General > Show HTML as a page sets where blocks start. A block still streaming is Text, and one over 8,000 bytes or 250 tags stays code.
- Until a response has text, a line says what is happening, such as "Waiting for model" or "Reading the prompt…".
- Thinking is a "Thinking" line above the answer, open until the answer starts when **Show thinking as it arrives** is on.
- Every message has copy. The last exchange also has regenerate and edit-and-resend.
- A marker reads "Earlier messages are no longer in the model's context" once a conversation is trimmed ([inference.md](inference.md)).
- A tool call is one line: the tool, what it acts on, and how long it took or how it ended. A click opens its arguments and output. When an agent's run finishes, its steps fold into one summary line, left open if it ended without an answer.
- A permission prompt replaces the call's line: the diff or command, then **Deny**, **Always Allow in This Folder** (**Always Allow This Tool** for MCP) and **Allow Once**. Esc denies and ⌘↩ allows once ([agent-tools.md](agent-tools.md)).

**Composer.** One box with attachment chips, text and controls. Return sends, Shift-Return adds a line. While the model answers, Send becomes **Add to queue** beside Stop.

- **Attach files**, drop files on the chat, or paste ([attachments.md](attachments.md)).
- Agent chats add the working folder (**Choose Working Folder…** until the first message), the permission button (**Ask First** or **Always Allow**, with **Ask Before Each Change** and **Always Allow in This Folder…**) and **Tools**, which lists MCP servers and skills.
- At the right: the context meter, the model picker and Send. File and folder panels are the system's, and the page never receives a path.

A new chat shows one choice, **Chat** or **Agent**, fixed at the first message. The inspector (⌥⌘I) lists the files an agent changed. Closing a zero retention window discards its chat without asking.

## Context meter

A ring beside the model picker shows how much of the context window is in use. The window is the model's maximum or the context window setting when lower. With no window it shows a count and no ring, and a chat with no model has no meter.

- After a response the number is exact: its prompt tokens plus its output tokens. While a response streams, the engine's token count is added.
- Once the next prompt has been unchanged for 0.3 seconds, the chat asks the inference service to count it: system prompt, tool definitions, messages, composer text and images. The service answers only when the chat's model is already in memory and idle. The meter never loads a model and never counts on every key.
- Otherwise it estimates at one token per four bytes and words the number as an estimate ("about 14,100 of 262,144"). Images are not estimated.
- After another model is selected the number is an estimate until that model counts. In an agent chat the tool definitions count only once a turn has found them.
- The ring is quiet below 75%, amber from 75% and red from 90%, with the percentage. Hover or click shows the breakdown.
- Nothing about the meter is stored in either mode. It keeps numbers and fingerprints, never text.

## Queued messages

A message sent while the chat is busy waits in a numbered list above the composer, with its attachments. The first goes out when the turn ends with an answer.

- A row is dragged, or moved with its menu: **Send Next**, **Move Up**, **Move Down**, **Remove from Queue**. Five rows show and more scroll.
- The queue pauses, with "paused" and **Resume** in its heading, when the turn ends any other way (Stop, a failure, the step limit) or the next message cannot go: no model, a folder or server gone, an open memory question. Stop never starts the next message. A message sent from the composer while paused goes to the end and resumes the queue.
- The queue is never saved. Closing the window, deleting the chat or quitting drops it.

## Chats that keep working

A turn runs to its end whether or not its chat is on screen.

- Moving to another chat does not stop it.
- Three chats answer at once (one to four in Settings > Models). Another waits.
- Stop (which also pauses the queue), closing the chat's window, deleting the chat and quitting stop a turn.
- Quitting stops every turn, saves what each produced, stops MCP servers, then exits. The wait is capped at 3 seconds.
- While Delete All Chats or Delete Everything runs, windows keep typed text but cannot send.

Sidebar marks are kept in memory only:

| Mark | Meaning |
|---|---|
| Spinner | The model is loading or answering, or tools are running |
| Orange hand | A tool call waits for a decision. It beats the spinner. A prompt is never answered from the sidebar. |
| Blue dot, semibold title | The turn ended while the chat was off screen. Opening it clears the mark. |

## Analytics and Tasks

**Analytics** has filters, **Export All Rows (CSV)**, totals, a model table, a speed chart and a **Tools** section ([analytics.md](analytics.md)). **Tasks** lists scheduled tasks with **New task**, **Run now** and recent runs that open their chats ([tasks.md](tasks.md), [screenshot-organizer.md](screenshot-organizer.md)).

## Settings

The window opens at 860 by 660 points, with sections down the left. Everything saves as it changes. Only dialogs have Save or Create.

| Section | Contents |
|---|---|
| General | Appearance, **New chats start as**, the menu-bar icon, **Show speed and token counts**, **Show thinking as it arrives**, **Show HTML as a page** |
| Models | Chat, image and video models with a switch and alias each, a model's own generation settings, **Defaults for every model**, model folders, **Unload models when idle for**, **Chats that answer at once** ([models.md](models.md)) |
| Agent | Tools on or off (including image and video generation), **Folders set to always allow** with **Revoke**, **Steps in one turn** (1 to 10,000) |
| MCP Servers | Servers with a status mark, added by paste, coding agent or form ([mcp.md](mcp.md)) |
| Skills | Skills with a switch, and whether the agent may save skills ([skills.md](skills.md)) |
| Privacy | **Delete All Chats…**, **Delete All Analytics…**, **Delete Everything…** ([privacy-and-storage.md](privacy-and-storage.md#deleting-data)) |

A model, server or skill is one line that opens in place. Chat buttons such as **Defaults…** and **Skills…** open Settings on the matching section. The chat's settings popover edits the chat's own layer of the generation settings, with **Reset All** ([inference.md](inference.md)).

## Keyboard shortcuts

| Shortcut | Action |
|---|---|
| ⌘N, ⇧⌘N, ⌘T | New chat, zero retention chat, tab |
| ⌘K | Model picker |
| ⌘. | Stop generating |
| ⌥⌘I, ⌃⌘S | Show or hide the inspector, the sidebar |
| ⌘F | Search chats |
| ⌘↩, Esc | Allow once, Deny, at a permission prompt |
| ⌘, | Settings |
| ⇧⌘A, ⇧⌘T | Analytics, Tasks |

## States

A problem such as a missing folder or a failed MCP server shows a line above the composer saying why, and Send is off where it cannot work. A generation error appears inline with Retry. With no models, the window says where to look ([adding-a-model.md](../adding-a-model.md)).

## In the code

- `electron/renderer/src/surfaces/<kind>/`: one folder per window. `electron/main/menu.cjs` holds the menus and shortcuts, and `electron/main/policy.cjs` the windows and commands.
- `core/Sources/AppUI/`: the view models (`ContextMeter.swift`, `MessageQueue.swift`, `ChatActivity.swift`, `SettingsViewModel.swift`).
