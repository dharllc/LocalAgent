# Analytics

Every response and tool call is timed. The numbers are shown live, stored locally and summarized per model and per kind of tool. They never leave the machine and never contain conversation content.

## What is measured

One row in `generations` per model response, in both privacy modes.

| Column | Meaning |
|---|---|
| `id`, `created_at` | Row identity and time |
| `model_ref`, `engine_version`, `quantization` | Repository and revision, MLX version, for example `4bit` |
| `anonymous` | Whether it was a zero retention chat |
| `prompt_tokens`, `prompt_tokens_cached` | Prompt tokens, and how many came from the cache |
| `output_tokens` | Tokens generated, thinking included |
| `load_ms` | Load time, if this response loaded the model |
| `ttft_ms`, `prompt_ms`, `generation_ms` | Time to first token, prompt processing, first token to last |
| `prompt_tps`, `generation_tps` | Tokens per second |
| `peak_memory_bytes` | MLX's peak memory, other loaded models included |
| `stop_reason` | `end`, `max_tokens`, `cancelled`, `error` |
| `context_window`, `app_version` | Context size in effect; app version |
| `tools_offered` | Tool definitions in the prompt |
| `tool_calls`, `tool_calls_rejected` | Calls the engine accepted; calls it refused |
| `images` | Images the model was shown |
| `origin` | `window`, `scheduled_task`, or `quick_ask` on old rows |

A row has no conversation text or chat identifier ([privacy-and-storage.md](privacy-and-storage.md)).

### The counts and the origin

The last five columns are four numbers and one fixed word.

- `tools_offered` counts definitions as sent, minus tools turned off.
- `tool_calls` and `tool_calls_rejected` are the engine's events. A call accepted and then denied or failed is still accepted.
- `images` counts images in the prompt as sent, after trimming and after leaving them out for a model that cannot take them.
- `origin` is `scheduled_task` for every response of the turn a task run starts, **Run now** included ([tasks.md](tasks.md)). Later user messages in that chat are `window`. `quick_ask` is from the retired Quick Ask panel.
- Rows from before these columns read as 0, 0, 0, 0 and `window`: unknown, not measured. A row with a value this version does not know cannot be read.

### Tools

One row in `tool_runs` per tool call that gets a result, in both privacy modes.

| Column | Meaning |
|---|---|
| `id`, `created_at` | Row identity and time |
| `kind` | `list_files`, `read_file`, `search`, `write_file`, `edit_file`, `run_command`, `use_skill`, `save_skill`, `remove_skill`, `generate_image`, `generate_video`, `mcp` (any MCP server tool) or `unknown` (no such tool) |
| `duration_ms` | Run time. Empty when nothing ran. |
| `outcome` | `done`, `error`, `denied`, `stopped` or `malformed` |
| `anonymous`, `app_version` | Whether it was a zero retention chat; app version |

- A row never holds a server, a server's tool, a skill name, an argument, a path, a command or a result, or a reference to a chat, message or `generations` row. The thirteen kinds are a fixed vocabulary, and `ToolRun` has no field for a name.
- `duration_ms` excludes the time the user takes to answer a permission prompt. A denied, malformed or never-reached call has none.
- `error`: the tool failed, a command exited non-zero or timed out, or the turn ended first for a reason other than Stop. `denied`: the user refused. `stopped`: the user pressed Stop. `malformed`: the call could not be read, named no tool, named a tool that is off, or had wrong arguments (shown as an error in the transcript).

## Definitions

- Time to first token runs from the request reaching the engine to the first token: fitting to the context window and prompt processing, not loading or queueing.
- Generation speed is `output_tokens` over first-token-to-last time. Prompt speed is uncached prompt tokens over prompt time.
- Responses under 8 output tokens are left out of medians.
- Prompts with images have their own prompt-speed and first-token medians.
- Tool rejection rate is refused calls over all calls written.
- Each step of an agent turn is its own row. Averages are medians.

## Live display

- While a response streams, its tokens per second shows beside it. Afterward a line shows, for example, `48.2 tok/s · 0.4 s to first token · 512 tokens`. Clicking it shows the full row.
- **Show speed and token counts** in Settings > General hides the line.

## Dashboard

The **Analytics** window opens from the Window menu (⇧⌘A), the sidebar's chart button or the menu-bar icon.

- Totals, then one row per model with median speeds, responses, tokens and time. Columns sort. The With Images and Rejected columns show only when they have data.
- A speed-over-time chart plots the selected model's responses with a rolling median and a marker where the app version changed.
- Filters: date range (Last 24 Hours, Last 7 Days, Last 30 Days, All Time, custom), model and origin. Only the date range applies to Tools.
- The Tools section lists each kind called, with calls, median run time and error, denied and malformed shares. It cannot be split by server or tool. Per-server counts in Settings > MCP Servers live in memory only ([mcp.md](mcp.md)).
- A new revision of a model is a new row. The dashboard combines saved and zero retention chats. CSV exports show the privacy mode of each row in the `anonymous` column.

Swift owns every number, label, sort and filter. The renderer draws the snapshot and sends one command per control.

## Export and deletion

- **Export All Rows (CSV)…** writes a whole table, oldest first, whatever the filters show, through a save panel opened from Swift, so the renderer never gets a path. Once a tool call is recorded it offers **Responses…** and **Tool Calls…**.
- RFC 4180, UTF-8, CR LF endings. The header is the column names above, in order. `created_at` is ISO 8601 UTC with milliseconds. A value not measured is an empty field.
- **Delete All Analytics** in Settings, or **Delete Everything**, removes both tables. Deleting chats leaves them. Rows are otherwise kept.

## In the code

`core/Sources/AppUI/Analytics/`, `AppCore/Generation.swift` and `electron/renderer/src/surfaces/analytics/`.
