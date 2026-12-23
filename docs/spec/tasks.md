# Tasks

The Tasks window lists two kinds of task. A scheduled task sends the user's instructions to a model on a schedule, while the app is open, and each run is a saved chat. Organize Screenshots is a fixed procedure that macOS runs through a launch agent and the command-line tool, open app or not ([screenshot-organizer.md](screenshot-organizer.md), [command-line.md](command-line.md)). Each keeps 200 run records, 100 shown.

## Scheduled tasks

A scheduled task has a name, instructions, a model (an installed chat model, or **Default**, the model a new chat starts with at the time of the run), a schedule, a mode (**Agent**, the default, or **Chat**), for an agent an optional folder, and a status of active or paused.

Schedules: every few minutes (counted from midnight), hourly, daily, weekdays, weekly, custom, and manual (only on **Run now**). Times are local, and the shortest gap is a minute. There is no one-time run.

### A custom schedule

Five fields as in `cron`: minute (0-59), hour (0-23), day of the month (1-31), month (1-12 or `jan`-`dec`) and day of the week (0-7 or `sun`-`sat`; 0 and 7 are Sunday). Each field is `*`, a value, a range `1-5`, a step `*/15` or `10-50/10` or `5/20`, or several of these separated by commas. `30 8 * * 1-5` is 8:30 on weekdays.

- When both day fields are narrowed, a day matching either counts, as in `cron`.
- A schedule that never comes (`0 0 31 2 *`) or cannot be read is refused with an explanation.
- Not read: seconds, years, `@daily`, `?`, `L`, `W`, `#`.

### The file

A task is `tasks/<id>/TASK.md` in the app's data folder. `<id>` is the name lowercased with a hyphen for each run of other characters ("Daily briefing" is `daily-briefing`), with a number added if taken. The file is a block of keys between two lines of `---`, then the instructions:

```
---
name: "Daily briefing"
schedule: daily
time: "09:00"
model: "mlx-community/Qwen3.6-35B-A3B-4bit"
mode: agent
folder: "/Users/me/Notes"
status: active
created: 2026-12-20T17:00:00Z
---

Read the notes that changed since yesterday and say what is unfinished.
```

| Key | Value | Default |
|---|---|---|
| `name` | The task's name | The folder's name |
| `schedule` | `minutes`, `hourly`, `daily`, `weekdays`, `weekly`, `custom` or `manual` | `manual` |
| `every` | Minutes apart, 1 to 1440 (`minutes`) | 15 |
| `minute` | 0 to 59 (`hourly`) | 0 |
| `time` | `"HH:MM"`, 24-hour (`daily`, `weekdays`, `weekly`) | `09:00` |
| `day` | English day name (`weekly`) | Monday |
| `cron` | Five fields (`custom`) | None: unusable |
| `model` | Repository | The default model |
| `model-folder` | Which model folder, if two hold it | Any |
| `mode` | `agent` or `chat` | `agent` |
| `folder` | Absolute path, agent only | `tasks/<id>/files/` |
| `status` | `active` or `paused` | `active` |
| `created` | ISO 8601 time | Unknown |

The instructions follow the second `---` and cannot be empty.

- The folder is watched, so a task can be written, edited or removed by hand. Edits apply from the next run.
- A file that cannot be used (no settings block, no instructions, an unknown value, over 256,000 bytes) is listed with the reason and does not run.
- A key is read only for its schedule. Editing in the window rewrites the file, dropping keys the app does not read.

### How a scheduled task runs

One scheduler (`TaskScheduler`) starts with the app and runs with every window closed.

- It looks every minute. A task is due when its schedule's latest time is later than the time it was last dealt with (`state.json`), and then runs once.
- Nothing runs while the app is closed or the Mac sleeps. A task that missed times then runs once, for the latest, marked late (over five minutes). Times missed over seven days ago are let go.
- Pausing skips automatic starts. **Run now** and a [paired iPhone](remote-control.md)'s **Run** still work.
- One run of a task at a time. A task that comes due during its own run, even one waiting for permission, is recorded as skipped.

A run starts a saved chat titled with the task's name and sends the instructions as its first message. It is an ordinary chat afterward, working on with no window on it. An agent run has what any new agent chat has ([agent-tools.md](agent-tools.md)), in the named folder or `tasks/<id>/files/`. Its first turn has the origin `scheduled_task` ([analytics.md](analytics.md)).

**A scheduled task grants nothing.** It has no permission setting of its own. Scheduled agents use the [saved chat permissions](agent-tools.md#permissions). A folder grant covers built-in file writes, edits and commands. A saved MCP tool grant applies even in a task's own folder, which starts at Ask. Saving or removing a skill always asks. A pending prompt shows "Waiting for your permission" and blocks later runs until the user answers or stops the run.

A run that cannot start is recorded as failed, with no chat: the model is missing or off, there is no default model, the folder is gone, an agent's model lacks tool support, or the model is too large.

### What a run records

One JSON file per run in `tasks/<id>/runs/`: start and end, the trigger (**On schedule**, **Late: was due …**, **Run now**), the outcome (Completed, Failed, Stopped, Skipped or Interrupted), the chat's id and, if it did not complete, the reason. A run holds nothing of the conversation. Deleting a task removes its file, state, runs and own folder, not its chats or a folder it was given.

## What a task keeps

In the app's data folder, in `tasks/`: `<id>/TASK.md`, `<id>/state.json`, `<id>/runs/<time>-<id>.json`, `<id>/files/`, and `screenshot-organizer/` with `settings.json`, `state.json`, `state.json.lock` and `runs/`. While the organizer is on, its launch agent's definition is in `~/Library/LaunchAgents`. Organizer runs hold categories and names, so they never reach a log or the metrics tables. **Delete Everything** in Settings > Privacy removes all of it and turns the organizer off ([privacy-and-storage.md](privacy-and-storage.md)).

## The Tasks window

**Window > Tasks** (⇧⌘T) and **Scheduled** in a chat sidebar open it. Closing it stops nothing. Each task's page has its settings, a pause switch, **Run now**, edit, delete and a history whose click opens the run's chat. **Clear** removes the stored records.

## In the code

`ScheduledTask.swift` and `CronExpression.swift` in `core/Sources/AppCore`, `TaskScheduler.swift` and `TasksViewModel.swift` in `AppUI`, `ScheduledTaskFolderStore.swift` in `Persistence`, and `surfaces/tasks/` in the renderer.
