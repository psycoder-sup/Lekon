# Lekon for iPhone

The iPhone app for Lekon, a todo management app that works with your own AI agent. It shares the Swift package at the repo
root with the Mac app and is decided in [DECISIONS.md](../docs/DECISIONS.md) 0013.

Version one works on local data only: it keeps its own SQLite database in the app's sandbox and does not see the Mac's data
until sync exists.

## Layout

| Path | What it is |
| --- | --- |
| `../Sources/LekonCore` | The store, schema and migrations, shared with the Mac app and the MCP helper. Builds for iOS 18. |
| `../Sources/LekonMobile` | The iPhone view models (`LekonModel`, `TaskDraft`) and palette. Foundation only, so `swift test` covers them on the Mac. |
| `Lekon/` | The SwiftUI app: screens, theme, quick actions, the Shortcuts capture action, and debug-only demo data. |
| `project.yml` | XcodeGen spec. `LekonPhone.xcodeproj` is generated from it and committed; run `xcodegen generate` here after changing it. |
| `Icon/` | The icon SVGs, from `../Resources/AppIcon.svg`, and `make-icon.sh`, which renders them into the asset catalog. |
| `scripts/` | `test-on-simulator.sh` and `screenshots.sh`. |

Every read and write goes through `LekonStore`. The screens hold a `LekonModel`, which calls the store and reloads after each
write, so a sync layer can sit behind the store later: after it applies remote changes it only has to make the app call
`reload()`. No screen imports GRDB or writes SQL.

## Build and run

```bash
xcodebuild -project iOS/LekonPhone.xcodeproj -scheme LekonPhone -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath /tmp/lekon-ios-dd CODE_SIGNING_ALLOWED=NO build
xcrun simctl install <udid> /tmp/lekon-ios-dd/Build/Products/Debug-iphonesimulator/Lekon.app
xcrun simctl launch <udid> app.lekon.ios
```

Or open `iOS/LekonPhone.xcodeproj` in Xcode and run the LekonPhone scheme. Debug builds accept two launch arguments:
`-LekonDemo YES` opens a separate demo database that is reseeded on every launch, and `-LekonScreen <name>` opens one of
`today`, `inbox`, `clarify`, `lists`, `waiting`, `projects`, `project`, `task` or `capture`. `-LekonScrollToEnd YES` opens Today at its last row. Release builds do not compile them.

## Tests

- `swift test --scratch-path /tmp/lekon-build` at the repo root runs `LekonMobileTests` (view models, drafts, automatic carry-over,
  palette contrast) with everything else, on the Mac.
- `iOS/scripts/test-on-simulator.sh <udid>` runs `LekonCoreTests` and `LekonMobileTests` on an iOS simulator.
  `xcodebuild test -scheme LekonPhone -destination 'platform=iOS Simulator,id=<udid>'` runs the same bundles when Xcode can drive
  the simulator.
- `iOS/scripts/screenshots.sh <udid> [dir]` opens every screen in light and dark mode and saves a screenshot of each, headless.

## Screens

- **Today**: the date and commitment progress, then *Must*, *Committed* and *Available*. Unfinished commitments from the last
  day with any carry over into Committed on their own, flagged "Carried since". The Today pill or a swipe left commits or
  uncommits; the ring or a swipe right completes.
- **Inbox**: captured items. Opening one clarifies it into a list, with project, due date, estimate and contexts.
- **Lists**: Next, Waiting, Scheduled, Someday and Done.
- **Projects**: active projects with their open task counts, flagged when they have no next action. Swipe or use the project's
  menu to archive; rename from the menu.
- **Task**: edit any field, move it between lists, complete it, commit it to today.
- **Capture**: the + button on every list, the *Capture to Inbox* Home Screen quick action, and the *Capture to Inbox*
  Shortcuts action (Siri, Spotlight, the Action button). Plain capture only; nothing is clarified on the way in.

## AI features

Left out of version one. The Mac's suggestions and quick capture commands run the user's own `claude` or `codex` CLI, which
cannot run on an iPhone. Options once sync exists, roughly in order of fit:

1. The Mac does the AI work. Items captured on the phone sync to the Mac, its suggestion engine proposes clarifications as it
   does today, and proposals sync back for the phone to show and accept (decision 0005 unchanged). No credentials on the phone.
2. A typed command from the phone is queued and applied by the Mac under decision 0011, with the result synced back.
3. An on-device model (decision 0006) for simple clarifications, when one is good enough.

A hosted model call from the phone would need a vendor credential or a Lekon server in the path, which decisions 0007 and
0010 rule out for now.

## Before TestFlight

None of this exists yet; the project builds unsigned for the simulator only.

- An Apple Developer Program team, set as `DEVELOPMENT_TEAM` in `project.yml`.
- An explicit App ID for `app.lekon.ios` (or the final bundle id), with App Groups if the Shortcuts action moves to an extension
  or a widget arrives.
- An App Store Connect app record: name, primary language, SKU, bundle id, and the Productivity category.
- An Apple Distribution certificate and an App Store provisioning profile, or Xcode's automatic signing with the team.
- A privacy policy URL and the App Privacy answers. Version one collects nothing and has no network access, so the answers
  are "Data Not Collected". `ITSAppUsesNonExemptEncryption` is already `NO`.
- Version and build numbers in `project.yml` (`MARKETING_VERSION`, `CURRENT_PROJECT_VERSION`) and a release step that bumps them.
- An archive and upload: `xcodebuild archive` then `xcodebuild -exportArchive` with an App Store export options plist, or
  Xcode Organizer. TestFlight internal testers first; external testers need Beta App Review and test information.
- An App Store icon check (the 1024 px icons are already opaque) and screenshots at the required sizes (6.9" and 6.5").
