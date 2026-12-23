# Image generation

An agent chat can make images. The chat model calls `generate_image` with a description it writes, an image model on this Mac makes one picture, and the chat shows it.

A call makes exactly one image. The image model gets the `prompt` and, if named, one picture of the chat to start from, and nothing else of the conversation. The chat model does not see the image: the tool's result is text. Generating makes no network request.

## The image models

| | FLUX.2 klein | Z-Image Turbo |
|---|---|---|
| Repository | `black-forest-labs/FLUX.2-klein-4B` | `Tongyi-MAI/Z-Image-Turbo` or a fine-tune |
| Steps | 4 | 8 |
| On disk | About 16 GB | About 33 GB |
| Memory | 14.15 GB | 20.3 GB |
| Changes a picture | Yes | No |

A folder is an image model when its `model_index.json` has `_class_name` `Flux2KleinPipeline` or `ZImagePipeline`. The app adds no content filter of its own. [Adding a model](../adding-a-model.md) has the `hf` commands.

An image model is never chosen in the picker. Settings > Models lists them under Image models, and its **Default** selector picks one when several are enabled. Otherwise the first enabled one in catalog order is used.

## The tool

| Argument | Required | Meaning |
|---|---|---|
| `prompt` | yes | The whole description. At most 4,000 characters. |
| `shape` | no | `square` (1024 by 1024), `landscape` (1344 by 768) or `portrait` (768 by 1344). Default `square`, or the picture's proportions with `image`. |
| `image` | no | FLUX.2 klein only. The picture to start from: `latest` or its number. |

The seed is random and not kept. A malformed call makes nothing and counts toward the limit of three in a row ([agent-tools.md](agent-tools.md)). A failure returns "No image was made." with one of the app's own reasons, never the prompt.

The tool does not ask permission: it reads, writes and runs nothing. A picture reaches the disk outside the chat only when the user saves it.

## Changing a picture

With FLUX.2 klein, a call can start from a picture the user attached or the tool made. The prompt is the change: "Make his hair fully gray. Keep everything else the same."

- A chat's images are numbered from 1 in order of appearance, attached or made, and each result states its image's number. `2`, `"image 2"` and `"#2"` name image 2, and `last` means `latest`.
- An attached picture needs a chat model that takes images ([attachments.md](attachments.md)). Any model can change one the tool made.

## When a chat has the tool

A turn of an agent chat is offered `generate_image` when:

1. An image model is installed whole and enabled.
2. The tool is on in Settings > Agent ("Make an image from a description the model writes"), as it is by default.
3. The chat is an agent chat. A plain chat has no tools.

The chat model must support tools. This is decided at the start of each turn.

## The service

- An image runs alone, after every response asked for before it. A response asked for meanwhile waits.
- The first image loads the model, which stays loaded until the idle time in Settings passes. Stop ends an image at its next step.

### Memory

The image model is checked against the Mac's memory by the chat model's rule. A Mac it cannot fit on gets an error result. If it and the chat models do not fit together, chat models are freed, least recently used first. The video model gives way first ([video-generation.md](video-generation.md)).

## What is kept

The image is conversation content, like its prompt.

- It is a PNG made from the pixels alone, with no date, model name or prompt.
- It is an attachment of the tool's result and is never sent to a model.
- In a saved chat it is a `message_attachments` row of the tool message ([privacy-and-storage.md](privacy-and-storage.md)) and goes with its message.
- In a zero retention chat it is in memory only and in no file.
- The prompt is a tool argument, saved with a saved chat's message and never logged or put in an error or metrics row.
- The call writes one `tool_runs` row in both privacy modes, with no content ([analytics.md](analytics.md)).

## In the chat window

The row appears when the chat model names the tool, and the prompt fills in. Its status says where the image is, for example "Making the image, step 2 of 4". The picture shows under the header whether or not the row is open. Clicking opens it larger, with **Copy Image** and **Save Image…**, which a right-click also offers beside Hide Image.

Copy and save run in Swift (`SystemImageExporter`), and the page never gets a path. The snapshot holds no image bytes: a row carries the picture's id, size and a small JPEG, and the page asks for the PNG by id (`toolImage`) and keeps it in memory.

## Hiding an image

A hidden picture is a gray box of the same size saying "Image hidden".

- The eye at the end of the header ("Hide the image", "Show the image") or the menu's Hide Image and Show Image send `setImageHidden {id, hidden}`.
- Hidden is not gone: Copy Image and Save Image… still work.
- The choice is kept with the picture (the row's `hidden` column, or memory). Only generated pictures have the eye.

## In the code

`ImageTool` in `core/Sources/AgentTools`, `MLXImageEngine` and the model ports in `Inference`, `ModelScanner` in `ModelCatalog`, `ChatViewModel` and `SystemImageExporter` in `AppUI`, the bridge in `electron/Bridge`, and `tool-image.tsx` in `electron/renderer/src/surfaces/chat`.

## Limitations

- One image per call, one starting picture, no seed, steps, other sizes or preview.
- Only the two pipelines above, in their published layout. Quantized conversions, LoRA files and undistilled models are not read.
