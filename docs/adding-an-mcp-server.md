# Adding an MCP server

An MCP server gives the model more tools. In LocalAgent it is a program on this Mac that the app starts. This page can be handed to a coding agent as it is. The behavior is in [spec/mcp.md](spec/mcp.md).

## The short version

LocalAgent reads its servers from this file (create it if missing):

```
~/Library/Application Support/LocalAgent Electron/mcp.json
```

In **Settings > MCP Servers**, the menu beside **Add** has **Copy Path** and **Reveal mcp.json in Finder**. LocalAgent applies changes without a restart and starts an enabled entry to check it: green with a tool count means it answered, red gives the reason.

```json
{
  "mcpServers": {
    "filesystem": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-filesystem", "/Users/me/Documents/ExampleProject"],
      "env": {"SOME_KEY": "value"},
      "disabledTools": ["write_file"]
    }
  }
}
```

- The key under `mcpServers` is the server's name and identity. Renaming it makes a new server, and its tools ask for permission again.
- `command` is one program, a name on your login shell's `PATH` or a full path. Arguments go in `args`, one string each. The program starts in your home folder, so use full paths.
- `env`, `disabled` (`true` switches it off) and `disabledTools` (never offered) are optional.
- Only local programs work: an entry with a `url` is **Not supported**.

## Ways to add one

Under **Add** in Settings > MCP Servers: **Paste from Clipboard** (JSON from a README, or a command line such as `npx -y some-server /path`, shown before you confirm), **Use a Coding Agent** (copies a prompt to paste into one) or **Fill In a Form…**.

## Using it

Look for **Running** and the tool count. A new agent chat has enabled servers on. In an existing one, switch it on under **Tools** beside the message box. Its tools ask first.

## Web search

[Exa](https://exa.ai/mcp) offers rate-limited web search without an account or API key. It needs Node.js. Copy this entry, then choose **Settings > MCP Servers > Add > Paste from Clipboard**. It starts [mcp-remote](https://github.com/punkpeye/mcp-remote), which can download on its first run and connects to Exa.

```json
{
  "mcpServers": {
    "Web Search (Exa)": {
      "command": "npx",
      "args": [
        "-y", "mcp-remote@0.18.3",
        "https://mcp.exa.ai/mcp?tools=web_search_exa",
        "--no-oauth", "--silent"
      ]
    }
  }
}
```

Look for **Running** and one tool, then start an **Agent** chat with a model that supports tool calls. No folder is needed. Review the query before choosing **Allow Once**: Exa receives it, also from a zero retention chat.

## What the red marks mean

Click the server's line for the whole reason. **Try Again** restarts it, and **Copy Details** copies the reason.

| The line says | What to do |
|---|---|
| The program was not found | Not on the login shell's `PATH` (set in `~/.zprofile`). Install it (`npx` comes with Node.js, `uvx` with uv) or give a full path. Functions and aliases do not count, and a whole command line in `command` is one program name. |
| No program at that path, or permission denied | Correct the path (`~` is not expanded), or make the file executable. |
| The program exited by itself | Read the lines under it: often a missing argument, folder or API key. |
| It did not answer, Not supported or Not valid | Check the README for the stdio form, or fix the entry as the line says. |
| mcp.json could not be read | The banner gives the line and column of the JSON error. The last good servers stay in use. |

## Rules for a coding agent

- Ask before installing anything, enabling a server or testing it. Saving an enabled entry starts its program. Keep the entry disabled until approved.
- Keep other entries and keys, and do not rename entries.
- Give a new file mode `0600`. Never print existing values. Leave placeholders in `env` for the user to fill in locally. Values are stored in plain text.
- Leave the file valid JSON. Do not edit the database or pre-approve tools.
