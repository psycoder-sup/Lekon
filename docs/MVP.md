# Lekon MVP — scope

> Status: the local development app and MCP tools are implemented. Native per-write Undo is pending. Distribution signing and notarization remain release work.
> Decided 2026-10-30. See [DECISIONS.md](DECISIONS.md) for the reasoning.

## What Lekon is

A todo management app for macOS that works with your own AI agent (Claude
Code, Codex, Claude Desktop) through an MCP server.

The thesis in one line: **capture from anywhere you already talk, clarify with
your own assistant, and open the Mac to one honest answer about today.**

A todo system fails for most people at the *clarify* step — turning "mom bday" into a real
next action is tedious enough that people stop, the lists go stale, and the
system loses trust. Lekon's bet is that this step belongs in a conversation.

## The MVP loop

1. **Capture** — global hotkey on the Mac, or any connected assistant. Lands in `inbox`.
2. **Clarify** — either by hand in the Mac's clarify card, or by telling your
   assistant "process my inbox". The assistant reads the inbox over MCP and writes back.
3. **Engage** — the Mac's Today view answers "what now".

## In scope

- **Mac app** (SwiftUI): quick capture, the three-band Today view, the task lists,
  a manual clarify card, projects and contexts.
- **Local store**: SQLite via GRDB, on-device source of truth.
- **stdio MCP server**: the full tool contract in [MCP_CONTRACT.md](MCP_CONTRACT.md),
  connecting to Claude Code and Claude Desktop.
- **Proposals** (`LekonAI`): when the user turns Suggestions on, Lekon runs the
  user's own `claude` or `codex` binary with no tools and stores a proposed
  clarification for each new inbox item. Nothing is filed until the user accepts.
  See [DECISIONS.md](DECISIONS.md) 0005 and 0010.
- **Quick capture commands**: with Suggestions on, text typed into the capture bar
  goes to the same agent, which answers with a plan of Lekon operations. Lekon
  validates and applies it with Undo; see [DECISIONS.md](DECISIONS.md) 0011.

- **Sync (beta)**, after the MVP: an optional account that copies the user's
  tasks to their other devices through Supabase, while the local store stays
  the working copy and Lekon works fully signed out. Settings → Account signs
  up, in and out; the sync itself arrives in later phases. Builds from source
  have no sync server and stay local-only. See [DECISIONS.md](DECISIONS.md)
  0012 and [design/sync.md](design/sync.md).

## Out of scope

| Deferred | Why |
| --- | --- |
| Remote MCP over HTTPS + OAuth | A [Claude connector](../remote-mcp/README.md) for synced list and Inbox capture is proposed in decision 0014. The full tool contract and other remote clients are outside that scope. |
| iOS app on shared data | Waits for sync (below). A local-only iPhone app is being built ahead of it under [DECISIONS.md](DECISIONS.md) 0013. |
| A `lekon` CLI | The MCP server already covers the Claude Code story. |
| Recurrence | Real, but not needed to test the thesis. Design before building. |
| Weekly review UI | The `review` MCP tool gives the same thing in chat for far less work. |

## What the MVP proves or disproves

**Is processing an inbox through your own assistant actually good enough to
keep doing?** If yes, an on-device model later is a convenience. If no, building
the model layer first would have been wasted. This is the cheap way to find out.

## Platform consequences

The app bundles and installs a stdio MCP binary, so the Mac build is
**non-sandboxed, direct download, notarized** — not Mac App Store.

## Build order

Five units, each ending in a check that must pass before the next one starts.
See [DECISIONS.md](DECISIONS.md) 0009 for why the MCP server comes before the UI.

| # | Unit | The check that ends it |
| --- | --- | --- |
| 1 | Repo scaffold. SwiftPM package layout, one failing test, a test command, CI. Fill the Commands table in `AGENT.md`. | CI green |
| 2 | Schema and migrations. The `Task`, `Project` and `Tag` types. | A task round-trips through the store |
| 3 | Engine operations: capture, clarify, update, complete, commit_today. | Unit test per engine rule, rejection paths included (`waiting_for` without `waiting_on` is refused) |
| 4 | The stdio MCP server and its eleven tools. | Claude Code connects and runs the real loop: capture, clarify, list |
| 5 | `today()` and `review()` as computed queries. | A fixture database produces the three bands and a stalled-project list |

Unit 4 is the milestone that matters. Everything before it is scaffold, and the
Mac app does not start until it passes.

Two choices unit 1 has to make:

- **MCP Swift SDK.** The official repository is
  [modelcontextprotocol/swift-sdk](https://github.com/modelcontextprotocol/swift-sdk),
  which requires Swift 6.0+. Confirm the current release tag before pinning.
- **Minimum macOS version.** Nothing in the MVP calls an on-device model
  (Suggestions run through the user's own agent binary, per 0010), so there is no
  reason to require macOS 26. Target lower.
