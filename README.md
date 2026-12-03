# Lekon

Lekon is a native macOS todo app that works with your own AI agent. Capture scraps from any app with a global shortcut or by asking your agent, clarify them into actions, and use Today to choose what to do. Lekon has no AI of its own and needs no extra AI subscription or API key: it works with the agent you already use, such as Claude Code or Codex on your Mac, or Claude Desktop through the Lekon MCP connector. Your data stays on your Mac in a local SQLite database, with no account and no sync. A bundled stdio MCP server lets your agent, or any other MCP client, capture, clarify and review your tasks.

Lekon needs a Mac with Apple silicon and macOS 14 or later.

## Install

Download [Lekon.dmg](https://github.com/psycoder-sup/Lekon/releases/latest/download/Lekon.dmg), the latest release (every version is on the [releases page](https://github.com/psycoder-sup/Lekon/releases)), and drag Lekon onto Applications. The released app is signed, approved by Apple, and updates itself through **Lekon > Check for Updates…**. [docs/INSTALL.md](docs/INSTALL.md) covers the first launch, connecting your assistant, and uninstalling.

## Build from source

Use Xcode 27.2 with Swift 6.4.2 on macOS 14 or later. The package pins GRDB 7.11.1, the official MCP Swift SDK 0.12.1 and Sparkle; SwiftPM fetches them. The SDK pin includes its Swift 6.4 concurrency fix.

```sh
git clone https://github.com/psycoder-sup/Lekon.git
cd Lekon
swift package --scratch-path /tmp/lekon-build resolve
./scripts/build-app.sh
open build/Lekon.app
```

The development bundle contains `Contents/MacOS/LekonApp` and `Contents/Helpers/LekonMCP`. The script ad-hoc signs the completed bundle for local development and verifies its signature, so it needs no Apple developer account. A development build uses bundle id `app.lekon.mac.dev`, never checks for updates, and keeps its data apart from the released app (see [Keep development data separate](#keep-development-data-separate)).

To keep a release build in daily use, run `./scripts/install-alpha.sh`. It installs `/Applications/(alpha) Lekon.app` (bundle id `app.lekon.mac.alpha`), quits and relaunches only that copy, and prints the helper path to register with your MCP client: `/Applications/(alpha) Lekon.app/Contents/Helpers/LekonMCP`. Set `NO_LAUNCH=1` to skip the relaunch. The alpha app uses the same database as the development build.

## The released app and the MCP bundle

Claude Desktop connects through **Settings > Assistant > Connect to Claude Desktop**, which opens the MCP bundle (`Lekon.mcpb`) the released app carries; each release also publishes it as `Lekon-<version>.mcpb`. The bundle holds a launcher (`mcpb/server/lekon-mcp`) that starts the installed app's helper, not a copy of the helper. `scripts/build-mcpb.sh` builds it and `python3 scripts/mcpb_smoke.py /tmp/lekon-build/debug/LekonMCP` tests the launcher. It uses bundle id `app.lekon.mac` and its own database.

Releases are built with `scripts/release.sh`, and `scripts/release.sh --dry-run` rehearses one on any Mac. Distribution signing is the maintainer's private step and is not in this repository. [docs/RELEASING.md](docs/RELEASING.md) has the details.

## Use the app

Press **Command-Shift-L** to open the capture bar from any app; press it again or Escape to dismiss. **File > Capture** opens the same bar, and the toolbar Capture button opens a form with notes. With Suggestions off, Return saves the text to Inbox. With Suggestions on, Return hands the text to your agent, which answers with Lekon operations: it can add one or several tasks with their project, bucket and dates, or complete, move, reschedule or rename tasks and projects. The bar closes at once. The notch opens briefly on what you typed, then folds back while its sun turns as the agent works, and opens again for a few seconds with a one-line result, Undo and a Done button; hovering the notch brings the result and its Undo back for a few minutes. Archiving a project, dropping a task, or changing more than three existing tasks waits for **Run** in the notch. **Option-Return** always saves the text to Inbox as typed, and so does any agent failure or timeout, which the notch reports. Select an inbox item and choose its disposition in the manual clarify form. Create contexts and projects from their sidebar sections.

Today shows due work in Must, your explicit intentions in Committed, and other next actions in Available. Committing never changes the task's status. A committed next action left unfinished at local midnight carries over to the next day's Today on its own, marked "Carried since" with the day it was first committed; a task you took off Today stays off. The morning window lists what was carried over. Context selection filters Available. The app refreshes while active, on activation, and after local writes.

## Suggestions

Suggestions are off until you turn them on in **Lekon > Settings** (Command-comma). You choose the agent, and the pane shows the program it found, its version, and whether it is ready. **Test** runs one sample item and shows the proposed title and the time it took. **Max inbox workers** (1 to 5, default 3) caps how many agent processes work through the inbox at once. Each worker is one process, and more workers use your plan's limits faster. Each agent has a **Model** picker. **Default** runs Haiku on Claude Code and GPT-6-Luna on Codex.

When Suggestions are on, Lekon runs the `claude` or `codex` program you already installed and signed in to. For each item it sends Anthropic (Claude Code) or OpenAI (Codex) the item's title and notes, your project titles with each project's three newest task titles, your context labels, and the current date, time, and time zone, under your own plan. Anthropic's terms apply. **Test** sends a sample item with the same project and context data. Lekon asks you to confirm this once for each agent before you first turn it on. The agent gets no tools and no MCP server, and it answers with one JSON object that Lekon validates. A proposal is only a proposal: nothing leaves Inbox until you accept it.

Lekon never asks for, reads, or stores a login. If the agent is not signed in, run `claude` in Terminal and sign in. The choice, the path you pick with **Choose…**, and the worker cap live in the app's preferences. Turning Suggestions off, or quitting Lekon, stops the agent processes.

## Connect an assistant

Configure a stdio MCP client with the bundled helper's absolute path. For a checkout, the server configuration is the following, with `/path/to/Lekon` replaced by the checkout's path.

```json
{
  "mcpServers": {
    "lekon": {
      "command": "/path/to/Lekon/build/Lekon.app/Contents/Helpers/LekonMCP"
    }
  }
}
```

If you move the app, update the path. The app never edits assistant configuration automatically. **Lekon > Settings… > Assistant** shows this configuration with the running app's own helper path and copies it, and the **Lekon** menu has the same two copy actions. For Claude Code, you can register the same executable with this command.

```sh
claude mcp add --transport stdio lekon -- "$PWD/build/Lekon.app/Contents/Helpers/LekonMCP"
```

The server exposes [thirteen tools and two resources](docs/MCP_CONTRACT.md). The initializing client's name supplies capture provenance. `client_ref` deduplicates captures within that identity, including after reconnect. Reusing a key with different original capture content returns an error.

## Keep development data separate

Development and alpha builds default to `~/Library/Application Support/Lekon/lekon.sqlite`. The released app keeps its own database in `~/Library/Application Support/app.lekon.mac/lekon.sqlite`, so neither opens the other's data. To isolate a local run, set the same `LEKON_DATABASE_PATH` for the app and helper.

```sh
LEKON_DATABASE_PATH=/tmp/lekon-demo/lekon.sqlite build/Lekon.app/Contents/MacOS/LekonApp
```

Add an `env` object to the assistant server configuration to use the same isolated database.

```json
"env": { "LEKON_DATABASE_PATH": "/tmp/lekon-demo/lekon.sqlite" }
```

Independent app and helper processes use SQLite WAL, foreign keys, and transactional writes. The helper works while the app is closed. An app or helper that is older than the database refuses to write to it and says so, so update every copy together.

## Verify changes

```sh
swift test --scratch-path /tmp/lekon-build
python3 scripts/mcp_smoke.py /tmp/lekon-build/debug/LekonMCP
```

The core tests cover atomic clarification, capture retries, nullable patches, Today, commitment history, dates, literal search, paging, and independent stores. The subprocess smoke test exercises the actual MCP helper and concurrent clients. Build the app with `./scripts/build-app.sh` before a UI check.

Reviews follow [REVIEW.md](REVIEW.md). See [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request.

## Date and query rules

Due dates accept `YYYY-MM-DD`, RFC3339 timestamps with an explicit offset, `today`, `tomorrow`, and weekdays such as `next fri`. Relative phrases accept a local time such as `tomorrow 9am` or `next fri 14:30`. Weekdays always mean the next occurrence strictly after today. Date-only values remain calendar days. Timed values are instants interpreted in the user's timezone for Today. Invalid dates and nonexistent daylight-saving times return an error. Repeated daylight-saving wall times use the first occurrence.

`list` defaults to active tasks and pages in insertion order. Pass every returned `next_cursor` with the same filters until no `next_cursor` is returned. Captures after the first page are excluded. Edits can change membership during traversal. `due_before` is exclusive. Search matches literal title and notes text and returns every match.

Review reports active projects without next actions, waiting items older than 14 days, someday items unchanged for 30 days, and the last seven calendar days of commitments. Reading review does not claim that a user reviewed an item. Changing the waiting person restarts the waiting age.

Native per-write Undo remains unimplemented. You can correct a task through its edit form, but that does not fulfill the contract's individual Undo promise. No accounts, sync, remote MCP transport, recurrence, or generic undo engine are included. See [MVP scope](docs/MVP.md) and [decision records](docs/DECISIONS.md) for the product boundaries.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Lekon is released under the [MIT License](LICENSE).
