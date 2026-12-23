# Documentation

## Guides

- [What is saved and how to delete it](spec/privacy-and-storage.md)
- [Add a model](adding-a-model.md)
- [Add an MCP server](adding-an-mcp-server.md), including [web search](adding-an-mcp-server.md#web-search)
- [Add a skill](adding-a-skill.md)
- [Schedule a task](scheduling-a-task.md)
- [Organize screenshots](organizing-screenshots.md)
- [Set up Remote Control on an iPhone](setting-up-remote-control.md)
- [Analyze a chat's trace](analyzing-a-trace.md)

## Specification

What the app does and what must stay true. Read the file for an area before changing it, and update it in the same pull request. When the code and the spec disagree, one of them is a bug.

| Start here | |
|---|---|
| [Overview](spec/overview.md) | What the app is and is not |
| [Architecture](spec/architecture.md) | Modules, processes, building and testing |
| [Decisions](decisions.md) | Why it is built this way |

| Area | |
|---|---|
| [Interface](spec/ui.md) | Windows, composer, queue, settings, shortcuts |
| [Inference](spec/inference.md) | The MLX engine, memory, context, supported architectures |
| [Models](spec/models.md) | Finding and classifying models |
| [Agent and tools](spec/agent-tools.md) | Tools, permissions, the agent loop |
| [MCP servers](spec/mcp.md) | Tools from local servers |
| [Skills](spec/skills.md) | Saved instructions |
| [Attachments](spec/attachments.md) | Text files, PDFs and images |
| [Images](spec/image-generation.md) and [video](spec/video-generation.md) | Generated media |
| [Analytics](spec/analytics.md) | Metrics and CSV exports |
| [Traces](spec/trace-export.md) | The trace format |
| [Tasks](spec/tasks.md) | Scheduled tasks |
| [Screenshot organizer](spec/screenshot-organizer.md) | Filing screenshots with a vision model |
| [Command line](spec/command-line.md) | The `localagent` tool |
| [Remote Control](spec/remote-control.md) | One paired iPhone over Tailscale |
