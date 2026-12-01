# Tauri vs Swift Lekon: findings

Goal: decide whether a Tauri v2 Lekon (Rust backend, web UI) could replace the Swift app so Lekon
runs on Mac and Windows. Measured on 2026-12-01 on an M2 Max running macOS 26.6, with one 1920×1080
external display and **no built-in notched screen**. The Swift side is the 0.1.6 release build, run
as a copy with its own bundle id and a scratch database. Both apps were loaded with the same 12 sample tasks.

## Screenshots

![Main window, Swift (left, following system dark mode) and Tauri (right)](docs/main-swift-vs-tauri.png)

![Notch collapsed (top) and expanded (bottom), Swift left and Tauri right](docs/notch-swift-vs-tauri.png)

## Numbers

| | Swift 0.1.6 | Tauri prototype | How |
|---|---|---|---|
| .app size | 24.3 MB | 4.4 MB | `du -sk`. Swift includes the 11 MB MCP helper and 2.6 MB Sparkle. Its app binary alone is 10 MB |
| Launch to first window, warm | 357–387 ms (median 381) | 242–257 ms (median 248) | `probe launch`, 5 runs each |
| Launch to content painted | about the same as the window | 286–349 ms | Tauri's window shows ivory before the page paints |
| First launch after a build (disk-cold) | 1361 ms | 818 ms | one run each, so this is noise-prone |
| Idle memory after 20 s | 41 MB, 1 process | 76 MB, 5 processes | `footprint` phys_footprint: app 24 + WebKit GPU 12 + Networking 6 + 2× WebContent 18 and 15 |
| Idle CPU over 30 s | 20 ms, 3 wakeups/s | 110 ms, 36 wakeups/s | `ps time`, `top idlew`. Tauri's cost is the 60 Hz pointer poll |
| Notch expand/collapse on hover | 19–23 distinct frames over 350–450 ms, steady 17 ms frames, one 50 ms gap in the spring's settle | 22–25 distinct frames over 350–450 ms, steady 17 ms frames, 0–2 gaps of 33 ms | 60 fps screen recording, `ffmpeg mpdecimate`, 6 animations each (`bench/hover_record.sh`) |

What limits each number:

- **Launch**: Swift opens its GRDB pool, runs migrations, starts Sparkle and builds a
  NavigationSplitView before its first window. Tauri shows an empty window first and paints about
  40–100 ms later. Both are under 0.4 s, so you won't feel the difference.
- **Memory**: WebKit's process model. Each webview gets its own WebContent process (two windows means
  two), plus shared GPU and Networking processes. That floor stays at about 50 MB whatever the
  app does.
- **Animation**: both run at the display's 60 Hz. Swift's 50 ms gap is the spring's slow settle
  dropping under the change threshold, not jank. The rare 133–150 ms gaps in both recordings are
  frames the recorder itself dropped. Reading: **no visible difference in smoothness**. An earlier
  run where Swift looked choppier used an accessibility-press trigger while a system overlay was up.
  It was discarded.

## Notch: how close Tauri gets

| Native behaviour | Tauri alone (`LEKON_PURE_TAURI=1`) | Tauri + ~40 lines of `objc2-app-kit` (default) |
|---|---|---|
| Sits in the menu bar, above it | **No.** Window layer 5, and macOS pushes it to y=30 below the menu bar | Yes. Layer 27, same as Swift (menu bar is 24) |
| Hardware notch width and height | No API. Falls back to 180 pt × menu bar height from `work_area` | Yes, via `safeAreaInsets` and `auxiliaryTopLeft/RightArea`. **Not verified**: this Mac has no notched screen |
| On every Space, over full-screen apps | `visible_on_all_workspaces` covers Spaces | Yes, same collection behaviour as Swift |
| Hover while Lekon is in the background | WKWebView gets no hover events when its app is inactive | Polled from Rust every 16 ms. Works, but costs the idle wakeups above |
| Clicks pass through outside the shape | `set_ignore_cursor_events`, toggled by the poll | Same |
| Clicking it never steals focus (non-activating panel) | No. Tauri windows are normal NSWindows | **No. Observed**: clicking a checkbox in the notch made Lekon Tauri the frontmost app. Fixing it needs the community `tauri-nspanel` plugin or swapping the window class |
| Follows display changes | Re-placed when the monitor list changes, checked every 2 s | Same. Picks the notched screen, else the main one. Display picker not built. **Not verified**: only one display here |
| Keeps drawing when covered | No. WebKit stops painting a fully covered window | Same. AppKit keeps drawing |

Bottom line: the look and the animation carry over. Everything that makes it feel *native* (above
the menu bar, real notch size, no focus stealing, free hover) needs AppKit code. Tauri makes that
code possible, but you write it per platform.

## What feels better, what feels worse

Better:
- Tiny bundle. Fast enough start. One UI codebase that also runs on Windows.
- Styling is quick: the ivory palette, the flared notch shape and the spring curve are a few lines of CSS.
- The notch animation is as smooth as the SwiftUI one.

Worse:
- About twice the memory, spread across 5 processes in Activity Monitor.
- Constant idle wakeups from the hover poll. It could slow down far from the notch, but it can't be event-driven the way Swift's global monitor is.
- Not native in the small ways: no SF Symbols (unicode and SVG stand-ins), a sidebar with no vibrancy, imitation sheets, dark mode not done, a web text-input feel, and no free accessibility labels.
- Clicking the notch activates the app and takes focus from whatever you were typing in.
- A web view can show a blank window for a moment when uncovered.

## Mac vs Windows: what carries over

Carries over unchanged: the Rust store (`rusqlite` bundled), the Today logic, all of `ui/`, the IPC
commands, and the notch page itself.

Needs Windows-specific work:
- **Notch replacement.** Windows has no notch or menu bar. The pure-Tauri path (always on top, top
  centre, pointer poll, click-through) should mostly work as a top-centre pill. A tray icon with a
  flyout (Tauri's `tray-icon` feature) is the more Windows-like home for it. Transparent windows on
  WebView2 have known edge cases. Not tested: no Windows machine here.
- **Signing and updates.** Mac still needs Developer ID signing and notarization (Tauri supports it).
  Windows needs an Authenticode certificate (or Azure Trusted Signing) and has to build SmartScreen
  reputation. Sparkle is replaced by `tauri-plugin-updater` with its own signing key.
- **Agents.** The Swift app runs `claude -p --input-format stream-json … --tools "" --setting-sources ""`
  and `codex exec --json --ephemeral --ignore-user-config --sandbox read-only` as child processes
  (`AgentManifest.json`, `AgentSession.swift`). `std::process::Command` runs these on both platforms.
  Finding the binaries differs: login-shell PATH on Mac, `%APPDATA%\npm` and `where.exe` on Windows.
- **The real port.** This prototype skips most of the app. `LekonStore` (530 lines of rules:
  clarify, merge, duplicates, schema guard), the MCP helper, the proposal engine and Glance would all
  need rewriting in Rust (the MCP side with a crate like `rmcp`). That rewrite is most of the cost of going cross-platform, not the UI.

## Recommendation

**No-go for replacing the Swift app on Mac. Conditional go for a Windows edition.**

On Mac, Tauri gets close enough to look right but feels a little less native and uses more memory
and idle CPU. You'd also keep writing AppKit code for the notch anyway. You'd trade a native app you
already have for a worse version of it.

What would change my mind:
1. You need Windows users soon and can't afford two UIs. Then a Tauri app that is Windows-first
   (tray plus a top pill), with the Swift app staying on Mac and both sharing the SQLite schema and
   MCP contract, is the cheaper path. This prototype's store and UI are a fair starting point for it.
2. `tauri-nspanel` makes the notch non-activating and a notched MacBook confirms the size and
   placement. That clears the two biggest Mac gaps. It doesn't change memory or idle wakeups.
3. Idle memory of about 75 MB is acceptable to you. It's the WebKit floor and won't come down much.

## Caveats

- Mid-run, a macOS screen-recording prompt for Orca put a dimmed overlay on screen. While it was up,
  Swift's event-driven hover didn't fire (Tauri's poll still did) and synthetic clicks reached
  neither app. All numbers above were rerun after it cleared. A click in the Tauri notch then
  completed a task (checked in its database).
- The main-window flows (⌘N capture, edit, commit to Today, complete, new project) were verified
  through the real UI code with `LEKON_TAURI_SELFTEST=1`: 7/7 pass.
- The hardware-notch path and multiple displays could not be tested on this machine.
- One machine and small samples (5 launches, 3 to 6 animations each).

Rerun everything: `bench/measure.sh <scratch dir> 5` and `bench/hover_record.sh <probe> <out.mov>`.
The scratch dir holds the `probe` build, a copy of `Lekon.app` and `sdata/` seeded by `bench/seed_swift_db.py`.
