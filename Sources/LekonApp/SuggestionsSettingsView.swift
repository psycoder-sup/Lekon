import SwiftUI
import AppKit
import LekonAgent

struct SuggestionsSettingsView: View {
    @ObservedObject var runtime: SuggestionsRuntime
    @ObservedObject var displays: DisplayList
    let account: AccountModel
    @AppStorage(TodayIndicatorStyle.key, store: InstanceScope.current.defaults) private var todayChipStyle = TodayIndicatorStyle.defaultStyle.rawValue
    private var style: TodayIndicatorStyle { TodayIndicatorStyle(stored: todayChipStyle) }

    static func displayNote(_ style: TodayIndicatorStyle) -> String {
        switch style {
        case .notch: "The Today notch and the Glance panel appear on this display. Automatic picks the display with a camera notch, then the main display."
        case .droplet: "The Today droplet hangs from an edge of this display, and opens when you rest the pointer on it. Drag it to move it; each display keeps its own place. Automatic picks the display with a camera notch, then the main display."
        case .floating: "The floating Today chip stays where you drag it. Choose Notch or Droplet to pick a display."
        }
    }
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
    /// Suggestions run on one Mac of an account (docs/design/sync.md §5): turning them on here asks to move them from the Mac that has them.
    @State private var moving: MoveQuestion?

    struct MoveQuestion: Equatable {
        var holder: String
        var next: SuggestionsChoice
    }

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
                if let moving { moveQuestion(moving) }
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
                    Picker("Today indicator", selection: $todayChipStyle) {
                        ForEach(TodayIndicatorStyle.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    .accessibilityIdentifier("display.style")
                    NotchDisplayPicker(title: "Display", displays: displays)
                        .disabled(style == .floating)
                        .accessibilityIdentifier("display.notch")
                    Text(Self.displayNote(style)).foregroundStyle(.secondary)
                }
                if style == .droplet {
                    Section("Droplet") {
                        DropletPlacementPicker()
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Display", systemImage: "display") }
            AccountSettingsView(model: account)
                .tabItem { Label("Account", systemImage: "person.crop.circle") }
        }
        .frame(width: 520, height: 520)
        .onChange(of: choiceRaw) { old, new in
            reapply()
            let wasOn = SuggestionsChoice(rawValue: old)?.kind != nil, isOn = SuggestionsChoice(rawValue: new)?.kind != nil
            if isOn, !wasOn { Task { await account.sync?.claimSuggestions() } }
            if wasOn, !isOn { Task { await account.sync?.releaseSuggestions() } }
        }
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
                Text(choice == .claudeCode && runtime.isSigningIn ? "Signing in…" : display.headline)
                    .foregroundStyle(color(display.tone)).accessibilityIdentifier("suggestions.status")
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
            if choice == .claudeCode, runtime.availability == .notSignedIn {
                Button("Sign in to Claude Code") { Task { await runtime.signInToClaudeCode() } }
                    .disabled(runtime.isSigningIn || runtime.isRunning)
                    .accessibilityIdentifier("suggestions.signIn")
            }
            if choice == .claudeCode, let message = runtime.signInMessage {
                Text(message).foregroundStyle(.secondary).accessibilityIdentifier("suggestions.signIn.result")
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
                    .disabled(runtime.isRunning || runtime.availability == nil || (choice == .claudeCode && runtime.isSigningIn))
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

    private func moveQuestion(_ question: MoveQuestion) -> some View {
        Section {
            Text("Suggestions is on for \(question.holder). Move it to this Mac?").font(.headline).accessibilityIdentifier("suggestions.move.question")
            Text("Suggestions run on one Mac of your account, and their proposals show only there. Moving them turns them off on \(question.holder) the next time it syncs.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { moving = nil }.accessibilityIdentifier("suggestions.move.cancel")
                Button("Move to This Mac") {
                    moving = nil
                    choose(question.next)
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("suggestions.move.confirm")
            }
        }
    }

    private func select(_ next: SuggestionsChoice) {
        moving = nil
        // Signed in to sync, turning Suggestions on asks first when another Mac of the account has them. Offline or signed out, it never blocks.
        if next.kind != nil, choice.kind == nil, let sync = account.sync, sync.isRunning {
            Task {
                if let holder = await sync.suggestionsHolder() { moving = MoveQuestion(holder: holder.name, next: next) } else { choose(next) }
            }
            return
        }
        choose(next)
    }

    private func choose(_ next: SuggestionsChoice) {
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
