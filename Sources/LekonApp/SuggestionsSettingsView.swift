import SwiftUI
import AppKit
import LekonAgent

struct SuggestionsSettingsView: View {
    @ObservedObject var runtime: SuggestionsRuntime
    @ObservedObject var displays: DisplayList
    let account: AccountModel
    @AppStorage("todayChipStyle", store: InstanceScope.current.defaults) private var todayChipStyle = "notch"
    @AppStorage(SuggestionsPreferences.choiceKey, store: InstanceScope.current.defaults) private var choiceRaw = SuggestionsChoice.off.rawValue
    @AppStorage(SuggestionsPreferences.pathKey(.claudeCode), store: InstanceScope.current.defaults) private var claudePath = ""
    @AppStorage(SuggestionsPreferences.pathKey(.codex), store: InstanceScope.current.defaults) private var codexPath = ""
    @AppStorage(SuggestionsPreferences.maxWorkersKey, store: InstanceScope.current.defaults) private var maxWorkers = SuggestionsPreferences.defaultWorkers
    @AppStorage(SuggestionsPreferences.noticeKey(.claudeCode), store: InstanceScope.current.defaults) private var claudeNoticeAccepted = false
    @AppStorage(SuggestionsPreferences.noticeKey(.codex), store: InstanceScope.current.defaults) private var codexNoticeAccepted = false
    @AppStorage(SuggestionsPreferences.modelKey(.claudeCode), store: InstanceScope.current.defaults) private var claudeModel = ""
    @AppStorage(SuggestionsPreferences.modelKey(.codex), store: InstanceScope.current.defaults) private var codexModel = ""
    @AppStorage(MorningSchedule.enabledKey, store: InstanceScope.current.defaults) private var morningOnUnlock = true
    @State private var pendingChoice: SuggestionsChoice?

    private var choice: SuggestionsChoice {
        let stored = SuggestionsChoice(rawValue: choiceRaw) ?? .off
        return noticeAccepted(stored).wrappedValue ? stored : .off
    }

    private func noticeAccepted(_ choice: SuggestionsChoice) -> Binding<Bool> {
        switch choice {
        case .off: .constant(true)
        case .claudeCode: $claudeNoticeAccepted
        case .codex: $codexNoticeAccepted
        }
    }

    private var pathOverride: Binding<String> { choice == .codex ? $codexPath : $claudePath }
    private var model: Binding<String> { SuggestionsPreferences.modelSelection(choice == .codex ? $codexModel : $claudeModel, for: choice) }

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
                            Text(option.label).tag(option)
                        }
                    }
                    .accessibilityIdentifier("suggestions.choice")
                    if choice.kind != nil {
                        Text("Uses your installed \(choice.label).").foregroundStyle(.secondary)
                        Picker("Model", selection: model) {
                            ForEach(choice.models) { Text($0.label).tag($0.id) }
                        }
                        .accessibilityIdentifier("suggestions.model")
                    }
                }
                if let pending = pendingChoice { notice(for: pending) }
                if choice.kind != nil { agentSection }
                Section("Morning") {
                    Toggle("Open morning suggestions on the first unlock each day", isOn: $morningOnUnlock)
                        .accessibilityIdentifier("suggestions.morningOnUnlock")
                    Text("Must, yesterday's unfinished commitments and a few picks, from \(MorningSchedule.defaultCutoff):00. Also Morning Review (⌥⌘M) and the notch's sun. Nothing goes on Today until you add it.").foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Suggestions", systemImage: "wand.and.stars") }
            AssistantSettingsView(connection: .bundled())
                .tabItem { Label("Assistant", systemImage: "bubble.left.and.text.bubble.right") }
            Form {
                Section {
                    NotchDisplayPicker(title: "Display", displays: displays)
                        .disabled(todayChipStyle != "notch")
                        .accessibilityIdentifier("display.notch")
                    Text(todayChipStyle == "notch"
                        ? "The Today notch and the Glance panel appear on this display. Automatic picks the display with a camera notch, then the main display."
                        : "The floating Today chip stays where you drag it. Choose File > Today Chip Style > Notch to pick a display.").foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Display", systemImage: "display") }
            AccountSettingsView(model: account)
                .tabItem { Label("Account", systemImage: "person.crop.circle") }
        }
        .frame(width: 520, height: 520)
        .onChange(of: choiceRaw) { _, _ in reapply() }
        .onChange(of: claudePath) { _, _ in reapply() }
        .onChange(of: codexPath) { _, _ in reapply() }
        .onChange(of: claudeModel) { _, _ in reapply() }
        .onChange(of: codexModel) { _, _ in reapply() }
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
                    noticeAccepted(pending).wrappedValue = true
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
                    if !pathOverride.wrappedValue.isEmpty {
                        Button("Use Default") { pathOverride.wrappedValue = "" }.accessibilityIdentifier("suggestions.default")
                    }
                }
                if !pathOverride.wrappedValue.isEmpty { Text("Using \(pathOverride.wrappedValue)").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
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
        if SuggestionsPreferences.needsNotice(choosing: next, noticeAccepted: noticeAccepted(next).wrappedValue) {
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
        if panel.runModal() == .OK, let url = panel.url { pathOverride.wrappedValue = url.path }
    }
}
