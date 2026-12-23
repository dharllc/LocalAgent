# Scheduling a task

A scheduled task sends instructions to a local model at times you choose. Each run is a saved chat. The details are in [spec/tasks.md](spec/tasks.md).

You need an installed chat model ([adding-a-model.md](adding-a-model.md)), and an agent task needs one that can use tools. Leave LocalAgent open, since a closed app runs nothing.

## Make a task in the app

1. Open **Window > Tasks** (⇧⌘T), or click **Scheduled** in the chat window's sidebar.
2. Choose **New task**. The form opens empty.
3. Enter a **name** and **instructions**, as you would write a chat's first message.
4. Choose a trigger: every few minutes, hourly, daily, weekdays, weekly, custom or manual. Manual runs only on **Run now**.
5. Choose the **model**. **Default** is the model a new chat starts with at run time.
6. Under **Runs as**, leave **Agent** or choose **Chat**, which has no tools. An agent works in a folder of its own unless you pick one with **Choose…**.
7. Choose **Create**.

Select a task to see its **History**, or to pause, edit or delete it. **Run now** starts a run at once, so use it to try a task.

A custom schedule is five `cron` fields (minute, hour, day of the month, month, day of the week), such as `30 8 * * 1-5` for 8:30 on weekdays ([grammar](spec/tasks.md#a-custom-schedule)).

## What a run is

A run starts a chat titled with the task's name and sends the instructions as its first message. You can open, stop and continue it. **History** shows the 100 newest runs, and a click opens the run's chat. A run is Running, Waiting for your permission, Completed, Failed, Stopped, Skipped (the task came due during its last run) or Interrupted.

When the app reopens or the Mac wakes, a task runs once for its latest missed time if it was within the last seven days. The scheduler skips older times and times missed while paused.

## Permissions

Scheduling grants no permissions. An agent run uses the same permissions as a saved agent chat. If it asks, open the run to answer. The scheduler skips later runs of that task while it waits.

- Built-in file writes, edits and commands ask unless you chose **Always Allow in This Folder…** from **Ask First** in a saved agent chat there. A task's own folder starts at Ask. Review or revoke folder grants in **Settings > Agent**.
- Enabled MCP servers are available to scheduled agents. A tool with **Always Allow This Tool** can run without asking even when the folder is set to Ask.
- Saving or removing a skill always asks.

## Write the file by hand

A task is one file, `~/Library/Application Support/LocalAgent Electron/tasks/<id>/TASK.md`, where `<id>` is the name in lowercase with hyphens. You can write it yourself.

```
---
name: "Daily briefing"
schedule: daily
time: "09:00"
mode: agent
folder: "/Users/me/Notes"
status: active
---

Read the notes that changed since yesterday and say what is unfinished.
```

The instructions follow the second `---`. [spec/tasks.md](spec/tasks.md#the-file) lists every key. A changed file applies from the next run, and a file the app cannot use is listed with the reason and does not run.

## When a run fails

The row says why. Choose another model or switch it on in Settings > Models, choose a missing folder again, choose a model that can use tools or run as a **Chat**, or choose a smaller model. A Skipped run means the run before it is still going, often waiting for your permission.

## Pause and delete

The switch on a task's page pauses it, and **Run now** still works. Deleting a task removes its file, runs and own folder. Its chats stay.

## Privacy

The model runs on your Mac. Commands and MCP servers can use the network: [Exa](adding-an-mcp-server.md#web-search), for example, receives what is searched for.
