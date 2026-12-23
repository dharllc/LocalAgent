# Adding a skill

A skill is a set of instructions that LocalAgent's agent reads when a task calls for them. This page can be handed to a coding agent. The behavior is in [spec/skills.md](spec/skills.md).

## What a skill is

A folder named for the skill, holding a `SKILL.md`:

```markdown
---
name: release-notes
description: Writes release notes from the commits since the last tag. Use it before tagging a release.
---

# Release notes

1. Run `git log $(git describe --tags --abbrev=0)..HEAD --oneline`.
2. Group the commits under Added, Changed and Fixed.
```

- `name` is 1 to 64 lowercase letters, digits and hyphens (none first, last or doubled) and must equal the folder's name.
- `description` says what the skill is for and when to use it. The model decides from it whether to read it.
- Keep the instructions short: a local model's context is small. Other files, such as `references/style.md`, can sit in the folder for the instructions to name.
- This is the open Agent Skills format. Other keys are ignored. A skill grants no permissions. The agent uses the [usual tool permissions](spec/agent-tools.md#permissions).

Skills live in `~/Library/Application Support/LocalAgent Electron/skills/`. **Settings > Skills** has **Show Skills Folder in Finder** and **Copy Path** beside **Add**. A skill put there by hand appears at once.

## Ways to add one

- **Ask the agent.** In a saved agent chat with a working folder, say "I want to create a skill" or "Save this as a skill called release-notes". It shows the whole file and waits for **Allow Once**. Saving and removing always ask.
- **Use an installer.** The installer can download files and change your project. Choose **Ask Before Each Change** to review the command first. For example, ask the agent to run `npx skills add vercel-labs/agent-skills --skill web-design-guidelines -a claude-code -y` and add the installed skill. **Always Allow in This Folder** lets the command run without a prompt. Saving the skill in LocalAgent still requires approval.
- **Settings > Skills > Add.** **New Skill…** opens an editor on a template, **Paste from Clipboard** on a copied `SKILL.md`, and **Add from Folder…** takes a skill's folder or a project folder, finding every skill inside, hidden folders included.
- **By hand or with a coding agent.** Make the folder and `SKILL.md` in the skills folder.

## Using one

A skill is offered only in an **agent** chat with a **working folder**. **Tools**, beside the message box, lists them. Small models often need telling: "Use the release-notes skill."

## When a skill does not show up

Settings > Skills marks an unusable folder in red with the reason. Usual causes: `SKILL.md` missing from the skill's own folder, a missing or unclosed `---` block, a `name` that breaks the rule or differs from the folder's, or no `description`.
