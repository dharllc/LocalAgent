# AGENTS.md

Instructions for coding agents working in this repository. `CLAUDE.md` is a symlink to this file.

LocalAgent is a macOS app for chatting with local models and running agents on them. Electron draws the windows with React and shadcn/ui. A Swift 6 core does the inference, storage, tools and view models, and runs in Electron's main process as a Node-API module. It needs Apple Silicon and macOS 27 or later. MLX is the only engine: do not add llama.cpp, GGUF support or connections to other model servers.

Read [the overview](docs/spec/overview.md) first, then the spec file for the area you are changing. [Architecture](docs/spec/architecture.md) has the modules and the repository layout. [Decisions](docs/decisions.md) says why things are the way they are.

## Commands

Run these at the repository root.

```sh
make doctor          # check the toolchain and list the models on disk
make build           # package the app in electron/build/
make run             # build, install in /Applications and open it
make install-check   # was the installed app built from this checkout?
make test            # test-core, then test-electron, with windows hidden
make test-core       # Swift tests and the 100% coverage gate
make test-electron   # Node and renderer unit tests, then the packaged app
make test-headful    # the same tests with visible windows; takes over the desktop
make test-model      # also the Swift tests that load a real model
make test-electron-model  # also generate with a real model in the app
make lint            # format and lint Swift, check the scripts, type-check the renderer
make gallery         # screenshots of every screen, light and dark (NAME=<scenario> for one)
make version-check   # check the release note against origin/main
make publish TO=<folder>  # commit this release to a clone of the public repository
```

In `electron/`, `npm run typecheck` and `npm run test:unit` check the renderer without building the app.

Use the hidden test runs for routine work. Run `make test-headful` only when the desktop is free.

## Finishing a change

For a public contribution, follow [CONTRIBUTING.md](CONTRIBUTING.md). The installation and versioning steps below apply to the maintainer's development repository, which has a tracked `release-notes/` directory.

The maintainer uses the installed app, so a change to the app is not delivered until that copy is rebuilt. `scripts/build-stamp.sh` lists the files that go into the app. They include `release-notes/`. When you change any of them, finish with:

```sh
make run
make install-check   # must print UP TO DATE
```

Put the `UP TO DATE` line in your report. `make run` quits the running app and cuts off a response in progress, so check that nobody is using it.

If you changed Electron code (`electron/main`, `phone`, `renderer`, `Bridge`, `CLI`, packages or build settings), also run `make test-electron`.

## Hard rules

A change that breaks one of these is wrong even if the tests pass.

1. **Offline by default.** The Swift core, the desktop pages and the HTML page viewer make no network requests. Only the opt-in Remote Control helper may serve a paired phone, from a loopback listener behind private Tailscale Serve, with the owner's Tailscale login and pairing required and zero retention chats excluded. The phone site talks only to its own origin. MCP servers are local child processes, never a web address. Any other networking needs a decision first. Do not loosen `HTMLPage` or `HTMLPageController` without `NoNetworkTests.aPageReachesNothing`, and run that test after a macOS update.
2. **Never log conversation content.** No prompts, responses, file contents or tool arguments in logs, crash reports or analytics.
3. **Zero retention means nothing about the conversation on disk.** Only metrics without content may be written.
4. **Metrics never contain or refer to content.** `generations` and `tool_runs` have no chat reference and no text from a conversation. A tool run names a built-in tool, `mcp` or `unknown`, never a server, a server's tool, a skill, an argument or a result.
5. **Anything that modifies needs permission.** Tools that write, edit or run something go through the permission gate. A scheduled task has no permission setting of its own, and nothing answers a prompt for the user. The screenshot organizer is a fixed procedure, and turning it on is its permission.

## Working rules

- **Spec first.** When behavior changes, update its file in `docs/spec/` in the same pull request. When a decision changes, update `docs/decisions.md`.
- **Keep the docs short.** Describe what the app does now. Leave out history, measurements and lists of tests.
- **Code comments cite docs** by file and heading. When you rename a heading, fix the comments that name it.
- **Do not invent names.** Check every dependency, API and model identifier against its source. MLX Swift APIs change often.
- **Behavior goes in the Swift view models** in `core/Sources/AppUI`, with tests, and reaches a window through the bridge. The renderer only draws.
- **Tests** live in `core/Tests/`, mirroring `core/Sources/`, and in `electron/tests/`. Swift tests use Swift Testing, injected clocks and the scripted engine. Pass `InMemoryDefaults` for preferences, never `UserDefaults(suiteName:)`.
- **Coverage stays at 100%** for gated files. Do not add an exclusion to get a change through. Keep logic out of excluded files.
- **Swift 6 language mode**, strict concurrency. Inference and storage run off the main actor.
- **Module names must not collide** with a dependency's. See [Modules](docs/spec/architecture.md#modules).
- **Never commit** build output, model files or anything from `.context/`. A test that needs a real model must be opt-in (`LOCALAGENT_MODEL_TESTS=1`).
- **Adapted code** names its source in the file header and in `THIRD_PARTY_NOTICES.md`.
- To download a model, follow [Add a model](docs/adding-a-model.md).

## Versioning

Each pull request adds one new file to `release-notes/`, also for docs and tests: `<short-name>.<patch|minor|major>.md`, holding a plain sentence or two with no heading or list. Use `patch` for fixes, refactors, docs and tests, `minor` when a user can do or see something new, and `major` only when the maintainer asks. Pick the largest that applies.

Leave `VERSION`, `CHANGELOG.md` and merged notes alone. The build numbers releases in merge order starting at 1.0.0 with `public-launch.patch.md`. A branch's version is a preview. Only the public repository gets new release tags.

## Publishing

The public repository gets one commit per release. `make publish` makes it from merged code. Never push this repository's branches, tags or history there. `scripts/publish.sh` explains the steps. Bring approved community changes into development before publishing. Only @dharllc may approve contributions. Detailed implementation and publishing instructions in `docs/maintainers/` stay out of the public snapshot.

## Electron interface

Paths here are relative to `electron/`.

1. **Build from `renderer/src/components/ui`.** Do not write a control shadcn/ui has, and do not add another component library, CSS framework or CSS-in-JS. Where a component's look does not fit, use the Radix primitive under it.
   - Add a missing one with `npx shadcn add <name>`. Then remove its `outline-none` and `focus-visible:ring-*` classes, so the focus ring in `globals.css` applies, and size it like `button.tsx` (28-pixel controls, `text-sm`).
   - A new npm package needs a reason. Pin its exact version in `devDependencies`.
   - Wrap a `Switch` in a `<span>` before giving it a tooltip. A Radix tooltip overwrites the `data-state` the switch draws from.
   - A part that several windows draw lives once in `components/`.
2. **Colors, type, spacing and radii come from the tokens** in `renderer/src/styles/`. Spacing is Tailwind's 4-pixel grid. A component has no color literal and no font size or radius outside the scale. Every screen must work in light and dark, and a zero retention chat is always dark. A new token goes in `:root` and `.dark` as six-digit hex, and in `tests/renderer/contrast.test.ts` if it carries text or a control's edge (4.5:1 for text, 3:1 for edges and chart marks). The accent is only for the primary action, selection, links and checked controls.
3. **Icons are lucide-react.** An icon-only button is `components/icon-button.tsx`. Other tooltips are `components/hint.tsx`, never `title`, except to show text that was cut. Put a tooltip inside a menu's or popover's trigger.
4. **State comes from the bridge.** Draw the snapshot, send one command per control, and read again on `onChange`. Store nothing in the page. Do not copy or recompute a string, number or order the view models own. If the snapshot lacks something, add it in Swift. A text field that echoes through the snapshot keeps its own value while it has focus.
5. **The content security policy stays strict.** No inline script, style or event handler, no `unsafe-inline` or `unsafe-eval`, no font files, no remote address, no `fetch`, no logging, no source maps. React's `style` prop is fine. A `<style>` element made at run time needs the document's nonce (`lib/nonce.ts`). Model output is drawn as text. Do not loosen `main/policy.cjs` or `tests/renderer/source.test.ts` to get a change through.
6. **`data-testid` on every control a test touches**, as `<region>-<control>`. Repeated items share an id and carry `data-id`. Open Radix menus in tests with `openMenu()` from `tests/page.cjs`, because they react to pointer-down, not click.
7. **An interface change is done when** its gallery scenarios exist in `scripts/gallery/`, you have looked at their screenshots in light and dark, its Vitest tests pass and `make test-electron` passes. A new packaged test is a new file in `tests/`, registered in `tests/driver.cjs` and copied by `scripts/smoke.cjs`.
8. **What is native stays native:** the HTML page viewer, the menu-bar icon, the menus, and the file, folder and save panels. Moving one into Chromium needs a decision.

### Adding a window kind

1. Add `renderer/<kind>.html` with one module script and nothing inline, and list it in `surfaces` in `vite.config.mts`.
2. Put its code in `renderer/src/surfaces/<kind>/`. Its `main.tsx` imports `@/styles/globals.css` and calls `adoptDocumentNonce()` and `setAppearance()`.
3. Add it to `surfaces` in `main/policy.cjs` with its page, window options and the commands it may send, each named `<kind>.…`. Leave out commands that take a path or open or close the window.
4. In `Bridge/Surfaces.swift`, give it `<kind>.open`, `<kind>.close` and `<kind>.snapshot`, and send `surfaceChanged` when the snapshot changes.
5. Open it with `openSurface('<kind>', args)` in the main process. Swift asks for one with the bridge event `openSurface`.
