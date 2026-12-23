# Video generation

An agent chat can make short videos with sound. The chat model calls `generate_video` with a description it writes, a video model on this Mac makes one video, and the chat plays it. It works as [image generation](image-generation.md) does. A call makes one video from the `prompt` alone. The chat model neither sees nor hears it. Generating and playing use no network, and a file is written only when the user saves the video.

## The video model

LocalAgent reads an LTX-2.3 audio and video checkpoint, its ×2 latent upscaler and a separate MLX Gemma 3 12B text encoder. Sampling uses nine DMD steps with guidance 3.5, then three upscaling steps. Other checkpoints can require different settings. The app adds no content filter of its own.

[Adding a model](../adding-a-model.md#the-video-model) describes the files. Settings > Models lists ready video models and offers a **Default** when several are enabled. The first enabled video model in catalog order is the fallback. The first enabled compatible encoder in [catalog order](models.md#video-models) reads the prompt.

## The tool

| Argument | Required | Meaning |
|---|---|---|
| `prompt` | yes | The whole description, sound included. At most 4,000 characters. |
| `seconds` | no | 1 to 10. Default 5. |
| `shape` | no | `landscape` (896 by 512), `portrait` (512 by 896) or `square` (640 by 640). Default `landscape`. |

- The video is 24 frames a second, so the length is the nearest `8n + 1` frames: 5 seconds is 121. The sound is 48 kHz stereo.
- `seconds` is read loosely (`5`, `"5 seconds"`, `"5s"`). A value outside 1 to 10 is a problem with the call.
- The seed is random and not kept. A malformed call makes nothing and counts toward the limit of three in a row ([agent-tools.md](agent-tools.md)). A failure returns "No video was made." with one of the app's own reasons, never the prompt.

The tool does not ask permission: it reads, writes and runs nothing.

## When a chat has the tool

A turn of an agent chat is offered `generate_video` when:

1. The video model and its text encoder are installed and enabled.
2. The tool is on in Settings > Agent, as it is by default.
3. The chat is an agent chat, with a model that supports tools. No working folder is needed.

This is decided at the start of each turn.

## Settings

Settings > Agent lists `generate_video` after `generate_image`: "Make a video from a description the model writes". The tooltip names the selected pair. If none is available, the row explains which models to enable.

## The service

- A video runs alone, after every response and image asked for before it. A response asked for meanwhile waits.
- The first video loads the model, which stays loaded until the idle time in Settings passes or the model or encoder changes. Stop ends a video at its next check.

### Memory

The video model is checked against the Mac's memory by the chat model's rule ([inference.md](inference.md)). A Mac it cannot fit on gets an error result. Before any model loads, the others stay only if all of them leave the check's reserve free. If not, they give way in this order: the video model, then the image model, then chat models, least recently used first. A model a response is using is never freed, and a request that needs its room waits.

## What is kept

The video is conversation content, like its prompt.

- It is an MP4 written in memory by `MP4Encoder`, with no title, date, model or software name, and no prompt.
- It is an attachment of the tool's result and is never sent to a model.
- In a saved chat it is a `message_attachments` row of the tool message ([privacy-and-storage.md](privacy-and-storage.md)) and goes with its message.
- In a zero retention chat it is in memory only and in no file.
- The prompt is a tool argument, saved with a saved chat's message and never logged or put in an error or metrics row.
- The call writes one `tool_runs` row in both privacy modes, with no content ([analytics.md](analytics.md)).

## In the transcript

- The row appears when the chat model names the tool, and the prompt fills in. Its status says where the video is, for example "Making the video, step 2 of 12".
- The video shows under the header, open or not, in Chromium's player, and never plays by itself.
- A right-click offers **Save Video…** and Hide Video. Saving runs in Swift, and the page never gets a path.

The snapshot holds no video bytes. A row carries `videos: [{id, label, width, height, seconds, hidden}]`, and the page asks for the MP4 by id (`toolVideo`) and plays it from a `Blob` object URL, the one source the content security policy admits for media (`media-src blob:`). The bytes stay in memory.

## Hiding a video

A video is hidden as a picture is ([image-generation.md](image-generation.md)): a gray box saying "Video hidden". The eye in the header or the menu's Hide Video and Show Video send `setImageHidden {id, hidden}`. Save Video… still works, and the page does not ask for the bytes. The choice is kept with the video.

## In the code

`VideoTool` in `core/Sources/AgentTools`, `LTXVideoCheckpoint` and `MP4Encoder` in `Inference`, `ModelScanner` in `ModelCatalog`, `ChatViewModel` and `SystemVideoExporter` in `AppUI`, the bridge in `electron/Bridge`, and `tool-video.tsx` in `electron/renderer/src/surfaces/chat`.

## Limitations

- One video per call, no starting picture, no seed or steps argument.
- Only this LTX-2.3 checkpoint layout is read.
