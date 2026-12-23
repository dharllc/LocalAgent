# LocalAgent

Chat with an MLX model on your Mac or give it a folder and ask it to work. Your chats and model inference stay on your Mac by default. No account or telemetry.

**Source only.** Build the app on an Apple Silicon Mac running **macOS 27 or later**. Download models separately or use one you already have.

[Build from source](#build-from-source) · [Add a model](docs/adding-a-model.md) · [Guides](docs/README.md) · [Releases](https://github.com/dharllc/LocalAgent/releases)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/agent-dark.png">
  <img src="docs/screenshots/agent-light.png" alt="LocalAgent pauses before changing a Swift file and shows the proposed lines with Deny and Allow Once controls.">
</picture>

## Build from source

You need Xcode 27.2 or later with the Metal Toolchain, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and Node.js with npm. Supported Node versions are 22.22.2 or later in 22.x, 24.15.0 or later in 24.x, and stable releases from 26.15.1 onward.

After installing Xcode and Node.js, install any missing tools. The XcodeGen command uses Homebrew.

```sh
xcodebuild -downloadComponent MetalToolchain
brew install xcodegen
```

Finish any active work before `make run`. It quits and replaces an existing LocalAgent installation. To build without installing, use `make build` instead.

Clone the repository or unpack a [release archive](https://github.com/dharllc/LocalAgent/releases/latest) and run the last two commands in its root folder.

```sh
git clone https://github.com/dharllc/LocalAgent.git
cd LocalAgent
make doctor
make run
```

The first build downloads Swift and npm packages and can take several minutes. `make run` signs the app locally, installs it in `/Applications` or `~/Applications`, and opens it. You do not need an Apple developer account.

## Start a chat

If you already have an MLX chat model in your Hugging Face cache, press **⌘K** to pick it. Otherwise, install the [Hugging Face CLI](docs/adding-a-model.md) with Homebrew if needed and download this [starter model](https://huggingface.co/mlx-community/Qwen3-4B-Instruct-2507-4bit) (about 2.3 GB). It supports both Chat and Agent.

```sh
brew install hf
hf download mlx-community/Qwen3-4B-Instruct-2507-4bit
```

The picker refreshes when the download finishes. Choose **Chat** to ask questions or attach text files and PDFs with selectable text. Vision models also accept images. To try **Agent**, start a new chat, select a project folder and ask “Where does this project handle errors? Show me one example.”

## What you can do

- **Work with files.** Review proposed edits and commands. Extend the agent with [local MCP servers](docs/adding-an-mcp-server.md) and [skills](docs/adding-a-skill.md).
- **Automate work.** [Schedule recurring tasks](docs/scheduling-a-task.md) or [organize screenshots](docs/organizing-screenshots.md) using a local vision model.
- **Create media.** Generate images and short videos with sound using [optional models](docs/adding-a-model.md). The video models alone can take about 38 GB of memory.
- **Check in from your iPhone.** Pair one phone through [Remote Control](docs/setting-up-remote-control.md) over Tailscale.
- **Compare models.** Open **Window → Analytics** to see speed, time to first token and tool use on your Mac.

<details>
<summary>See Analytics with sample data</summary>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/analytics-dark.png">
  <img src="docs/screenshots/analytics-light.png" alt="Analytics compares model speeds, plots tokens per second over time and summarizes tool calls.">
</picture>
</details>

## Privacy and permissions

Saved chats live on your Mac. Press **⇧⌘N** for a **zero retention chat**. Closing its window discards the conversation. Both modes keep local usage metrics without conversation content. Closing a chat leaves file changes in place.

An agent can read and search your chosen folder without asking. It asks before writing, editing, running commands or calling MCP tools unless you chose **Always Allow** for that folder or tool. Scheduled agents use saved permissions. Zero retention chats start with none.

LocalAgent stays offline unless you enable Remote Control. Shell commands and MCP servers are separate programs that can use the network and change files outside the working folder, even in a zero retention chat.

[What is saved and how to delete it](docs/spec/privacy-and-storage.md) · [Agent permissions](docs/spec/agent-tools.md#permissions)

## Community

[Report a bug](https://github.com/dharllc/LocalAgent/issues) · [Ask a question](https://github.com/dharllc/LocalAgent/discussions) · [Report a security issue privately](SECURITY.md)

Anyone can propose a change. [@dharllc](https://github.com/dharllc) reviews and must approve every contribution. See [Contributing](CONTRIBUTING.md) for the workflow, tests and release process.

[Changelog](CHANGELOG.md)

## License

[Apache-2.0](LICENSE). [Third-party notices](THIRD_PARTY_NOTICES.md) cover adapted code. Models are separate downloads with their own licenses.
