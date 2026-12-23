# Remote Control

Remote Control is an optional Home Screen web app for one paired browser. It is off by default. The Mac must be awake, online and running LocalAgent, and each turn runs on the Mac even if the phone disconnects. [Set it up](../setting-up-remote-control.md) · [Decisions](../decisions.md)

## Pairing

Both devices must use the same Tailscale login and tailnet, and tagged devices are refused. The Mac needs MagicDNS, HTTPS certificates and a free TCP port 9443 for [Tailscale Serve](https://tailscale.com/docs/features/tailscale-serve), not Funnel.

**LocalAgent > Remote Control… > Enable** starts the helper and shows a private HTTPS address and a single-use eight-digit code. The code expires after ten minutes or five attempts, and opening the dialog again while unpaired replaces it.

Pairing binds the browser to the Mac's Tailscale name and account. Enter the code in the Home Screen app, which has its own storage, and not in Safari. Once paired, LocalAgent resumes Remote Control at each launch, and **Retry** restarts it after a failure.

## What the phone can do

- **Chats** lists saved chats, with title search. A chat shows text, tool status and the current permission request. A running chat can be stopped, and a reply sent once the turn has ended. The phone sends text only.
- **New chat** starts a saved Chat or Agent with an enabled model. An agent uses the Mac's default working folder and tools. A model that needs a memory confirmation must be approved on the Mac.
- **Tasks** lists usable scheduled tasks. **Run** runs the Mac's current definition once, even if the schedule is paused. Editing tasks and the screenshot organizer stay on the Mac.
- The permission gate is the same everywhere, and existing **Always Allow** grants apply to phone-started work. A command can change files outside the working folder, so read it before choosing **Allow Once** or **Deny**. The phone cannot create permanent grants, and leaving the app never answers a prompt.

There is no background push. Zero retention chats, attachment bytes, HTML pages, generated media, thinking, full tool output and traces never reach the phone.

The phone never retries a write by itself. After a dropped connection, check the chat list before repeating an action.

## Revoking access

**LocalAgent > Remote Control… > Turn Off and Forget** stops the helper and forgets the browser. It does not stop work already started or erase text already delivered. Pair again after the Mac's name or account changes, or after clearing website data or switching browsers.

## Boundaries

- A separate utility process listens on a random loopback port, and Tailscale Serve terminates HTTPS in front of it.
- The helper requires the expected host, HTTPS and the owner's Tailscale login. It serves only bundled phone assets and same-origin JSON POSTs, and never turns a request path into a file path. Responses are `no-store`. The phone site stores no conversation data in the browser and loads no third-party assets.
- The phone keeps a random bearer credential. The Mac keeps a verifier and hashes of the owner and host in `remote-pair.json`, mode 0600. Treat the credential as a key to the Mac's agents.
- A watcher in Serve's process group waits for the app's end of a pipe to close. After a crash or Force Quit it sends that group SIGTERM, then SIGKILL after one second, and leaves other Serve sessions alone.
- The main process forwards a short list of actions to `RemoteBridge`. A reply must name the last row shown, a stop the current user message and a permission decision the pending tool row. The phone has no filesystem access.
- Desktop windows stay offline ([privacy-and-storage.md](privacy-and-storage.md)).

## In the code

`electron/main/remote-*.cjs`, `electron/phone/`, `electron/Bridge/RemoteBridge.swift`.
