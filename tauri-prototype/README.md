# Lekon Tauri prototype

A throwaway Tauri v2 build of Lekon's main window and notch, made to judge whether a cross-platform
Lekon (Mac + Windows) would feel good enough. It is not a replacement for the Swift app and shares no
code with it. Findings and numbers are in [REPORT.md](REPORT.md).

It keeps its own SQLite file and seeds sample data on first launch. It refuses to open the Swift
app's data folders (`~/Library/Application Support/Lekon` and `app.lekon.mac`).

## Run it

Needs Rust (1.77+) and Node 18+.

```sh
cd tauri-prototype
npm install
npm run build                       # about 80 s on an M2 Max
open "src-tauri/target/release/bundle/macos/Lekon Tauri.app"
```

The .app is unsigned. Opening it from Finder the first time needs right-click → Open; `open` from
the terminal works directly because a local build carries no quarantine flag.

Data lives in `~/Library/Application Support/app.lekon.tauri-prototype/lekon-prototype.sqlite`.
Delete that folder to get fresh sample data.

Variants, set as environment variables on the binary:

```sh
APP="src-tauri/target/release/bundle/macos/Lekon Tauri.app/Contents/MacOS/lekon-tauri"
LEKON_PURE_TAURI=1 "$APP"           # notch without any AppKit calls: shows what Tauri alone gets you
LEKON_TAURI_DATA=/tmp/lekon-scratch "$APP"   # use another data folder
LEKON_TAURI_SELFTEST=1 LEKON_TAURI_DATA=/tmp/lekon-selftest "$APP"   # drive the UI flows, PASS/FAIL on stderr
```

`npm run dev` runs it unbundled with Rust rebuilds on change. The UI is plain HTML/CSS/JS in `ui/`
with no bundler, so UI edits only need a window reload (⌘R).

## What's in it

- `src-tauri/src/store.rs`: the data model (projects, tasks, commitments), a port of `LekonStore.today`
  (Must, Committed, Available), and capture, complete, edit, commit/uncommit and new project.
- `src-tauri/src/notch.rs`: the notch window. Borderless, transparent, on every Space, at the top
  centre. On macOS it uses `objc2-app-kit` for what Tauri can't do: a level above the menu bar and
  the hardware notch's size. A Rust thread polls the pointer to drive hover and click-through.
- `ui/`: the main window (`index.html`, `app.js`, `style.css`) and the notch (`notch.html`, `notch.js`).
- `bench/`: the measurement tools behind REPORT.md (`measure.sh`, `hover_record.sh`, `probe.swift`,
  `seed_swift_db.py`, `swift_press.applescript`).

Not built: Glance panel, contexts, search, waiting/scheduled pickers beyond the editor, the global
⌘⇧L capture, the MCP helper, Claude/Codex suggestions, updates, dark mode.
