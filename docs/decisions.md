# Decisions

Why LocalAgent is built the way it is. Code comments cite these by number, so the numbers never change. Superseded records are left out.

To change a decision, edit its entry in the same pull request as the code and say what replaced it. A new one takes the next number.

## 0001 The core is native Swift

LocalAgent uses MLX's Swift library to run inference in the app without a separate model server.

## 0002 MLX is the only engine

One engine keeps chat templates, tool calls and metrics consistent. LocalAgent does not support GGUF or connections to other model servers.

## 0004 The app parses Markdown itself

Model output is untrusted, so the parser loads nothing. It covers what models write, not all of CommonMark. An image becomes a link. Only `http`, `https` and `mailto` links can be opened, and the app asks first.

## 0006 The app can implement a model architecture itself

When `mlx-swift-lm` lacks a model architecture, a port must match a published reference on both small test fixtures and the released model. Credit the original source.

## 0007 An HTML block has a native text view

The **Text** view of an HTML block reads its structure into the same blocks as Markdown and draws them without a web view. It skips scripts, styles and anything it cannot draw, and loads nothing. Large blocks are shown as code until they finish arriving.

## 0008 HTML pages run in a web view with no network

The native HTML viewer isolates model-generated pages from the app and blocks networking. Changes to the viewer must pass `NoNetworkTests.aPageReachesNothing`.

## 0009 MCP servers are local programs only

LocalAgent starts [MCP servers](spec/mcp.md) as local programs. Servers can use the network. Every tool call goes through the permission gate regardless of how the server describes it.

## 0011 Image and video models run in the app

Generated images and videos follow the chat's storage mode. Creating media requires no folder permission. The user chooses whether to export a file.

## 0012 The interface is React and shadcn/ui

React draws the Swift view models using components included in the repository. Desktop pages load no remote assets.

## 0017 Several chats answer at once

Chats share GPU time so one long answer need not block another. Image and video generation run alone.

## 0018 There is one app

The bundle identifier and data folder stay stable across upgrades to preserve existing chats, settings, servers and skills.

## 0019 Merges number the releases

Development builds count changes in merge order, so parallel branches never compete for a number. Public snapshots include the version and changelog and build without Git history.

## 0021 A trace is one click and raw

**Copy Trace (Unredacted)** puts a saved chat's whole run on the clipboard, including thinking, tool calls and results. Nothing is masked, because a partial record cannot be assessed. The app sends it nowhere. Zero retention chats have no trace.

## 0022 The screenshot organizer is a fixed procedure

It is not an agent. The model sees one screenshot, answers one question and has no tools. The only thing done with the answer is to move that file, without replacing anything. Turning the task on is its permission. macOS runs it through a launch agent and the bundled command-line tool, so it works while the app is closed. Its runs are saved in the app's data folder, and there is no log.

## 0023 Scheduling grants nothing

A scheduled task starts a saved chat and has no permission setting of its own. For agents, folder grants cover built-in writes, edits and commands. MCP tool grants apply independently across folders. Saving or removing skills always asks. Tasks run only while the app is open so a person can answer any prompt in the chat.

## 0025 Remote Control is optional and private

The app stays offline unless the user turns on Remote Control. A separate process then serves one paired iPhone through Tailscale Serve, from a listener on loopback. It needs the owner's Tailscale login and a separate pairing, and never shows zero retention chats. There is no public endpoint or hosted service. The phone site is a separate build, so its networking stays out of the desktop renderer.

## 0027 The source is public

LocalAgent ships as source under Apache-2.0 with [third-party notices](../THIRD_PARTY_NOTICES.md). Builds are signed locally for the Mac that built them. Users download models under their own licenses.
