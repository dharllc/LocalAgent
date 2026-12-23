# Agent and tools

In an agent chat the model calls tools in a loop: six built-in file and shell tools, [MCP](mcp.md) server tools, [skill](skills.md) tools, and [image](image-generation.md) and [video](video-generation.md) generation. A permission gate guards every tool that modifies something.

## Session types

A plain chat has no tools. An agent chat needs a working folder, a switched-on MCP server, or an installed image or video model; otherwise Send is off. The first message fixes the type. Without a folder the agent offers only server, image and video tools.

A step is one model response with its tool calls. The limit is 10,000 steps, adjustable in Settings > Agent. At the limit the chat asks whether to continue.

### Choosing the type and the folder

- New chats start in the mode set under Settings > General > New chats start as.
- The folder chosen last in a saved chat is the default for new agent chats. A zero retention chat reads it but never sets it, and no list of recent folders is kept.
- If a saved chat's folder is gone, it can be read but not continued until a new folder is chosen.

### System prompt

The agent's prompt names the folder and the tools that are on, and says outright that `run_command` really runs, because small models otherwise say they cannot. The user's own prompt follows.

## Tools

| Tool | Does | Asks |
|---|---|---|
| `list_files` | Lists a folder | No |
| `read_file` | Reads a text file, optionally a line range | No |
| `search` | Finds files by `glob` or lines by `regex` | No |
| `write_file` | Creates or replaces a file | Yes |
| `edit_file` | Replaces exact text, once unless `replace_all` | Yes |
| `run_command` | Runs a shell command in the folder (`timeout_seconds` 1 to 600, default 120) | Yes |
| `generate_image`, `generate_video` | Make a picture or video; no folder needed | No |
| `use_skill` | Reads a skill | No |
| `save_skill`, `remove_skill` | Write or delete a skill | Every time |
| `<server>__<tool>` | A tool of an MCP server | Yes |

Paths are relative to the folder. `read_file` returns at most 500 lines or 32,768 bytes.

A call with an unknown tool, a missing argument or a wrong type does nothing, and its result names the problem so the model can retry. Three malformed calls in a row end the turn.

### Turning tools off

Settings > Agent has a switch for each built-in tool, applied from the next turn. A tool that is off is left out of the prompt, and a call to it is answered as a tool that does not exist. Turning a tool off is not a permission.

## Permissions

The gate decides every modifying call. `write_file`, `edit_file`, `run_command`, every server tool (whatever the server says about it), `save_skill` and `remove_skill` ask. Reads inside the folder, `use_skill`, `generate_image` and `generate_video` never ask.

| Setting | Covers |
|---|---|
| Ask Before Each Change (default) | Nothing: each modifying call pauses and shows what it will do. |
| Always Allow in This Folder | `write_file`, `edit_file` and `run_command` in that working folder. |
| Always Allow This Tool | One tool of one server, in every saved chat. |

- "Always allow" never crosses its scope: a folder's does not cover server tools, a tool's does not cover a folder, and neither covers skills. `save_skill` and `remove_skill` have no "always allow", because a skill changes what every later agent chat is told.
- A denied call returns an error result telling the model not to try the same thing again.
- An unanswered call waits. The turn is paused and nothing is written or run, however long that takes. The ways out are an answer or Stop.
- A stopped call is never carried out whatever the answer, and an "always allow" given then is not saved.
- [Scheduled agents](tasks.md) use the same saved folder and MCP tool grants. Neither the scheduler nor the loop answers a prompt for the user.
- A setting that cannot be read counts as Ask.
- Code that writes a file, starts a command, calls a server or saves a skill takes an `Authorization` that only the gate creates. `GateStructureTests` holds this.

### The prompt

The prompt appears in the call's place in the transcript, built from the same value that is then carried out. It shows the path and a unified diff for a file change, the whole command and time limit for `run_command`, and the server, tool and exact arguments for a server tool. Skill prompts are in [skills.md](skills.md#saving-a-skill).

Choices: **Deny**, **Allow Once**, **Always Allow in This Folder** (**Always Allow This Tool** for a server tool). Escape denies and Command-Return allows once. "Always allow" has no key and Return answers nothing, so the key pressed all the time never approves anything.

Before writing, the path and file are checked again, and if either changed since the diff nothing is written. Stop or closing the window withdraws the prompt. Switching to another chat does not.

### Managing permissions

Folders set to always allow are listed in Settings > Agent, where each can be revoked at the next call. The composer's permission menu switches a folder between the two settings. In a zero retention chat, "always allow" lasts for that chat only and is never saved, and the chat starts from Ask in every folder.

## Boundaries

- File tools refuse paths that lead outside the folder, after following each symbolic link: `..`, absolute paths, links, link cycles, null characters and `~`.
- A hard link inside the folder to a file outside it cannot be told from an ordinary file, and the check is made when the tool runs, so a concurrent command could swap a folder for a link.
- **`run_command` is not confined.** A command can touch anything the user can, the network included. It asks unless the working folder is set to Always Allow.

### A working folder that is no longer in place

"Always allow" was given for one directory. If its path stops leading to it (moved, deleted, or replaced by a link), the permission would apply somewhere else. So every call checks the path before it runs or asks, and again after a prompt is answered, and does nothing if the check fails. The chat checks before each message too and offers the chooser. A newly chosen folder has its own setting.

### Commands

- The shell is `/bin/zsh -l -c <command>`, so `~/.zprofile` is read (where a `PATH` with Homebrew usually is) and `~/.zshrc` is not.
- The environment is the app's own plus `TERM=dumb`, `NO_COLOR=1`, `PAGER=cat`, `GIT_PAGER=cat` and `GIT_TERMINAL_PROMPT=0`. Input is empty.
- The result starts with `Exit status: N`, then output and error together, at most 16,000 bytes.
- A command at its time limit, or when Stop is pressed, is killed with its whole process group by `SIGKILL`. A background process is not killed otherwise.

### Stop

Stop ends the running call and any behind it. A running command is killed, and a call waiting for an answer is not carried out. A server call already sent cannot be taken back ([mcp.md](mcp.md#calling-a-tool)). Quitting the app is a Stop for every chat, so no command outlives it.

## The loop

One user message starts a turn. The loop first collects the chat's server tools ([mcp.md](mcp.md#a-turn)), then asks the model for a response; with no tool calls the turn is over, otherwise each call runs in order (check, gate, run) and the model is asked again with the results.

A turn ends as Answered, Step limit reached (**Continue**), Stopped, Too many malformed calls (**Try Again**), or Failed (**Retry**). Every call gets exactly one result before the turn ends, whatever happens, so a stored conversation can always be continued.

### Timing

Every call is timed from when it begins to run to its result, without the wait for a permission answer. A call that did not run has no time. Analytics gets one `tool_runs` row per call (kind, ending, time), never a server, tool, skill, argument or result ([analytics.md](analytics.md)).

### Stopping a turn

Stop keeps what the model had produced as a stopped message and answers the calls that had not run as not run. No further response, call or prompt follows, also while the turn is being prepared or its servers start.

### In the chat

A turn that called a tool gets one summary line above its answer (`4 steps · 6 tool calls · 38 s generating · 12 s in tools`). **Regenerate** reruns from the user's message, and what the tools did is not undone.

### The context window

The tool definitions are part of every prompt. A turn is never split when a conversation is trimmed ([inference.md](inference.md)).

Limitation: one turn that outgrows the window by itself cannot be trimmed. It fails with "too long for the model's context window", and the only way on is a new message, which drops that whole turn from what the model sees. With a small model or a lowered window, a few large file reads can reach it. The app does not drop or summarize the oldest steps of the turn in progress.

## Model support

A model supports tools when its chat template reads the `tools` variable (`supportsTools`, [models.md](models.md)). A request that offers tools to a model without support is refused before anything loads. The picker marks such models "No tools", and in an agent chat Send is off.

## Display

Each call is one row that opens to its arguments and output. The inspector lists files `write_file` and `edit_file` changed.

## In the code

`core/Sources/AgentTools`: `ToolSession` (`execute` is the only way to run a tool), `ToolLoop`, `ToolKind`, `ToolLimits`, `CommandRunner`, `PermissionGate.swift`. View models: `ChatViewModel`, `ToolSessionViewModel` in `core/Sources/AppUI`. Window: `electron/renderer/src/surfaces/chat`.

## Not built

Per-command permission rules, undo for file changes, and built-in web access (add [web search through an MCP server](../adding-an-mcp-server.md#web-search)).
