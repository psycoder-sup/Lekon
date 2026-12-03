import AppIntents
import LekonCore

/// Capture from Shortcuts, Siri, Spotlight or the Action button without opening the app. Plain capture only: the text lands in Inbox.
struct CaptureToInboxIntent: AppIntent {
    static let title: LocalizedStringResource = "Capture to Inbox"
    static let description = IntentDescription("Adds a task to your Lekon inbox. Decide what it is later.")

    @Parameter(title: "Task", requestValueDialog: "What do you want to capture?")
    var text: String

    static var parameterSummary: some ParameterSummary { Summary("Capture \(\.$text) to Inbox") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw LekonError("There was nothing to capture.") }
        _ = try PhoneStore.open().capture(Capture(title: clean))
        return .result(dialog: "Added to your Inbox.")
    }
}

struct LekonShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: CaptureToInboxIntent(), phrases: ["Capture to \(.applicationName)", "Add to my \(.applicationName) inbox"], shortTitle: "Capture to Inbox", systemImageName: "plus.circle")
    }
}
