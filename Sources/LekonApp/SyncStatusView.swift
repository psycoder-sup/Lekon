import SwiftUI
import LekonSync
import LekonSyncEngine

/// What Settings → Account says about sync, from a `SyncStatus` (docs/design/sync.md, phase 5). Kept apart from the view so tests read the words.
struct SyncStatusDisplay: Equatable {
    enum Tone: Equatable { case neutral, good, warning, problem }
    var tone: Tone
    var headline: String
    var detail: String?
    var lastSynced: String?
    var pending: String?
    /// At most five held changes; `moreHeld` counts the rest.
    var held: [HeldChange]
    var moreHeld: Int

    static func make(_ status: SyncStatus, now: Date = Date()) -> SyncStatusDisplay {
        func time(_ date: Date) -> String { date.formatted(date: Calendar.current.isDate(date, inSameDayAs: now) ? .omitted : .abbreviated, time: .shortened) }
        var display = SyncStatusDisplay(tone: .neutral, headline: "", detail: nil,
                                        lastSynced: status.lastSynced.map { "Last synced \(time($0))" },
                                        pending: status.pending > 0 ? "\(status.pending) change\(status.pending == 1 ? "" : "s") on this Mac \(status.pending == 1 ? "waits" : "wait") to sync." : nil,
                                        held: Array(status.held.prefix(5)), moreHeld: max(0, status.held.count - 5))
        switch status.phase {
        case .starting: display.headline = "Starting…"
        case .syncing: display.headline = "Syncing…"
        case .upToDate:
            display.tone = status.held.isEmpty ? .good : .warning
            display.headline = "Up to date"
            if !status.held.isEmpty { display.detail = "Everything else is in your account. Lekon keeps the changes below on this Mac until they can go." }
        case .offline:
            display.tone = .warning
            display.headline = "Offline"
            display.detail = SyncText.offline
        case .serverAsleep:
            display.tone = .warning
            display.headline = "Server asleep"
            display.detail = SyncText.asleep
        case .waiting(let until, let reason):
            display.headline = "Waiting to retry"
            let at = time(until)
            switch reason {
            case .busy: display.detail = "The sync server is busy with your other devices. Lekon tries again at \(at)."
            case .localChanges: display.detail = "Lekon is busy saving changes on this Mac, so it applies your account's changes a little later, at \(at)."
            case .rateLimited:
                display.tone = .warning
                display.detail = "Lekon sent a lot in a short time, so the sync server asked it to wait. It tries again at \(at)."
            case .serverError(let message):
                display.tone = .warning
                display.detail = "\(message) Lekon tries again at \(at)."
            }
        case .notEntitled(let betaEnded):
            display.tone = .warning
            display.headline = "Paused"
            display.detail = betaEnded ? SyncText.betaEnded : SyncText.subscriptionEnded
        case .databaseFull:
            display.tone = .warning
            display.headline = "Server full"
            display.detail = SyncText.databaseFull
        case .clockSkew(let offset):
            display.tone = .problem
            display.headline = "Clock is wrong"
            display.detail = SyncText.clockWrong(offset: offset ?? status.clockOffset)
        case .stuck(let message):
            display.tone = .problem
            display.headline = "Sync stopped"
            display.detail = message
        case .signedOut:
            display.tone = .warning
            display.headline = "Signed out"
            display.detail = "Your session ended. Sign in again to keep syncing."
        }
        return display
    }
}

/// The sync part of Settings → Account while signed in: first sign-in's question, or the status with Sync Now.
struct SyncSection: View {
    @ObservedObject var sync: SyncController
    /// "Cancel and Sign Out": signs out without touching the file, which stays with its other account.
    var cancel: () -> Void = {}

    var body: some View {
        switch sync.setup {
        case .none:
            if let status = sync.status { statusSection(status) }
        case .checking, .working:
            Section("Setting Up Sync") {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(sync.setup == .checking ? "Checking your account…" : "Backing up this Mac and joining your account…").foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("sync.setup.progress")
            }
        case .askMerge:
            Section("Setting Up Sync") {
                Text("Your account already has tasks, and so does this Mac.").font(.headline).accessibilityIdentifier("sync.setup.question")
                Text("Merging adds this Mac's tasks to your account and brings the account's here. Tasks typed separately on two Macs stay two tasks; you can merge them later. Lekon saves a backup of this Mac's tasks first either way.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .trailing, spacing: 8) {
                    Button("Merge This Mac into Your Account") { Task { await sync.join(.merge) } }
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("sync.setup.merge")
                    Button("Use the Account's Tasks on This Mac") { Task { await sync.join(.replace) } }
                        .accessibilityIdentifier("sync.setup.replace")
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        case .otherAccount:
            Section("Setting Up Sync") {
                Text("The tasks on this Mac belong to another Lekon account.").font(.headline).accessibilityIdentifier("sync.setup.question")
                Text("Lekon never mixes two accounts by itself. Use this account's tasks here (a backup of this Mac's tasks is saved first), or add this Mac's tasks to this account.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .trailing, spacing: 8) {
                    Button("Use This Account's Tasks") { Task { await sync.join(.replace) } }
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("sync.setup.replace")
                    Button("Add These Tasks to This Account…") { sync.askToAdd() }
                        .accessibilityIdentifier("sync.setup.add")
                    Button("Cancel and Sign Out", action: cancel)
                        .accessibilityIdentifier("sync.setup.cancel")
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        case .confirmAdd:
            Section("Setting Up Sync") {
                Text("Add tasks from another account?").font(.headline).accessibilityIdentifier("sync.setup.question")
                Text("Every task, project and context on this Mac goes into this account as well. They stay in the other account too. Lekon saves a backup first.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Back") { Task { await sync.retrySetup() } }
                    Button("Add Them to This Account") { Task { await sync.join(.merge) } }
                        .accessibilityIdentifier("sync.setup.confirmAdd")
                }
            }
        case .failed(let message):
            Section("Setting Up Sync") {
                Text(message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("sync.setup.error")
                HStack {
                    Spacer()
                    Button("Try Again") { Task { await sync.retrySetup() } }.accessibilityIdentifier("sync.setup.retry")
                }
            }
        }
    }

    private func statusSection(_ status: SyncStatus) -> some View {
        let display = SyncStatusDisplay.make(status)
        return Section("Sync") {
            LabeledContent("Sync") {
                Text(display.headline).foregroundStyle(color(display.tone)).accessibilityIdentifier("sync.status")
            }
            if let detail = display.detail {
                Text(detail).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("sync.status.detail")
            }
            if let pending = display.pending { Text(pending).foregroundStyle(.secondary).accessibilityIdentifier("sync.pending") }
            if !display.held.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(display.held) { change in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(change.title).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle)
                            Text(change.reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if display.moreHeld > 0 { Text("and \(display.moreHeld) more").font(.caption).foregroundStyle(.secondary) }
                }
                .accessibilityIdentifier("sync.held")
            }
            if let note = sync.suggestionsNote { Text(note).foregroundStyle(Theme.inkSoft).accessibilityIdentifier("sync.suggestions.note") }
            if let backup = sync.backup {
                Text("Before syncing, Lekon saved a backup of this Mac's tasks at \(backup.path).").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack {
                if let last = display.lastSynced { Text(last).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("sync.lastSynced") }
                Spacer()
                Button("Sync Now") { sync.syncNow() }
                    .disabled(status.phase == .syncing)
                    .accessibilityIdentifier("sync.now")
            }
        }
    }

    private func color(_ tone: SyncStatusDisplay.Tone) -> Color {
        switch tone {
        case .neutral: .secondary
        case .good: Theme.accentText
        case .warning: .orange
        case .problem: .red
        }
    }
}
