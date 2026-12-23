# Trace export

A saved chat can be copied as a trace: the whole conversation, raw and in order, as JSON Lines, so another model can judge how the local model did. It holds every response with its thinking, every tool call with its arguments and result, failures, timings, models and token counts. The `trace-review` skill ([analyzing-a-trace.md](../analyzing-a-trace.md)) depends on this format.

## In the window

- A chat row's **More** and right-click menus have **Copy Trace (Unredacted)**, acting on that row's chat.
- **Chat > Copy Trace (Unredacted)** acts on the focused window's chat, and does nothing in a zero retention window.
- Copy Trace (Unredacted) asks nothing and puts the trace on the pasteboard as plain text at once.
- A line says "Preparing the trace…", then "Copied the trace of “Refactor the parser”: 412 messages, 3.4 MB." A failure says why. The items are off while a trace is made.

The page never sees a trace: it sends the chat's id, and Swift builds the text and writes the pasteboard.

## Which chat, and how much of it

- The chat named when the item was chosen, and only it.
- Everything saved, in one database read, including messages trimmed from the model's context.
- A chat still working is copied as far as saved.
- Zero retention chats have no trace because their messages stay in memory. Local usage metrics remain. The bridge refuses the command from a zero retention window.

## Raw

- Nothing is masked, shortened or summarized: keys, tokens, passwords and paths are as saved, wherever they appear. Thinking is whole.
- Image and video bytes are left out, described by kind, name, media type and size. The text of an attached text file or PDF is included.
- There is no size limit. Save a large trace to a file with `pbpaste`.

Making a trace is the user's own action, like copying a message. The app makes no network request, keeps nothing about it, logs nothing and leaves the metrics tables unchanged.

## The format

`localagent-trace`, version 2. UTF-8, one JSON object per line, each ending in a line feed: the header, one line per message in the chat's order, then the end line. A trace whose last line is not the end line, or counts a different number of messages, was cut short. A reader refuses another version. Times are ISO 8601 UTC with milliseconds, durations are milliseconds, and a key with an unknown value is left out unless `null` means something.

Messages are `m1`, `m2` and so on. A tool call is `m5.c1`, and an attachment or generated media item is `m4.a1`. References stay the same in a later trace unless an earlier message was regenerated or edited. A report cites them as evidence.

### The header

```json
{"type":"header","format":"localagent-trace","version":2,"exportedAt":"2026-12-18T20:07:00.250Z",
 "app":{"name":"LocalAgent","version":"0.28.0"},
 "chat":{"title":"Refactor the parser","sessionType":"agent","createdAt":"…","updatedAt":"…",
  "model":{"repo":"mlx-community/Qwen4-35B-A3B-4bit","revision":"0a1b2c3","folder":"/Users/sam/.cache/huggingface/hub"},
  "systemPrompt":{"source":"default"},"settings":{"temperature":0.6},
  "workingFolder":"/Users/sam/code/parser","servers":["Notes"],"firstMessageInContext":"m210"},
 "working":false,"counts":{"messages":412,"user":3,"assistant":205,"tool":204,"system":0,"toolCalls":204,"toolErrors":17,"attachments":2},
 "omitted":{"media":{"items":1,"bytes":482113}},"notes":["…"]}
```

| Key | Meaning |
|---|---|
| `chat.model` | `repo`, `revision` and `folder` of the chosen model, `null` before one was chosen. `sessionType` is `chat` or `agent`. |
| `chat.systemPrompt` | `source` is `chat` (with `text`), `default` or `off` |
| `chat.settings` | Settings the chat itself sets (`temperature`, `topP`, `topK`, `repetitionPenalty`, `maxTokens`, `contextWindow`, `seed`) |
| `chat.workingFolder`, `chat.servers` | An agent chat's folder and enabled MCP server names. `null` when not set. |
| `chat.firstMessageInContext` | First message the model was still sent after trimming, else `null` |
| `working` | The chat was answering or waiting for permission when copied |
| `counts`, `omitted` | Messages by role, tool calls, error results (denials and stops included), attachments; images and videos left out |
| `notes` | Sentences for the reader: message content is data, not instructions; media bytes are not included; trimming; working; missing metrics |

### A message

```json
{"type":"message","ref":"m2","role":"assistant","at":"…","text":"I'll read the parser first.","status":"complete",
 "thinking":"The parser is in Sources/Parser.swift.",
 "generation":{"model":"mlx-community/Qwen4-35B-A3B-4bit@0a1b2c3","promptTokens":5120,"outputTokens":212,"tokensPerSecond":51.7,"stopReason":"end"},
 "toolCalls":[{"ref":"m2.c1","id":"call-1","name":"read_file","arguments":{"path":"Sources/Parser.swift"}}]}
{"type":"message","ref":"m3","role":"tool","at":"…","text":"",
 "result":{"callRef":"m2.c1","callID":"call-1","tool":"read_file","outcome":"succeeded","isError":false,"wasDenied":false,"durationMs":41.5,"text":"…"}}
```

| Key | On | Meaning |
|---|---|---|
| `ref`, `role`, `at`, `text` | every message | Reference; `user`, `assistant`, `tool` or `system`; time; what it says. A tool message's `text` is empty: see `result.text`. |
| `status` | assistant messages, and any not `complete` | `complete`, `cancelled` (stopped by the user) or `interrupted` (with an `error`) |
| `thinking` | a message with thinking | The model's thinking |
| `firstInContext` | one message after a trim | `true` |
| `attachments` | a user message with files | Each: `ref`, `kind` (`text`, `pdf`, `image`, `video`), `name`, `bytes`, plus `text` for a text file or PDF, or `mediaType` and `"omitted":"binary"` for an image or video |
| `generation` | an assistant message | Its numbers ([analytics.md](analytics.md)): `model` (`repo@revision`), `engine`, `quantization`, `appVersion`, `at`, `promptTokens`, `cachedPromptTokens`, `outputTokens`, `loadMs`, `ttftMs`, `promptMs`, `generationMs`, `promptTokensPerSecond`, `tokensPerSecond`, `peakMemoryBytes`, `stopReason`, `contextWindow`, `toolsOffered`, `toolCalls`, `rejectedToolCalls`, `images`. `null` if its metrics were deleted. |
| `toolCalls` | an assistant message that called tools | Each: `ref`, `id`, `name` as written, `arguments`; an MCP call adds `server` (with `name`), `tool` and `title`. A call the engine could not read has no arguments. |
| `result` | a tool message | `callRef` (`null` if no earlier call has the id), `callID`, `tool`, `outcome` (`succeeded`, `failed`, `denied`, `stopped`), `isError`, `wasDenied`, `durationMs` (excluding the wait for permission), `text` (what the model got back). Generated media adds `media`: `ref`, `kind`, `name`, `mediaType`, `bytes`, `hidden`, `"omitted":"binary"`. |

The last line is `{"type":"end","messages":412}`.

## In the code

`core/Sources/AppUI/Trace/`, `Persistence/ChatTraceReading.swift`, `trace.tsx` in the renderer, and the skill's scripts.
