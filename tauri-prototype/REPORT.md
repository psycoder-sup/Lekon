# Tauri vs Swift Lekon: findings

Goal: decide whether a Tauri v2 Lekon (Rust backend, web UI) could replace the Swift app so Lekon
runs on Mac and Windows. Measured on 2026-12-01 and 2026-12-02 on an M2 Max running macOS 26.6, with
one 1920×1080 external display and **no built-in notched screen**. The Swift side is the 0.1.6
release build, run as a copy with its own bundle id and a scratch database. Both apps were loaded
with the same 12 sample tasks.

## Screenshots

![Main window, Swift (left, following system dark mode) and Tauri (right)](docs/main-swift-vs-tauri.png)

![Notch collapsed (top) and expanded (bottom), Swift left and Tauri right](docs/notch-swift-vs-tauri.png)

![Glance panel, Swift (left) and Tauri (right), same sample data](docs/glance-swift-vs-tauri.png)

## Numbers

Current build (round 2: Glance panel, non-activating panels, event-driven hover). The round-1
figures are in brackets where they changed.

| | Swift 0.1.6 | Tauri prototype | How |
|---|---|---|---|
| .app size | 24.3 MB | 4.5 MB | `du -sk`. Swift includes the 11 MB MCP helper and 2.6 MB Sparkle. Its app binary alone is 10 MB |
| Launch to first window, warm | 369–400 ms (median 379) | 277–291 ms (median 286) [248] | `probe launch`, 5 runs each. The third web view (Glance) costs about 40 ms |
| Launch to content painted | about the same as the window | 326 ms | Tauri's window shows ivory before the page paints |
| Idle memory after 20 s | 44 MB, 1 process | 91 MB, 6 processes [76 MB, 5] | `footprint` phys_footprint: app 26 + WebKit GPU 13 + Networking 6 + 3× WebContent 18, 15, 14 |
| Idle CPU over 30 s | 20 ms, 0–3 wakeups/s | 10 ms, 4–5 wakeups/s [110 ms, 36/s] | `ps time`, `top idlew`, pointer still |
| Notch expand/collapse on hover | 19–23 distinct frames over 350–450 ms, steady 17 ms frames, one 50 ms gap in the spring's settle | 22–25 distinct frames over 350–450 ms, steady 17 ms frames, 0–2 gaps of 33 ms | 60 fps screen recording, `ffmpeg mpdecimate`, 6 animations each (`bench/hover_record.sh`) |
| Glance slide in | 24–29 distinct frames, 17 ms frames with a few 33–67 ms gaps in the spring's settle | 22–24 distinct frames, a steady 17 ms frame interval | same, 3 opens each (`bench/glance_record.sh`) |
| Glance slide out | 20–21 frames, all 17 ms | 19–20 frames, all 17 ms | same |

What limits each number:

- **Launch**: Swift opens its GRDB pool, runs migrations, starts Sparkle and builds a
  NavigationSplitView before its first window. Tauri shows an empty window first and paints about
  40 ms later. Both are under 0.4 s, so you won't feel the difference.
- **Memory**: WebKit's process model. Each web view gets its own WebContent process (main, notch and
  Glance make three), plus shared GPU and Networking processes. Creating Glance on first open instead
  of at launch would save 14 MB at the cost of a slower first open.
- **Idle CPU**: the 60 Hz pointer poll is gone on macOS. Hover now comes from the same global and
  local mouse-moved monitors the Swift app uses, so nothing runs while the pointer rests. The
  remaining ~4 wakeups/s are WebKit's own. Windows and `LEKON_PURE_TAURI=1` still poll.
- **Glance slide**: the first version dropped every other frame (17/33 ms alternating, about 40 fps)
  because of a 50 px blurred shadow on the moving sheet. WebKit re-rasterizes it every frame. A 16 px
  shadow holds a steady 60 fps. Measured: 22 frames, all 17 ms. The page's own frame clock showed no
  drops either way, so the cost was in compositing, not JavaScript.
- **Notch animation**: both run at the display's 60 Hz. Swift's 50 ms gap is its spring settling
  below the change threshold. It isn't jank. No visible difference.

## Notch and Glance: how close Tauri gets

| Native behaviour | Tauri alone (`LEKON_PURE_TAURI=1`) | Tauri + `tauri-nspanel` + ~170 lines of `objc2-app-kit` (default) |
|---|---|---|
| Notch sits in the menu bar, above it | **No.** Window layer 5, and macOS pushes it to y=30 below the menu bar | Yes. Layer 27, same as Swift (menu bar is 24) |
| Hardware notch width and height | No API. Falls back to 180 pt × menu bar height from `work_area` | Yes, via `safeAreaInsets` and `auxiliaryTopLeft/RightArea`. **Not verified**: this Mac has no notched screen |
| Clicking never steals focus | No. Tauri windows are normal NSWindows | **Yes. Verified**: both windows are swapped to non-activating NSPanel subclasses. `bench/focus_check.sh` clicks the notch and Glance 6 ways and the frontmost app stays put every time |
| Glance takes Esc without activating Lekon | No | Yes. The panel becomes key (`isKeyWindow` logged true) while the other app stays frontmost, like Swift's `GlancePanelWindow`. Esc closes it. Not driven by a synthetic key press, because Esc would have gone to the terminal running this test |
| Hover while Lekon is in the background | Polled at 60 Hz | Global and local mouse-moved monitors, as in Swift. No polling |
| Transparent areas click-through | `set_ignore_cursor_events`, toggled by the poll | Toggled by the monitors. Verified with an accessibility hit test: Glance's shadow margin hits the app behind, the sheet hits Lekon |
| Glance placement | Monitor work area | Same frame as Swift on this display: (1490, 38, 430 × 1072), layer 25 |
| Glance dismissal | Sun or notch click, Esc | Sun or notch click, Esc, a click in another app or in Lekon's main window. Verified except Esc (see above) |
| Follows display changes | Not re-placed | Re-placed when the screen list changes, checked on mouse movement at most once a second. **Not verified**: only one display here |
| Glass | No | No. Swift's Liquid Glass samples the desktop behind it. The Tauri sheet is a flat dark tint. A native vibrancy view would cover the whole window and couldn't slide with the sheet |

Bottom line: the look and the motion carry over. The native feel (above the menu bar, real notch
size, no focus stealing, event-driven hover) needs per-platform code. With `tauri-nspanel` that's a
plugin plus about 170 lines of AppKit glue, all in `src-tauri/src/notch.rs`.

## What feels better, what feels worse

Better:
- Tiny bundle. Fast enough start. One UI codebase that also runs on Windows.
- Styling is quick: the ivory palette, the flared notch, the spring curves and the Glance sheet are CSS.
- Notch and Glance motion is as smooth as SwiftUI's, and the notch no longer steals focus.

Worse:
- About twice the memory, spread across 6 processes in Activity Monitor.
- No real glass on Glance, and no SF Symbols anywhere (unicode and SVG stand-ins).
- Not native in the small ways: a sidebar with no vibrancy, imitation sheets, dark mode not done in
  the main window, a web text-input feel, no free accessibility labels.
- Performance pitfalls are invisible in code: one CSS shadow halved the slide's frame rate.
- A web view can show a blank window for a moment when uncovered.

## Mac vs Windows: what carries over

Carries over unchanged: the Rust store (`rusqlite` bundled), the Today and Glance counts, all of
`ui/`, the IPC commands, and the notch and Glance pages.

Needs Windows-specific work:
- **Notch replacement.** Windows has no notch or menu bar. The pure-Tauri path (always on top, top
  centre, pointer poll, click-through) should mostly work as a top-centre pill. A tray icon with a
  flyout (Tauri's `tray-icon` feature) is the more Windows-like home for it. Glance would slide in the
  same way. Focus stealing would need `WS_EX_NOACTIVATE` instead of NSPanel. Not tested: no Windows
  machine here.
- **Signing and updates.** Mac still needs Developer ID signing and notarization (Tauri supports it).
  Windows needs an Authenticode certificate (or Azure Trusted Signing) and has to build SmartScreen
  reputation. Sparkle is replaced by `tauri-plugin-updater` with its own signing key.
- **Agents.** The Swift app runs `claude -p --input-format stream-json … --tools "" --setting-sources ""`
  and `codex exec --json --ephemeral --ignore-user-config --sandbox read-only` as child processes
  (`AgentManifest.json`, `AgentSession.swift`). `std::process::Command` runs these on both platforms.
  Finding the binaries differs: login-shell PATH on Mac, `%APPDATA%\npm` and `where.exe` on Windows.
- **The real port.** This prototype skips most of the app. `LekonStore` (530 lines of rules:
  clarify, merge, duplicates, schema guard), the MCP helper and the proposal engine would all need
  rewriting in Rust (the MCP side with a crate like `rmcp`). That rewrite is most of the cost of
  going cross-platform, not the UI.

## Recommendation

**Viable on Mac now, but not better than the Swift app. Go only if you commit to Windows.**

Round 2 closed the two gaps that made the Mac build feel wrong: focus stealing and the constant
hover poll. What's left on Mac is about twice the memory, a flat tint where Swift has glass, and
small non-native details. Those are acceptable costs if one codebase buys you Windows. They aren't
worth paying for a Mac-only app you already have in Swift.

What would change my mind:
1. You want Windows users. Then build the Tauri app as the one codebase, Mac included. The notch,
   Glance and focus behaviour are now proven, and the remaining risk is the core rewrite, not the UI.
2. A notched MacBook shows the notch size or placement is wrong. That's the one Mac path still
   unverified.
3. About 90 MB idle is too much. Creating Glance lazily gets it to about 77 MB. Below that is the WebKit floor.

## Caveats

- Main-window flows (⌘N capture, edit, commit to Today, complete, new project) pass through the real
  UI code with `LEKON_TAURI_SELFTEST=1`: 7/7 on the final build.
- Focus and click-through: `bench/focus_check.sh` passes 7/7 on the final build. Its last click
  lands on an empty part of the menu bar at x=600. Pick an empty spot on another setup with `probe hit`.
- In round 1 a macOS screen-recording prompt for Orca put an overlay on screen and blocked mouse
  events. All numbers above were taken after it cleared.
- The Glance recordings ignore the top 200 px of the screen, where menu-bar status items repaint on their own.
- The hardware-notch path and multiple displays could not be tested on this machine.
- One machine and small samples (5 launches, 3 to 6 animations each).

Rerun everything: `bench/measure.sh <scratch dir> 5`, `bench/hover_record.sh <probe> <out.mov>`,
`bench/glance_record.sh <probe> <out.mov>` and `bench/focus_check.sh <probe> <data dir>`. The scratch
dir holds the `probe` build (`swiftc -O bench/probe.swift -o probe`), a copy of `Lekon.app` and
`sdata/` seeded by `bench/seed_swift_db.py`.
