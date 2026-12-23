# Organizing screenshots

LocalAgent can file new macOS screenshots by itself. A local vision model looks at each one, and the file moves to a folder such as `~/Desktop/Screenshots/Code and Terminals/Swift Build Error.png`. It runs on this Mac with no network requests and never replaces or deletes a file ([details](spec/screenshot-organizer.md)).

## Turn it on

You need an installed model that takes images ([adding-a-model.md](adding-a-model.md)). A smaller one suits it.

1. Open **Window > Tasks** (⇧⌘T), or click **Scheduled** in the chat sidebar.
2. Choose **Add the screenshot organizer**. It is added, off.
3. Open its settings with the edit button. Choose the model, and check the watched folder and destination (`~/Desktop/Screenshots`).
4. Turn on the switch on the task's page.

macOS then starts it at login, whether or not LocalAgent is open. When it asks whether LocalAgent may read the Desktop folder, allow it.

Only later screenshots are filed. **Organize Existing** files those already there, and **Run now** files new ones at once. History shows where each went and why.

## In the terminal

[Link the tool](spec/command-line.md) once.

Use a writable directory on your `PATH` in place of `/usr/local/bin` if needed. The command checks both install locations.

```sh
app=/Applications/LocalAgent.app
[ -d "$app" ] || app="$HOME/Applications/LocalAgent.app"
ln -s "$app/Contents/MacOS/localagent-cli" /usr/local/bin/localagent
```

Preview where existing screenshots would go without moving any files.

```sh
localagent organize-screenshot --existing ~/Desktop --dry-run
```

Run this only if you want macOS to move new screenshots automatically every hour.

```sh
localagent organize-screenshot --enable --every 60
```

## Choices worth knowing

- Below a confidence of 0.6 a screenshot goes to `Needs Review` under its own name, or stays if you choose that.
- Only screen captures, or files named "Screenshot…" or "Screen Shot…", are taken. **Every image** takes every image in the folder.
- The model has no tools, so text inside a screenshot can at worst give that file a wrong name or folder.

## When a screenshot is not filed

Open the run in the Tasks window. Each failure says why.

- No usable model: install or choose one in the settings.
- macOS does not allow the folder: allow LocalAgent in System Settings > Privacy & Security > Files and Folders.
- On, but not running: turn it off and on, then allow LocalAgent in System Settings > General > Login Items.
- The model's answer could not be used: the file is tried three times. Choose a larger model if it keeps failing.

## Turn it off and remove it

Turn the switch off, or run `localagent organize-screenshot --disable`. Settings, runs and filed screenshots stay. The task's delete button and **Delete Everything** in Settings > Privacy also remove its settings and runs, never screenshots.

## What is kept

In `~/Library/Application Support/LocalAgent Electron/tasks/screenshot-organizer/`: the settings, a record of handled files and the newest 200 runs. A run holds the category, name and reason the model gave, so it is as private as the screenshots. Nothing is logged.
