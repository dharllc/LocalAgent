# Skills

A skill is a set of instructions saved for one kind of task. The agent is told which skills exist and reads one's instructions when a task calls for them. To add one, see [adding-a-skill.md](../adding-a-skill.md).

A skill grants no permissions. The model uses its own tools under the [usual permission rules](agent-tools.md#permissions). The prompt lists each skill's name and description, and the instructions are read only when the model asks, to save context. The app fetches no skills.

## The format

Skills use the open Agent Skills format: a folder named for the skill, holding a `SKILL.md` and optionally files it refers to.

```
release-notes/
  SKILL.md
  references/style.md
```

```markdown
---
name: release-notes
description: Writes release notes from the commits since the last tag. Use it before tagging a release.
---

# Release notes

1. Run `git log $(git describe --tags --abbrev=0)..HEAD --oneline`.
2. Group the commits under Added, Changed and Fixed.
```

| Field | Rule |
|---|---|
| `name` (required) | 1 to 64 lowercase ASCII letters, digits and hyphens, with no hyphen first, last or doubled. It must equal the folder's name. |
| `description` (required) | Not empty. The model is shown the first 240 characters. |
| `allowed-tools`, other keys | Kept, never acted on. Nothing a skill says changes what asks. |

The opening block is read by the app's own small reader, not a YAML library, so unusual YAML may show as not valid.

## Storage

Skills are the folders in `~/Library/Application Support/LocalAgent Electron/skills/`, with no index or database row, so a skill can be edited by hand. Preferences hold the switched-off names and whether the agent may save skills.

- The app watches the folder, so a skill added outside is offered from the next turn.
- A folder that cannot be used is shown in red with the reason and never offered: no `SKILL.md`, one over 256,000 bytes, a missing or unclosed opening block, an invalid `name` or `description`, or a `name` that is not the folder's.
- A skill is never written over unseen: if the skill changed since the caller saw it, nothing is written.
- Skills in a working folder are not read, because a repository would otherwise put its own text into the prompt.
- **Delete Everything** removes every skill.

## In a chat

Only agent chats with a working folder use skills. A skill is on for every such chat or none.

| Tool | Does | Asks |
|---|---|---|
| `use_skill` (`name`, optional `file`) | Returns the instructions or another file of an enabled skill | No |
| `save_skill` (`name`, `description`, `instructions`, or `folder`) | Writes a skill, or copies a skill folder from the working folder | Every time |
| `remove_skill` (`name`) | Removes a skill's folder | Every time |

`save_skill` and `remove_skill` are offered only in a saved chat while **Let the agent add and remove skills** is on.

`use_skill` returns the skill's folder path (so a command can run a script it ships), its other files, and at most 64,000 bytes of instructions. With `file` it returns that file, checked like a file tool's path with the skill's folder as the boundary. Descriptions are made one line in the prompt, so a skill cannot add lines to the app's instructions.

### Saving a skill

`save_skill` makes a skill from a conversation or adds one installed in the working folder. An installer such as `npx skills add` runs through `run_command`, which asks unless the folder is set to **Always Allow**.

What cannot be done is refused before asking. The prompt shows the name, the diff of `SKILL.md`, and the files that come with a copied folder. The choices are **Deny** and **Allow Once**. Written out, only `SKILL.md` is written. From a folder, the whole skill is replaced.

**Saving and removing ask every time, also in a folder set to always allow**, because a skill changes what every later agent chat is told. There is no setting they fall under. `remove_skill` shows what goes. Stop withdraws either prompt.

**A zero retention chat is never offered them**, since its conversation must leave nothing on disk. It still uses skills.

### In the window

The composer's **Tools** menu lists the skills the next turn offers and has **Skills…**, which opens Settings > Skills.

## Settings

**Settings > Skills** lists each skill with a switch. A line opens to the instructions, with **Edit…**, **Show in Finder** and **Remove…**. **Add** offers **New Skill…**, **Paste from Clipboard** and **Add from Folder…**: a folder with a `SKILL.md` is copied in (asking before it replaces one), and any other folder is searched. The menu beside **Add** has **Show Skills Folder in Finder** and **Copy Path**.

## Privacy

- The app makes no network request for a skill.
- A metrics row never names a skill: `tool_runs` has `use_skill`, `save_skill` or `remove_skill` as its kind. Nothing is logged.
- In a saved chat a `use_skill` result is saved like any tool result, including the skill's full path, which names the home folder.

## In the code

`core/Sources/AppCore/Skill.swift`, `core/Sources/Persistence` (`SkillFolderStore`), `core/Sources/AgentTools` (`SkillTool.swift`, `SkillAccess.swift`), `core/Sources/AppUI` (`SkillsSettingsViewModel`) and `electron/renderer/src/surfaces/settings/skills.tsx`. Saving or removing takes an `Authorization` only the gate can make.

## Not built

A choice of skills per chat, and acting on `allowed-tools`.
