# Overview

LocalAgent is a macOS app for chatting with language models that run on your own Mac, and for giving them tools. Inference and storage stay on the Mac. There is no account and no telemetry.

## Principles

1. **Local by default.** The app makes no network requests. The one exception is [Remote Control](remote-control.md), which is off until you turn it on. Commands you approve and MCP servers you add are separate programs and can use the network.
2. **Private.** A zero retention chat stays in memory. The app never logs what you or a model write.
3. **Measured.** Every response records its speed, and you can see it.
4. **You approve changes.** A tool that writes, edits or runs something asks unless a saved permission covers the call.

## Platform

Apple Silicon, macOS 27 or later. The windows are drawn by Electron, over a Swift core that runs in the same process. MLX is the only engine. See [Architecture](architecture.md) and [Decisions](../decisions.md).

## Features

- Chat with streaming responses, several chats at once, multiple windows and tabs
- A picker for MLX models already on disk, with the reason when one cannot run
- Saved and zero retention chats
- [Attachments](attachments.md): text files, PDFs and, for vision models, images
- [An agent](agent-tools.md) that reads, searches and edits files and runs commands in a folder you choose
- [MCP servers](mcp.md) and [skills](skills.md)
- [Image](image-generation.md) and [video](video-generation.md) generation with optional models
- [Scheduled tasks](tasks.md) and a [screenshot organizer](screenshot-organizer.md)
- [Analytics](analytics.md) for speed and tool use, and [traces](trace-export.md) for assessing a run
- [Remote Control](remote-control.md) from one iPhone over Tailscale

## Session types

Each chat has a type, chosen when it starts. A **chat** replies with text. An **agent** can also use tools: the built-in ones in a working folder, MCP servers, and the image and video tools. An agent needs at least one of these, but not necessarily a folder.

## Privacy modes

Each chat is **saved** or **zero retention**, chosen when it starts and fixed after that. A saved chat is stored in a local database. A zero retention chat is held in memory, and only measurements without content are written. [Privacy and storage](privacy-and-storage.md) has the details.

## Out of scope

- Other engines, GGUF files, and connections to Ollama, LM Studio or hosted models
- Accounts, sync and telemetry
- Downloading models in the app. Use the [Hugging Face tools](../adding-a-model.md).
- Intel Macs and other platforms
- MCP servers reached over the network
- Confining shell commands to a folder, and undo for an agent's file changes
