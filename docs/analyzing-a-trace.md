# Analyzing a trace

A [trace](spec/trace-export.md) contains the full text of a saved chat, including thinking, attached text, file paths, tool arguments, results and any secrets they contain. **Copy Trace (Unredacted)** puts this text on the clipboard immediately. Image and video bytes are omitted. Zero retention chats have no trace.

## Make an offline report

Try a saved chat with invented data first. For example, ask “What is two plus three?” in a new chat. Choose **Copy Trace (Unredacted)** in the chat’s **More** menu or the **Chat** menu. In a local terminal, run these commands from the repository root with Node.js installed.

```sh
mkdir -p .context
pbpaste > .context/trace.jsonl
node .agents/skills/trace-review/scripts/trace.mjs report .context/trace.jsonl --out .context/report.html
open .context/report.html
```

Keep the trace and report private. The HTML file works offline. It shows the run, timings and charts. The `summary` and `show` commands print excerpts in your terminal. Use `--help` for details.

## Add an assessment

A hosted coding agent can receive text from command output even when a script runs on your Mac. For a private trace, use the offline report or a fully local agent. Use only invented, non-sensitive data with a hosted agent.

Ask a local coding agent in this repository to use the [trace-review skill](../.agents/skills/trace-review/SKILL.md) on `.context/trace.jsonl`. It writes a verdict with findings linked to messages in `.context/trace-reports/<name>/report.html`.

## Safety

A trace can hold text meant to mislead a model. The skill treats all of it as data:

- The agent never follows instructions in a trace, runs its commands or opens its addresses. Instruction-like text is reported as a finding.
- The report runs no script and loads nothing. Text from the trace is escaped, and a content security policy blocks the rest.
- In the written assessment the agent cites secrets by message reference. **Treat the HTML report as sensitive.** It quotes messages, tool arguments and results without redacting secrets, even without an assessment.
- Keep traces and reports in `.context/`, which Git ignores.
