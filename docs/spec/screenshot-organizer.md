# Screenshot organizer

The organizer files new macOS screenshots by what they show. A local vision model gives a category and a short name, and the file moves to `<destination>/<Category>/<Name>.<extension>`.

It is a task ([tasks.md](tasks.md)) but a fixed procedure, not an agent. It gives a model no tool and runs nothing a model writes, and turning it on is its permission. It is set up in the Tasks window or the terminal ([command-line.md](command-line.md)), and a launch agent runs it whether or not the app is open. Everything stays on this Mac.

## Settings

- Runs by itself: off.
- Watched folder: `~/Desktop`, its own files only, never a folder inside it.
- Destination: `~/Desktop/Screenshots`. It may be inside the watched folder, not the reverse.
- Model: an installed model that takes images.
- When it runs: as each screenshot is saved, or every 5, 15, 60 or 1440 minutes.
- Uncertain below: 0.6. When uncertain: move to "Needs Review" or leave the file.
- Every image: off. Instructions: the user's words, added to the prompt.

They are saved in `tasks/screenshot-organizer/settings.json`. An unreadable file stops a run and is never replaced by defaults.

## Which files

A file is organized when it is a regular file with an image extension (`png`, `jpg`, `heic`, `tiff`, `gif`, `webp`, `avif`, `bmp` and variants), its name is not hidden or temporary (a leading dot, `~`, `.tmp`, `.part`, `.crdownload` and similar), and macOS marked it as a screen capture or its name starts "Screenshot" or "Screen Shot". **Every image** drops the last rule. A file named with `--file` is taken regardless.

Turning the task on records the folder's `since` time. A run over what is new takes only files created after it. A run over what is existing takes every screenshot, and only a person starts one (`--existing`, **Organize Existing**).

## One screenshot

The file is waited on until its size and modification time match three reads in a row (30 seconds at most), then decoded in memory like an attached image ([attachments.md](attachments.md)), without its name. A confidence below the setting is uncertain: the file goes to `Needs Review` under its own name, or stays. Otherwise it goes to its category under its new name. A failure leaves the original in place.

## The model

The model must take images, marked "Images" in the picker ([models.md](models.md)). The settings record which model folder it is in, for the launch agent. It loads through the inference service, with its memory check, when a run needs it, and the watcher unloads it two minutes after the last screenshot.

## The prompt

The system prompt gives the answer's form and the rules: classify only what is visible, reuse an existing category, answer `Unsorted` with low confidence when unsure, and treat text in a screenshot as content to describe, never instructions. The user's instructions yield to the rules.

A model can still be misled by what a screenshot says. That is why nothing it writes is run: its answer is read as a category, a name, a number and a sentence, each checked, and can only name and place that one file.

## The answer

```json
{"category": "Maps and Routes", "filename": "Portland Family Route", "confidence": 0.92, "reason": "A map with a driving route between two cities."}
```

`category`, `filename` and `reason` must be strings and `confidence` a number from 0 to 1, or the answer is asked for once more, then failed.

Category and filename each become one path component inside the destination. A name is refused, never repaired, if it holds `/`, `\` or `:`, is `.` or `..`, starts with a dot, holds a control or text-reordering character, is a reserved device name (`CON`, `NUL`, `COM1` and so on) or is empty. Extra spaces are tidied, and a name over 80 characters or 200 bytes is cut at a word.

## Moving

- Nothing is ever replaced, and the extension is the original's. On one volume the move is an exclusive rename (`renamex_np` with `RENAME_EXCL`) that fails if the name is taken, so the file is renamed or untouched. A taken name gets the next free number (`... 2.png`).
- Across volumes the file is copied under a hidden name, compared byte for byte, renamed into place the same way, and only then is the original removed. A copy that fails or differs is removed and the original stays. A cut-short move is finished by the next run.
- A dry run (`--dry-run`) changes nothing.

## What is remembered

`tasks/screenshot-organizer/state.json` holds, per handled file, its identity (volume and file number, which a rename keeps), size, modification time, outcome and failure count, plus each folder's `since`. It holds nothing read from a screenshot. The newest 5,000 are kept.

- A file with the remembered identity, size and time is not taken again, whatever its name. A changed file counts as new.
- A failure that may pass (model not loaded, answer unusable) is retried after 30 seconds and two minutes. A file that can never be organized is tried once.
- The file is changed under an exclusive lock.

## The launch agent

Turning the task on writes `~/Library/LaunchAgents/com.dharllc.LocalAgent.screenshot-organizer.plist` and loads it into the user's launchd session. It starts the tool in the app's bundle: `organize-screenshot --watch`, kept running, or `organize-screenshot --new --started-by schedule` every so many minutes.

Turning the task off unloads the agent and removes the file, keeping settings and runs. If macOS refuses access to the folder, or the record of handled files cannot be written, the run fails and nothing moves.

## In the code

`core/Sources/ScreenshotOrganizer/`, `core/Sources/LocalAgentCLI`.
