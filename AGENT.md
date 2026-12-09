# AGENT.md

Guidance for coding agents (and humans) working in this repository.

> **Status:** the first local MVP uses a shared Swift package, native Mac app, and stdio MCP helper. See README.md for local setup and current limits.

## Project overview

**Lekon** — a todo management app for macOS that works with your own AI agent
(Claude Code, Codex, Claude Desktop) through an MCP server. Capture lands in an
inbox; clarifying happens in the user's own Claude (or by hand); the Mac
answers "what do I do today".

The constraint to understand before changing anything: **the MCP tool contract
is the product, not an integration.** The user's own assistant drives Lekon
through the MCP tools, and Lekon owns the store and the tools.

Lekon also suggests clarifications by itself, under decision 0010. It calls a
model only through the user's own signed-in `claude` binary, run with no tools
and no MCP server, so the only output is one JSON proposal. Lekon validates and
stores that proposal, and nothing leaves `inbox` until the user accepts it
(decision 0005). Lekon never reads, stores, or forwards a vendor credential.

Design is settled before code. Read in this order:
[`docs/MVP.md`](docs/MVP.md) (what is in and out),
[`docs/MCP_CONTRACT.md`](docs/MCP_CONTRACT.md) (the tool surface),
[`docs/DECISIONS.md`](docs/DECISIONS.md) (why, and what not to reverse).

## Stack

Swift 6.4.2 and Xcode 27.2, Swift Package Manager, SwiftUI and AppKit, GRDB 7.11.1, official MCP Swift SDK 0.12.1, and swift-log 1.16.2 (declared for the MCP transport wrapper). The package deployment targets are macOS 14 and, for the iPhone app in `iOS/`, iOS 18. Python 3 runs the black-box MCP smoke script.

## Setup

```bash
swift package --scratch-path /tmp/lekon-build resolve
```

## Commands

The feedback loop. Run these before claiming a change works.

| Purpose | Command |
| --- | --- |
| Install | `swift package --scratch-path /tmp/lekon-build resolve` |
| Build | `swift build --scratch-path /tmp/lekon-build` |
| Test (all) | `swift test --scratch-path /tmp/lekon-build` |
| Test (single case) | `swift test --scratch-path /tmp/lekon-build --filter captureRetryUsesOriginalInputAndPreservesSource` |
| MCP subprocess check | `python3 scripts/mcp_smoke.py /tmp/lekon-build/debug/LekonMCP` |
| Agent runner tests | `swift test --scratch-path /tmp/lekon-build --filter ProposalEngine` (runs against `Tests/Fixtures/fake-agent`) |
| Agent probe, seed | `/tmp/lekon-build/debug/LekonAgentProbe seed --db /tmp/probe/db.sqlite --project "Q4 Planning" --context phone --task "call dentist about cleaning next week"` |
| Agent probe, one proposal | `/tmp/lekon-build/debug/LekonAgentProbe propose --db /tmp/probe/db.sqlite --task <id>` prints `availability`, `result_s`, `stored_s`, and the stored body |
| Agent probe, bar suggestion | `/tmp/lekon-build/debug/LekonAgentProbe suggest --db /tmp/probe/db.sqlite --draft "buy milk"` |
| Agent probe, quick capture command | `/tmp/lekon-build/debug/LekonAgentProbe command --db /tmp/probe/db.sqlite --text "buy milk tomorrow; archive Old apartment" [--apply]` prints the validated plan and whether it needs the user's OK |
| Agent probe, benchmarks | `LekonAgentProbe bench --runs 10` (warm and cold, interleaved) and `LekonAgentProbe bench --backlog 10 --max-workers 3` (each uses a fresh temp database unless `--db` is given). Add `--linger <s>` to print the pool snapshot each second before stop. |
| Agent probe, arguments | `/tmp/lekon-build/debug/LekonAgentProbe arguments --agent codex --dir <d> [--model <id>]` prints the agent's command line after writing its schema and model catalog beside `<d>` |
| Codex tool check | `python3 scripts/codex_tool_check.py /tmp/lekon-build/debug/LekonAgentProbe [--model <id>]` runs the installed `codex` with Lekon's arguments against a local recording server, with no OpenAI call, and fails if the request carries any tool or any input beyond the system prompt and the item. Rerun after a Codex update or an argument change |
| Lint and format | No formatter or linter is configured. Match surrounding Swift. |
| Type check | Included in `swift build --scratch-path /tmp/lekon-build` |
| Run locally | `./scripts/build-app.sh` then `open build/Lekon.app` |
| iPhone app build | `xcodebuild -project iOS/LekonPhone.xcodeproj -scheme LekonPhone -destination 'generic/platform=iOS Simulator' -derivedDataPath /tmp/lekon-ios-dd CODE_SIGNING_ALLOWED=NO build` (see `iOS/README.md`) |
| iPhone tests on a simulator | `iOS/scripts/test-on-simulator.sh <udid>` runs LekonCoreTests and LekonMobileTests on iOS |
| iPhone screenshots | `iOS/scripts/screenshots.sh <udid> [dir]` captures every screen, light and dark, headless with demo data |
| MCP bundle launcher check | `python3 scripts/mcpb_smoke.py /tmp/lekon-build/debug/LekonMCP` (add `--bundle <file>` to test a packed bundle) |
| Release rehearsal | `./scripts/release.sh --dry-run` (release build, ad hoc signing unless `LEKON_RELEASE_SIGNER` is set, disk image, verification; no Sparkle signature or upload). See `docs/RELEASING.md`. |
| Install alpha | `./scripts/install-alpha.sh` (release build to `/Applications/(alpha) Lekon.app`; `NO_LAUNCH=1` skips relaunch) |
| E2E up | `bash e2e/harness.sh up --force` (launches through `open -g`, so the app is never activated; prints `READY ... SOCK=<path>`; set `LEKON_DATABASE_PATH` to pick the database, default is a temp file) |
| E2E run | `node ~/.claude/plugins/cache/macos-e2e-kit/macos-e2e-kit/0.2.0/node/runner.mjs --dir Tests/e2e --sock <SOCK>` (the runner defaults to lowercase `tests/e2e`; add `--filter <name>` for one file) |
| E2E down | `bash e2e/harness.sh down` |
| Sync e2e (two Macs) | `bash e2e/sync-two-macs.sh` (local Supabase stack; two isolated instances launched with `open -g` sync a capture, a completion and an Undo) |
| Local review | `/local-review [claude\|codex]` in Claude Code (`$local-review` in Codex) before `gh pr create`, where the maintainer's private gate is installed; see "Review gate" below |

E2E tests must never send key events or `type` to the main window. The kit's `AXPerform.keyWindow()` calls `NSApp.activate(ignoringOtherApps: true)` when no window is key, which brings the test app to the front and takes the user's focus. Only the capture bar, a panel that takes key focus, may be typed into. Drive everything else with `perform` and the debug ops `lekon.navigate {destination}`, `lekon.clarify.set {field, value}`, `lekon.capture.show`, `lekon.task.find {title}`, `lekon.inbox.titles`, `lekon.glance.toggle` (opens or closes the Glance panel without a click on the notch), `lekon.droplet.drag {phase, x, y}` (a press, move or release on the droplet at a point on its display, top-left origin, without moving the pointer) and `lekon.settings.show` (opens Settings without activating the app). `LEKON_E2E_BRIDGE` (anything but empty or `0`) links the bridge and is refused for release builds.

An e2e instance (`E2E_INSTANCE` with an isolated `LEKON_DATABASE_PATH`) keeps its settings in the `app.lekon.mac.e2e.<instance>` defaults suite and its agent working folder in `agent-e2e-<instance>`. Known limitation: SwiftUI's split-view position autosave and the frames of windows created after launch (Settings, the capture bar) still use the standard defaults domain, because SwiftUI gives no supported switch for them.

Prefer the narrowest command while iterating (single test), then run the full
suite before handing work back.

## Repository layout

- `Sources/LekonSync` is sync without the network (`docs/design/sync.md`, phase 2): `SyncMerge` (last writer wins per field group), `SyncApply` (applying a pull and the reference and label rules, pure), and `SyncReplica`, which reads dirty rows, acknowledges pushes, stages pull pages and applies them to a `LekonStore` through the store's `@_spi(Sync)` entry points. It builds for iOS. `Tests/Fixtures/sync-vectors/` holds the language-neutral JSON vectors (spec in its `README.md`) that the SQL and Windows implementations must also pass; `Tests/LekonSyncTests` runs them, plus randomized three-device convergence tests through an in-memory fake server.
- `Sources/LekonSyncEngine` is the sync loop's network side (`docs/design/sync.md`, phase 5), building for iOS: `SupabaseSyncService` (`sync_push`, `sync_pull`, `devices`, `entitlements` over PostgREST), `SyncBatches` (splits a push by encoded bytes and counts), and `SyncEngine` (one pass: push with hold-back of refused rows, staged pull, apply, backoff, the recovery for an apply that keeps failing). The app's side is `SyncController.swift` (when passes run, first sign-in's question, Suggestions on one Mac) and `SyncStatusView.swift`. First sign-in's local part is `SyncReplica.adopt` in `LekonSync`.
- `Sources/LekonAccount` is the sync account (`docs/design/sync.md`, phase 4), with no dependency and building for iOS: `AccountConfiguration` (the Supabase project from `Info.plist`, or in a debug build `LEKON_SUPABASE_URL` and `LEKON_SUPABASE_ANON_KEY`; none means local-only), `AuthClient` (Supabase Auth over `URLSession`), `AccountSession` (the state, sign-up behind the privacy notice and the CAPTCHA token, one refresh at a time, a new password behind `OwnerCheck`, sign-out), `KeychainSessionStore`, and `Turnstile` (the page address and the rules for its messages). The app's side is `Account.swift`, `AccountSettingsView.swift` (Settings → Account) and `TurnstileSheet.swift` (the web view). Sign-out's keep and remove paths are `SyncReplica.detach()` and `removeLocalData()`.
- `Sources/LekonCore` owns domain types, date parsing, SQLite schema, transactions, and the typed `LekonStore` facade. `QuickCommand.swift` holds the quick capture plan (`CommandPlan`), which steps need the user's OK, and `LekonStore.apply` and `undo`.
- `Sources/LekonMCP` adapts the thirteen tools and two resources to the official stdio SDK.
- `Sources/LekonApp` owns native navigation, forms, refresh, global capture, the Today chip (a notch extension or a floating panel), the quick capture routing (`QuickCapture.swift`: to the agent or to Inbox as typed, with its result, Undo, and Run or Cancel shown in the chosen indicator: the notch, or the droplet, whose bead turns the sun while the agent works; the floating chip shows none), and the Glance panel (`GlancePanel.swift`), which a click on the notch's sun slides in from the right edge of the notch's screen. `Feedback.swift` and `FeedbackView.swift` file feedback as a GitHub issue through the user's own `gh`; the toolbar button shows only while `gh auth status` reports a signed-in account, and a screenshot goes into a secret gist on that account.
- `Sources/LekonAgent` runs the user's agent binary. `AgentBinary` finds the binary and checks its version. `AgentManifest.json` holds the CLI flags, the model alias, the minimum version, the system prompt, and the worker-pool limits. `ProposalRequest` builds the prompt and the JSON schema. `ChildProcess` spawns each agent in its own process group with an allowlisted environment. `AgentSession` drives one agent process for one request; its `AgentWire` is `claude -p` stream-json for Claude Code or `codex exec --json` for Codex, which runs with `--ignore-user-config` so no MCP server from the user's Codex config starts. `ProposalEngine` owns the worker pool, the queue, the reserved quick-capture worker, and the write through `LekonStore.saveProposal`. `CommandRequest` is the quick capture command (decision 0011): its prompt, its closed plan schema, and the validator that turns the agent's answer into a `CommandPlan`; `ProposalEngine.command(text:)` runs it in a one-shot session, like the morning picks.
- Codex has no single switch for "no tools". Its tools come from feature flags and from the model catalog's `tool_mode`, and `--disable` alone still leaves code-mode `exec`, `request_user_input`, and the multi-agent `collaboration` tools. So the Codex backend also passes `tools.experimental_request_user_input.enabled=false` and its own one-entry catalog through `model_catalog_json`, built from `model_catalog_entry` in the manifest for the chosen model. Check with `scripts/codex_tool_check.py`.
- `Sources/LekonAgentProbe` is a command-line probe that runs the engine end to end against a temporary database.
- `Tests/LekonCoreTests` verifies domain behavior through the public facade.
- `Tests/LekonAgentTests` verifies the engine against the fake agent.
- `Tests/Fixtures/fake-agent` is a Python stand-in for `claude` that replays stream-json, and for `codex exec --json` when its first argument is `exec`. `FAKE_AGENT_SCENARIO` picks the behavior, such as `ok`, `slow`, `not_signed_in`, `oauth_expired`, `rate_limited`, or `crash`. The script's docstring lists its other variables. Set `LEKON_AGENT_BINARY` to its path to use it in place of `claude`.
- `scripts/build-app.sh` assembles the development app with its bundled helper. `CONFIGURATION` and `APP_PATH` override the debug build and `build/Lekon.app` output.
- `scripts/install-alpha.sh` builds a release bundle, renames it `(alpha) Lekon`, installs it to `/Applications`, and relaunches it.
- `Resources/AppIcon.svg` is the app icon source. `scripts/make-icon.sh` renders it to `Resources/AppIcon.icns` with `resvg`; the `.icns` is committed, so builds do not need `resvg`. `scripts/build-app.sh` copies it into the bundle.
- `scripts/release.sh` builds a release: the disk image, distribution signing through the maintainer's private `LEKON_RELEASE_SIGNER` (kept out of this repository), the Sparkle signature, and with `--publish` the GitHub release on `psycoder-sup/Lekon` and the update feed on its `appcast` branch. `scripts/appcast.py` maintains the feed. `VERSION` holds the version.
- `scripts/mcp_smoke.py` verifies the actual helper through JSON-RPC subprocesses.
- `mcpb/` is the MCP bundle for Claude Desktop: `manifest.json` and the launcher `server/lekon-mcp`, which finds the installed app (bundle id `app.lekon.mac`) and execs its helper. The bundle never holds a copy of the helper, and the launcher must write nothing to stdout. `scripts/build-mcpb.sh` packs it with the pinned `@anthropic-ai/mcpb` CLI; `scripts/mcpb_smoke.py` tests the launcher. Only `scripts/release.sh` puts it in the app (`Contents/Resources/Lekon.mcpb`), where `ClaudeDesktopExtension` in `Sources/LekonApp/AssistantConnection.swift` opens it in Claude Desktop. The app never writes Claude Desktop's configuration or extension folders.
- `docs` contains the agreed scope, contract, and decisions.
- `.claude/settings.json` and `.codex/hooks.json` wire the maintainer's review-gate hooks. The scripts live in `.agents/`, which is gitignored and not part of this repository; without it the hooks do nothing.

## Conventions

- **Match the surrounding code.** Naming, comment density, error handling, and
  idiom come from the neighbouring file, not from personal preference.
- **No new dependencies without a reason** stated in the commit message.
- The app and MCP adapter import public core types. Keep GRDB details inside LekonCore.
- Every mutation owns one SQLite transaction. Read current fields inside that transaction before applying a patch.
- Nullable patches distinguish unchanged, set, and clear. Dates and validation belong in the core.
- MCP wire keys use snake_case. stdout carries protocol only. Send diagnostics to stderr.
- Tests use Swift Testing and temporary databases. Cover observable behavior, rollback, and shared-process boundaries when changing domain rules.

## Git workflow

- Default branch: `main`. Never commit directly to it; branch first.
- Branches created by agents use the `claude/<short-slug>` prefix.
- Commits are small and self-describing; one logical change per commit.
- Commit messages end with the attribution line required by the session
  (e.g. `Co-Authored-By: Claude Opus 5 <noreply@anthropic.com>`).
- Commit or push **only when asked**.

### Review gate

The gate is the maintainer's private tooling in `.agents/` (gitignored); contributors without it skip this step, and the hooks below do nothing. With it, before `gh pr create`, commit, then run the `local-review` skill. It starts a code
review and a security review in fresh reviewer sessions (Claude or Codex) under
`REVIEW.md`, and writes `.local-code-review-status.csv` (gitignored) for the reviewed
commit. A `PreToolUse` hook in `.claude/settings.json` and `.codex/hooks.json` denies
`gh pr create` until that file says both reviews of `HEAD` passed, or the user accepted
the open findings. A commit after the review makes the status stale, so review again or
open the PR right away. A second hook denies a PR body that skips a heading of
`.github/pull_request_template.md`.

### Worktrees

Agent sessions often run in a git worktree under `.claude/worktrees/<name>/`.
Inside one:

- Run every command from the worktree directory. Do **not** `cd` to the main
  checkout.
- The stash stack is **shared** with the main checkout and every other worktree,
  and other sessions may push or pop it concurrently. Never use bare
  `git stash` / `git stash pop`. Set work aside with a temporary WIP commit; if
  you must stash, use `git stash push -u -m "<unique-tag>"`, capture the SHA from
  `git stash list --format='%H %gs'`, restore with `git stash apply <sha>`, and
  drop the entry afterwards.
- A worktree's commits live on its own branch. They are not in the main
  checkout until that branch is merged.

## Gotchas

- Both executables use `StoreLocation.defaultDatabaseURL`. `LEKON_DATABASE_PATH` overrides it for isolated development and smoke tests. Otherwise the folder comes from `LekonDataFolder` in the `Info.plist` of the bundle the executable runs in (`EnclosingBundle`), which only `scripts/release.sh` sets. The helper is a bare executable, so never use `Bundle.main` to learn about the app around it.
- Sparkle is linked into every build, but `Updates` starts it only when `Info.plist` has an https `SUFeedURL` and a real `SUPublicEDKey`. Only `scripts/release.sh` writes those. `scripts/build-app.sh` must keep copying `Sparkle.framework` into `Contents/Frameworks`, or the app fails to launch.
- SwiftPM downloads Sparkle as a binary artifact. That first download can stop on a keychain prompt for `github.com`; `swift package --scratch-path /tmp/lekon-build --disable-keychain resolve` avoids it.
- SwiftPM requires network access on first resolve. Use `/tmp/lekon-build` consistently to share dependency and build artifacts.
- MCP SDK 0.11.0 fails the Swift 6.4 region-isolation check. The official 0.12.1 pin fixes the upstream continuation flags without a language-mode downgrade.
- MCP SDK 0.12.1 decodes client `capabilities.experimental` as `[String: String]`, so object values (Codex sends one) fail `initialize`. `ExperimentalCapabilityStrippingTransport` drops that field before decoding; delete it once the SDK models nested experimental values (swift-sdk#287, PR #276).
- `LEKON_AGENT_BINARY` overrides the agent binary lookup. A missing override reports `notInstalled` and never falls back to `claude` on `PATH`.
- The probe refuses the real database through `DatabaseIsolation.refusesRealDatabase`, which also catches a hard link or a case variant of its path, even before the real store exists. Always pass a temporary `--db`. The probe rejects negative and non-finite numeric options before it starts.
- `signed_out_patterns` in `AgentManifest.json` lists whole phrases that mean the CLI has no valid login, such as `OAuth session expired`. An error result with `api_error_status` 401, or a phrase in its `result`, its `errors`, or startup stderr, reports `notSignedIn` and requeues the task. A rate-limit rejection is checked first. Keep the phrases auth-specific, because a match stops Suggestions for every task.
- `claude -p` in stream-json mode emits `system/init` only after the first user message, and an idle process ignores SIGINT for over a second. The session escalates every stop to SIGKILL after one second.
- The agent's environment is built from an allowlist (`HOME`, `USER`, `LOGNAME`, `SHELL`, `TMPDIR`, `LANG`, `LC_*`, and a `PATH` Lekon builds). `CLAUDE_CODE_OAUTH_TOKEN`, `ANTHROPIC_*`, and `AWS_*` never reach it, so `claude` signs in only through its own login. The probe also forwards `FAKE_AGENT_*` variables so live lanes can drive the fake agent.
- A session ends when its process exits, not when its pipes close. Every signal goes to the agent's process group, so helpers it forks die with it.
- `LekonAgent` reads `AgentManifest.json` from its SwiftPM resource bundle, `Lekon_LekonAgent.bundle`. An app bundle that links `LekonAgent` must copy that bundle.
- Do not log to helper stdout or silently truncate search, review, or list results.
- A store refuses a database whose `grdb_migrations` lists an identifier this build does not register (`NewerSchemaError`), at open and again inside every write transaction, because a helper can outlive an app update. The MCP helper still connects and answers every call with that message. Never rename or remove a shipped migration identifier.
- Migration `v5` adds sync bookkeeping (`docs/design/sync.md`, phase 1): triggers on `tasks`, `projects`, `contexts`, `task_contexts` and `commitments` stamp each changed field group in `sync_clocks` through the SQL function `lekon_hlc`, which `LekonStore` registers on every connection. Any other connection that writes those tables, a test harness included, must register it too (`SyncBookkeeping.clockFunction`), or the write fails with "no such function". Write through the difference, never delete and reinsert rows, or every clock churns. Migration `v6` makes the update triggers compare exactly (`COLLATE BINARY`), so a case-only rename of a `NOCASE` column is stamped too, and adds `sync_tombstones`, the last columns of projects and contexts a pulled tombstone removed. Never edit `v5`'s trigger SQL (`triggersAsShippedInV5`); fix triggers in a new migration. Every pulled row goes through `SyncValidation` before it is staged; table and column names in sync SQL come only from `SyncTable`.
- No build from source has a sync server: the project URL and publishable key are never committed, and only official releases get them. A debug build can point at the local stack with `LEKON_SUPABASE_URL=http://127.0.0.1:54421` and `LEKON_SUPABASE_ANON_KEY` (from `supabase status`); with a loopback URL it skips the Turnstile check, which the local stack does not ask for. Unconfigured or signed out, the app makes no network call for sync. `LEKON_ACCOUNT_SCREENSHOTS=<dir> swift test --scratch-path /tmp/lekon-build --filter AccountScreenshots` renders every Account and sync state offscreen, light and dark, without showing a window. With the same two variables (and `LEKON_DB_CONTAINER=supabase_db_lekon` for the entitlement test), `swift test --filter LocalStackSyncTests` runs the sync engine against the local stack. A debug build may set `LEKON_SYNC_POLL_SECONDS` (at least 5). A debug e2e instance keeps its sync session in memory, never in the login keychain. Settings → Account → Sync this Mac is the `syncEnabled` preference (`UserDefaults.syncEnabled`, absent means on); off, `SyncController` starts nothing and calls nothing while the session and the file's account stay (`docs/design/sync.md`, "Turning sync off"). The e2e op `lekon.sync.setEnabled {on}` sets it.
- `build/Lekon.app` is a development bundle. The build script signs ad hoc; distribution signing is the maintainer's private step (see `docs/RELEASING.md`).

## Things to get right

- Report outcomes faithfully. If a test fails, say so and paste the output; if a
  step was skipped, say which and why.
- Finish the whole task or state plainly what was left out.
- Don't widen scope beyond what was asked.
