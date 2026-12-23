# Architecture

LocalAgent is an Electron app over a Swift core. Inference runs in Electron's main process without a Python runtime. The optional [screenshot organizer](../organizing-screenshots.md) uses a background launch agent.

## Modules

The Swift package in `core/` has one target per module.

| Module | Responsibility | Depends on |
|---|---|---|
| `AppCore` | Shared types | nothing |
| `Inference` | The MLX engine, scheduling and timing, image and video models | `AppCore` |
| `ModelCatalog` | Finding and classifying models | `AppCore` |
| `Persistence` | Database, metrics, in-memory store for zero retention chats, files for servers, skills and tasks | `AppCore` |
| `MCPClient` | The client for local MCP servers | `AppCore` |
| `AgentTools` | Tools, the agent loop, the permission gate | `AppCore`, `Inference`, `MCPClient` |
| `ScreenshotOrganizer` | The screenshot organizer | `AppCore`, `Inference`, `ModelCatalog` |
| `LocalAgentCLI` | The command-line tool's commands | `ScreenshotOrganizer` and what it uses |
| `AppUI` | View models and the native panels | all but `LocalAgentCLI` |

- MLX types stay inside `Inference`. Only `Persistence` touches the database. Only `MCPClient` starts or speaks to a server.
- `AgentTools` calls a server's tool in one place, behind the permission gate. `AppUI` shows a server's status and never calls its tools.
- Behavior belongs in the Swift view models. The renderer draws it.
- A module name must be unique across every dependency, because Swift packages share one namespace. `swift-transformers` already has `Models`, `Hub`, `Generation` and `Tokenizers`.
- Modules meet at protocols (`Engine`, `InferenceServing`, `ChatStore`, `PermissionStore`, ...). `AppEnvironment` carries them, and its live wiring is the only place that names the concrete types.

## The app

The Electron main process manages windows. Each renderer draws a snapshot from the Swift bridge and sends commands back through it. The [HTML viewer](../decisions.md#0008-html-pages-run-in-a-web-view-with-no-network), menus and file panels are native. Inference and storage run off the main actor.

### Remote Control

A separate utility process serves the phone site (`electron/phone`) when the user turns it on. Desktop pages cannot enable or reach it. See [Remote Control](remote-control.md).

## Dependencies

Exact versions are in `core/Package.resolved` and `electron/package-lock.json`.

- `mlx-swift-lm` and `mlx-swift` run models. Both are pinned to a minor version, because their APIs change between releases. See [Upgrading the MLX library](inference.md#upgrading-the-mlx-library).
- `swift-transformers` provides tokenizers and chat templates. It brings in a Hugging Face client that can use the network. The app never calls it, and a test checks that the app opens no connection.
- `GRDB.swift` provides SQLite.
- Electron, React, shadcn/ui, Radix, Tailwind CSS and Vite are build-time packages. Nothing is installed or fetched when the app runs.

Keep this list short. A new dependency needs a reason in the pull request.

## Repository layout

```text
core/            the Swift package: Sources, Tests, and the coverage gate in scripts/
electron/        the app
  main/          main process, preload, window policy, Remote Control
  Bridge/        the Swift bridge and its Node-API entry point
  CLI/           entry point of the command-line tool
  renderer/      desktop pages: components, design tokens, one folder per window kind
  phone/         the Remote Control site
  scripts/       build, packaging, install, packaged-test runner, screenshot gallery
  tests/         Node tests (*.test.cjs), packaged-app tests (*.cjs), renderer/ (Vitest)
docs/            guides, spec/ and decisions.md
scripts/         toolchain check, versioning, build stamp, publishing
.agents/skills/  skills for coding agents working in this repository
```

## Build and run

`make build` installs the pinned npm packages, builds the renderer with Vite, generates the bridge's Xcode project with XcodeGen, builds the bridge and the command-line tool in Release, and packages `electron/build/LocalAgent-darwin-arm64/LocalAgent.app`. The native build log is `electron/build/native.log`.

`make run` also installs the app in `/Applications`, or `~/Applications` when that is not writable, and opens it. It asks a running copy to quit first and goes by bundle identifier, so it never touches another app with the same name.

The app gets an ad hoc signature, which is enough to run it on the Mac that built it. macOS may ask for folder access again after a rebuild, because the signature changes with each build. The App Sandbox is off, because the app has to read the model cache and run commands in a folder you choose.

Each build carries a fingerprint of its inputs (`scripts/build-stamp.sh`). A source archive is fingerprinted from its files even when unpacked inside another repository. `make install-check` compares the installed app with those inputs.

A published snapshot includes its version and changelog. A shallow clone or source archive is enough to build.

## Tests

- `make test-core` runs the Swift tests and fails if a gated file has a line that no test runs. `core/scripts/coverage-exclusions.txt` lists the few exceptions with reasons: the MLX adapter, which needs real weights, and four files that drive system panels and WebKit.
- `make test-electron` runs the Node and renderer unit tests, then drives the packaged app in a disposable profile with its windows hidden. The test entry point is never shipped.
- `make test-headful` runs both with visible windows and adds checks of focus, tabs and system panels. It takes over the desktop.
- `make test-model` and `make test-electron-model` add tests that load a real local model.
- `make gallery` writes a screenshot of every screen in light and dark to `.context/gallery/`, drawn from fixtures. `LOCALAGENT_SMOKE_SHOTS=<folder> make test-electron` captures the real windows.
