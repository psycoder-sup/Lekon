import SwiftUI
import AppKit
import LekonAgent

struct SuggestionsSettingsView: View {
    @ObservedObject var runtime: SuggestionsRuntime
    @AppStorage(SuggestionsPreferences.choiceKey, store: InstanceScope.current.defaults) private var choiceRaw = SuggestionsChoice.off.rawValue
    @AppStorage(SuggestionsPreferences.pathKey, store: InstanceScope.current.defaults) private var pathOverride = ""
    @AppStorage(SuggestionsPreferences.maxWorkersKey, store: InstanceScope.current.defaults) private var maxWorkers = SuggestionsPreferences.defaultWorkers
    @AppStorage(SuggestionsPreferences.noticeKey, store: InstanceScope.current.defaults) private var noticeAccepted = false
    @AppStorage(SuggestionsPreferences.modelKey(.claudeCode), store: InstanceScope.current.defaults) private var claudeModel = ""
    @State private var pendingChoice: SuggestionsChoice?

    private var choice: SuggestionsChoice {
        let stored = SuggestionsChoice(rawValue: choiceRaw) ?? .off
        return stored.isSelectable && noticeAccepted ? stored : .off
    }

    private var display: AvailabilityDisplay {
        .make(choice: choice, availability: runtime.availability, minimumVersion: runtime.minimumVersion)
    }

    var body: some View {
        TabView {
            Form {
                Section {
                    Text("Suggestions propose how to clarify each new item. Nothing is filed until you accept.").foregroundStyle(.secondary)
                    Picker("Agent", selection: Binding(get: { pendingChoice ?? choice }, set: select)) {
                        ForEach(SuggestionsChoice.allCases) { option in
                            Text(option.note.map { "\(option.label) (\($0))" } ?? option.label).tag(option).disabled(!option.isSelectable)
                        }
                    }
                    .accessibilityIdentifier("suggestions.choice")
                    if choice == .claudeCode {
                        Text("Uses your installed Claude Code.").foregroundStyle(.secondary)
                        Picker("Model", selection: $claudeModel) {
                            ForEach(choice.models) { Text($0.label).tag($0.id) }
                        }
                        .accessibilityIdentifier("suggestions.model")
                    }
                }
                if let pending = pendingChoice { notice(for: pending) }
                if choice.kind != nil { agentSection }
            }
            .formStyle(.grouped)
            .tabItem { Label("Suggestions", systemImage: "wand.and.stars") }
            AssistantSettingsView(connection: .bundled())
                .tabItem { Label("Assistant", systemImage: "bubble.left.and.text.bubble.right") }
        }
        .frame(width: 520, height: 520)
        .onChange(of: choiceRaw) { _, _ in reapply() }
        .onChange(of: pathOverride) { _, _ in reapply() }
        .onChange(of: claudeModel) { _, _ in reapply() }
        .onChange(of: maxWorkers) { _, value in
            let clamped = SuggestionsPreferences.clampWorkers(value)
            if clamped != value { maxWorkers = clamped }
            Task { await runtime.setMaxWorkers(clamped) }
        }
    }

    private func notice(for pending: SuggestionsChoice) -> some View {
        Section {
            Text(SuggestionsNotice.title).font(.headline)
            Text(SuggestionsNotice.body(for: pending)).textSelection(.enabled)
            HStack {
                Spacer()
                Button("Cancel") { pendingChoice = nil }.accessibilityIdentifier("suggestions.notice.cancel")
                Button("Turn On Suggestions") {
                    noticeAccepted = true
                    choiceRaw = pending.rawValue
                    pendingChoice = nil
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("suggestions.notice.confirm")
            }
        }
    }

    private var agentSection: some View {
        Section("Agent") {
            LabeledContent("Status") {
                Text(display.headline).foregroundStyle(color(display.tone)).accessibilityIdentifier("suggestions.status")
            }
            if let detail = display.detail {
                Text(detail).foregroundStyle(.secondary).textSelection(.enabled).accessibilityIdentifier("suggestions.status.detail")
            }
            if let path = display.path {
                LabeledContent("Path") { Text(path).textSelection(.enabled).lineLimit(1).truncationMode(.middle) }.accessibilityIdentifier("suggestions.path")
            }
            if let version = display.version {
                LabeledContent("Version") { Text(version).textSelection(.enabled) }.accessibilityIdentifier("suggestions.version")
            }
            if display.offersChoose {
                HStack {
                    Button("Choose…", action: choosePath).accessibilityIdentifier("suggestions.choose")
                    if !pathOverride.isEmpty {
                        Button("Use Default") { pathOverride = "" }.accessibilityIdentifier("suggestions.default")
                    }
                }
                if !pathOverride.isEmpty { Text("Using \(pathOverride)").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
            HStack {
                Button("Test") { Task { await runtime.runTest() } }
                    .disabled(runtime.isRunning || runtime.availability == nil)
                    .accessibilityIdentifier("suggestions.test")
                if let summary = runtime.test.summary {
                    Text(summary).foregroundStyle(isFailure ? Color.red : Color.primary).textSelection(.enabled).accessibilityIdentifier("suggestions.test.result")
                }
            }
            Stepper("Max inbox workers: \(maxWorkers)", value: $maxWorkers, in: SuggestionsPreferences.workerRange)
                .accessibilityIdentifier("suggestions.workers")
            Text(SuggestionsPreferences.workersNote(maxWorkers)).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var isFailure: Bool {
        if case .failed = runtime.test { true } else { false }
    }

    private func color(_ tone: AvailabilityDisplay.Tone) -> Color {
        switch tone {
        case .neutral: .secondary
        case .good: .green
        case .warning: .orange
        case .problem: .red
        }
    }

    private func select(_ next: SuggestionsChoice) {
        guard next.isSelectable else { return }
        if SuggestionsPreferences.needsNotice(choosing: next, noticeAccepted: noticeAccepted) {
            pendingChoice = next
        } else {
            pendingChoice = nil
            choiceRaw = next.rawValue
        }
    }

    private func reapply() {
        Task { await runtime.apply(.load()) }
    }

    private func choosePath() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.message = "Choose the agent program Lekon should run."
        if panel.runModal() == .OK, let url = panel.url { pathOverride = url.path }
    }
}
