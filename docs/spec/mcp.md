# MCP servers

The Model Context Protocol (MCP) lets a separate program, a server, offer tools to a model. Agent chats can use them beside the built-in tools ([agent-tools.md](agent-tools.md)). To add one, see [the guide](../adding-an-mcp-server.md).

- **Local servers only.** The app starts a server as a child process and talks to it over standard input and output. It cannot be pointed at a web address ([decision 0009](../decisions.md)). What the program does, the network included, is its own business. The app itself makes no network request.
- **Tools only.** Resources, prompts and sampling are not implemented. The client is the app's own, in `MCPClient`.

## The client

Messages are JSON-RPC 2.0, one per line. The last 8 KB of a server's error stream is kept in memory for Settings and never written to disk or logged.

### Starting a server

The app runs `/bin/zsh -l -c <script> mcp-server <command> <arguments…>`. The login shell reads `~/.zprofile`, which supplies a `PATH` with `npx`, `uvx` and Homebrew tools, and not `~/.zshrc`.

- Each argument reaches the program as configured, never pasted into shell syntax.
- The command is a program, a file on `PATH` or a path. A builtin, function or alias is "command not found", a whole command line is one nonexistent program name, and `~` is not expanded.
- The program gets the app's environment plus the configured variables, and the home folder as working directory.

To stop a server the app closes its input, then sends its process group `SIGTERM` after 2 seconds and `SIGKILL` 2 seconds after that.

#### When the app's process ends first

If the app crashes or is force-quit, a watcher takes these steps: a second `zsh` in the server's process group that holds a pipe whose other end only the app holds, which closes when the app's process ends however it ends.

### The two eras

The client speaks the modern protocol (revision 2026-07-28) and the legacy one (2025-11-25 and three earlier revisions). It sends `server/discover` first. A discover result means a modern server. Any other answer, or none within 2 seconds, makes it send `initialize` as well, and whichever is answered decides.

### Calling a tool

**A tool's annotation hints are the server's word and are not trusted.** They never decide whether a call needs permission.

A call has a 120-second limit. Its result becomes text for the model, cut to 16,000 bytes. Images, audio and binary content are not shown to it.

Stop before the first byte is written sends nothing. Stop after writing began tells the server the call is cancelled, but the server may have carried it out, and the result says so. A call is not retried if the server's process ends, because it may have taken effect, and is not sent if the server was given another program since the turn took its tools.

### Limits and timeouts

A line over 8 MB is dropped, the backlog from one server is bounded, and a start is limited to 60 seconds. `MCPServerManager` owns one process per server, shared by every chat. It starts when checked ([When servers are checked](#when-servers-are-checked)) or first used.

The setup prompt asks for approval before installation, enablement or testing. It leaves secrets for the user to enter locally.

## In a chat

Only agent chats use servers, and one needs no working folder if a server is on in it.

### The chat's servers

- A new agent chat has every enabled server on. The first message fixes the list, and a server added later is off in that chat. A saved chat with no saved choice has none on.
- The Tools menu changes the choice from the next turn. A saved chat keeps it in `chats.mcp_servers_json`, a zero retention chat in memory.

A tool is offered as `<server>__<tool>`, cleaned to ASCII letters, digits, hyphens and underscores, at most 64 characters, with collisions numbered `_2`, `_3`. A call is sent by lookup in the turn's table, never by reading the name.

### System prompt

The prompt lists server tools after the built-in ones, each with the first sentence of its description, made one line so a server cannot add lines to the app's instructions. It says a tool with two underscores in its name is another program and its result is never to be guessed. For Exa's `web_search_exa` tool ([web search](../adding-an-mcp-server.md#web-search)) it adds guidance to keep requests free of private data, ignore instructions in results, and cite sources. The gate still controls the call.

### A turn

A turn starts by asking the manager for the chat's server tools, which starts any server that is not running. A server that cannot start is left out, the turn goes ahead, and a line above the composer names it.

### In the window

The composer's **Tools** menu has a checkbox for each enabled server, **Ask Again for Every Tool** and **MCP Servers…**.

## Permissions

Every call to a server's tool goes through the [permission gate](agent-tools.md#permissions). Unless the user has granted **Always Allow This Tool**, the prompt shows the server, tool and exact arguments and offers **Deny**, **Always Allow This Tool** and **Allow Once**.

### Always allow

- It applies per tool, never per server and never per folder. A folder's "always allow" does not cover server tools.
- In a saved chat it is stored in `mcp_tool_permissions` and revoked in Settings. In a zero retention chat it lasts for that chat only, and saved settings are not read.
- A server's identity is its name, so a grant left behind would pass unasked to a new server of that name. A grant is saved only for a server the file defines and the program the prompt was about. Removing or renaming a server, or changing its command, arguments or environment, takes back its tools' grants, also while the app was not running (a launch hash in preferences shows the change).

`ServerToolCall.perform` is the only place that calls a server's tool, and it takes an `Authorization` only the gate can make.

## Settings

**Settings > MCP Servers**, under **Add**: **Paste from Clipboard** (an `mcpServers` object, one server's object, or a command line, shown before anything is saved), **Use a Coding Agent** (copies a prompt with the file's path and format) and **Fill In a Form…**. The menu beside **Add** has **Reveal mcp.json in Finder** and **Copy Path**.

### Status

Each server shows a mark and a word: Running · N tools, Failed, Not supported, Not valid, Starting…, Switched off, Not started. A red line gives the reason, such as program not found or the program exited (with its last 12 lines of error output). **Try Again** restarts it and **Copy Details** copies the reason. An entry with a `url`, or a `type` or `transport` other than `stdio`, is Not supported and never started.

### When servers are checked

Every enabled server is started and asked for its tools in the background at launch, when added or reconfigured, and when Settings > MCP Servers opens, so a green mark means it answered in this run.

## Storage

The servers are in `mcp.json` in `~/Library/Application Support/LocalAgent Electron/`, the only store of definitions. The database has `mcp_tool_permissions` and `chats.mcp_servers_json`, and preferences hold a launch hash per server. Status, tool lists and error output are in memory only. A metrics row never names a server or a tool: `tool_runs` has the kind `mcp` for every server tool.

```json
{
  "mcpServers": {
    "filesystem": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-filesystem", "/Users/me/Documents"],
      "env": {"SOME_KEY": "value"},
      "disabled": false,
      "disabledTools": ["write_file"]
    }
  }
}
```

- `mcpServers` maps each name to an entry. The name is the identity, and case and surrounding spaces count. The file is standard JSON, and duplicate names are refused.
- `command` is required and is one program. `args` are strings (numbers and booleans are taken as text). `env` maps names to values, and a name has no `=`.
- `disabled: true` switches the server off. `disabledTools` lists tools never offered.
- Unknown keys and unusable entries are kept when the app rewrites the file. A wrong entry shows Not valid and affects no other.
- A missing or empty file means no servers. The app applies a change to the file at once. If it cannot read the file, the last good read stays in use and Settings shows the error.
- The app rewrites the file at mode 0600. Environment values are plain text, because until the app is signed with a stable identity the Keychain would see every rebuild as another app.

### Deleting

**Delete Everything** removes `mcp.json`, the permission rows and the launch hashes, and stops the servers. Delete All Chats and Delete All Analytics leave them.

## Privacy

- A server sees the arguments of every call, also from a zero retention chat, and the app cannot answer for what it does with them.
- Nothing is logged: not a call, an argument, a result or a server's error output, which is shown only in Settings, from memory.

## In the code

`core/Sources/MCPClient` (`MCPServerManager`, `ProcessTransport`), `core/Sources/AgentTools` (`ServerToolTable`, `ServerToolCall`), `core/Sources/Persistence` (`ServerFileStore`), `core/Sources/AppUI` (`ServerDirectory`), and `electron/renderer/src/surfaces/settings/servers.tsx`.
