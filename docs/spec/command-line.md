# Command-line tool

`localagent` lists local models and runs the [screenshot organizer](screenshot-organizer.md) even when LocalAgent is closed. [Scheduled chats and agents](tasks.md) require the app to be running. The command-line tool makes no network requests and keeps no log.

## Where it is

The CLI lives in `LocalAgent.app/Contents/MacOS/localagent-cli` under `/Applications` or `~/Applications`. It is not named `localagent` because the app's executable is `LocalAgent`, and it must stay in the bundle, where MLX's Metal shaders are found. To type `localagent`, link it from a directory on your `PATH`.

Use a writable directory on your `PATH` in place of `/usr/local/bin` if needed. The command checks both install locations.

```sh
app=/Applications/LocalAgent.app
[ -d "$app" ] || app="$HOME/Applications/LocalAgent.app"
ln -s "$app/Contents/MacOS/localagent-cli" /usr/local/bin/localagent
```

## Commands

`localagent <command> [options]`, where the command is `organize-screenshot`, `models` or `help [command]`. `--version` shows the app's version. An option is `--name`, with its value as the next argument or after `=`. A bare argument is refused, most often an unquoted path with a space.

Exit status 0 means everything asked for was done, 1 that a screenshot failed or a run could not start, and 2 that the command was not understood. Answers go to standard output and errors to standard error. Nothing else is written, and under the launch agent neither goes to a file.

## `models`

Lists every model in the app's model folders ([models.md](models.md)) as `takes images`, `text only`, `makes images`, `makes video`, or `cannot be used:` with the reason.

## `organize-screenshot`

[screenshot-organizer.md](screenshot-organizer.md) says what it does to a screenshot. Give one action:

- `--file <image>` organizes this image now, whatever its name. It may repeat.
- `--watch [<folder>]` organizes each screenshot as it is saved, until stopped.
- `--new [<folder>]` and `--existing [<folder>]` run once, over screenshots saved since the last run or over every one already there.
- `--enable` saves the options and installs the launch agent (`--watch <folder>` names the folder). `--disable` removes it.
- `--status` shows the saved settings and whether the agent is loaded. `--runs` shows the last ten runs.

Options, with defaults: `--destination <folder>` (`~/Desktop/Screenshots`), `--model <repository>` (the only installed one that takes images), `--min-confidence <0-1>` (0.6), `--uncertain <review|leave>` (`review`), `--any-name` (off, undone by `--screenshots-only`), `--instructions <text>`, `--data-folder <folder>` (`~/Library/Application Support/LocalAgent Electron`). With `--enable`, `--every <minutes>` runs on a schedule and `--on-save` runs as each screenshot is saved. `--dry-run` prints where files would go and changes nothing. `--home <folder>` sets what `~` stands for, for tests, not with `--enable` or `--disable`. `--started-by <manual|watch|schedule|app>` records what started a run. The watched folder is `~/Desktop` unless one is given or saved.

- An option not given takes the saved setting, then the default. Only `--enable` saves what was given.
- `--enable` refuses when no model can be used or the folder does not exist, so a task is never left on with nothing to classify with.

### What a run prints

Each screenshot's name is printed, then its outcome (`moved to`, `needs review`, `left`, `would move to` in a dry run, or `failed`), category, name, confidence, reason and time, and a run ends with a count per outcome. Control-C or launchd stopping the agent ends the watcher with status 0 and leaves the screenshot in hand where it is.

## In the code

`core/Sources/LocalAgentCLI` has the commands, and `core/Sources/ScreenshotOrganizer` is shared with the Tasks window. `electron/CLI/main.swift` is the entry point, and `electron/project.yml` builds it. The tool does not open the app's database, and its generations are not in Analytics.
