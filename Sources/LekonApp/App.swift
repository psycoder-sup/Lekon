import SwiftUI
import AppKit
import LekonCore
import LekonAgent
#if DEBUG && canImport(E2EBridgeCore) && canImport(E2EBridgeAX)
import E2EBridgeCore
import E2EBridgeAX
#endif

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var shutdown: (@MainActor () async -> Void)?
    var killAll: (@MainActor () -> Void)?
    private var replied = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        LekonLog.app.notice("Lekon \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown", privacy: .public) launched")
        InstanceScope.recordPid(environment: ProcessInfo.processInfo.environment, scope: InstanceScope.current)
        if let policy = InstanceScope.current.launchActivationPolicy { NSApp.setActivationPolicy(policy) }
    }

    /// Agent children run in their own process groups, so they outlive the app unless the engine is stopped first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let shutdown else { return .terminateNow }
        Task {
            await shutdown()
            reply(sender)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.reply(sender) }
        return .terminateLater
    }

    private func reply(_ sender: NSApplication) {
        guard !replied else { return }
        replied = true
        killAll?()
        sender.reply(toApplicationShouldTerminate: true)
    }
}

@main
struct LekonApplication: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()
    @State private var captureController: CaptureController?
    @State private var todayChip: TodayChipController?
    @State private var todayNotch: TodayNotchController?
    @State private var indicators: TodayIndicators?
    @State private var morning: MorningController?
    @AppStorage(TodayIndicators.showKey, store: InstanceScope.current.defaults) private var showTodayChip = true
    @AppStorage(TodayIndicatorStyle.key, store: InstanceScope.current.defaults) private var todayChipStyle = TodayIndicatorStyle.defaultStyle.rawValue
    @StateObject private var displays = DisplayList()
    @StateObject private var updates = Updates()
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    private let assistant = AssistantConnection.bundled()

    var body: some Scene {
        WindowGroup("Lekon", id: Self.mainWindowID) {
            MainView(model: model)
                .frame(minWidth: 900, minHeight: 600)
                .onAppear {
                    if captureController == nil {
                        captureController = CaptureController(model: model)
                        captureController?.capture.recoverPending()
                    }
                    if todayChip == nil {
                        let chip = TodayChipController(model: model)
                        todayChip = chip
                        let notch = TodayNotchController(model: model, capture: captureController?.capture)
                        let capture = captureController
                        notch.glance.actions = GlanceActions(
                            openMain: { destination in showMainWindow(at: destination) },
                            capture: { capture?.show() },
                            settings: { NSApp.activate(); openSettings() }
                        )
                        let morning = MorningController(app: model)
                        morning.openMain = { destination in showMainWindow(at: destination) }
                        morning.openSettings = { NSApp.activate(); openSettings() }
                        notch.opensMorning = { morning.openIfPending() }
                        self.morning = morning
                        todayNotch = notch
                        let indicators = TodayIndicators(chip: chip, notch: notch, droplet: TodayDropletController(model: model, capture: notch.capture))
                        self.indicators = indicators
                        indicators.apply()
                    }
                    if InstanceScope.current.isolated { NSApp.windows.forEach { $0.setFrameAutosaveName("") } }
                    model.reload()
                    model.watchDayChanges()
                    model.startSuggestions()
                    model.startSync()
                    morning?.startWatching()
                    appDelegate.shutdown = { await model.suggestions.shutdown() }
                    appDelegate.killAll = { model.suggestions.killAllNow() }
                    #if DEBUG && canImport(E2EBridgeCore) && canImport(E2EBridgeAX)
                    E2EHost.start(model: model, capture: captureController, notch: todayNotch, droplet: indicators?.droplet, morning: morning, settings: { openSettings() })
                    #endif
                }
        }
        Settings { SuggestionsSettingsView(runtime: model.suggestions, displays: displays, account: model.account) }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updates.check() }
                    .disabled(!updates.canCheck)
            }
            CommandGroup(after: .appSettings) {
                Button("Copy MCP Config") { if let assistant { AssistantConnection.copy(assistant.configuration) } }
                    .disabled(assistant?.isInstalled != true)
                Button("Copy Claude Code Command") { if let assistant { AssistantConnection.copy(assistant.claudeCommand) } }
                    .disabled(assistant?.isInstalled != true)
            }
            CommandGroup(after: .newItem) {
                Button("Capture…") { captureController?.show() }
                    .keyboardShortcut("n", modifiers: .command)
                Button("Morning Review…") { morning?.show() }
                    .keyboardShortcut("m", modifiers: [.command, .option])
                Button("Refresh") { model.reload() }
                    .keyboardShortcut("r", modifiers: .command)
                Toggle("Show Today Chip", isOn: Binding(get: { showTodayChip }, set: { showTodayChip = $0; applyTodayChip() }))
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                Picker("Today Chip Style", selection: Binding(get: { todayChipStyle }, set: { todayChipStyle = $0; applyTodayChip() })) {
                    ForEach(TodayIndicatorStyle.allCases) { Text($0.label).tag($0.rawValue) }
                }
                NotchDisplayPicker(title: "Notch Display", displays: displays)
                    .disabled(todayChipStyle == TodayIndicatorStyle.floating.rawValue)
            }
        }
    }

    static let mainWindowID = "main"

    /// Bring the main window forward, reopening it if it was closed, then point it at a destination.
    private func showMainWindow(at destination: String?) {
        if let destination { model.requestedDestination = destination }
        NSApp.activate()
        // SwiftUI names the group's windows "<id>-AppWindow-<n>".
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix(Self.mainWindowID + "-") == true }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: Self.mainWindowID)
        }
    }

    /// One style shows at a time; "Show Today Chip" hides whichever is selected.
    private func applyTodayChip() { indicators?.apply() }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var tasks: [LekonTask] = []
    @Published var projects: [Project] = []
    @Published var contexts: [Context] = []
    @Published private(set) var proposals: [String: Proposal] = [:]
    @Published var today: TodaySnapshot?
    /// Unfinished commitments from the last day with any, by task id. `carryOver()` commits them to today, so Committed rows show a "Carried since" flag.
    @Published private(set) var carried: [String: CarriedTask] = [:]
    /// Tasks whose status is next action, the number the sidebar shows. Kept apart from `tasks` so the notch's poll can refresh it without a full reload.
    @Published private(set) var nextActionCount = 0
    @Published var availableContexts: Set<String> = [] { didSet { reload() } }
    @Published var error: String? { didSet { if let error, error != oldValue { LekonLog.app.error("\(error, privacy: .public)") } } }
    @Published var captureTitle = ""
    @Published var captureNotes = ""
    @Published var captureError: String? { didSet { if let captureError, captureError != oldValue { LekonLog.app.error("capture: \(captureError, privacy: .public)") } } }
    /// A sidebar destination asked for from outside the main window, such as a Glance tile. MainView takes it and clears it.
    @Published var requestedDestination: String?
    /// A task to open in the main window's editor, asked for from the morning window's Split. MainView takes it and clears it.
    @Published var requestedEdit: String?
    private var store: LekonStore?
    private var databaseURL = StoreLocation.defaultDatabaseURL
    private(set) var e2eRefusal: String?
    private let suggestionsConfiguration: (SuggestionsPreferences) -> ProposalEngine.Configuration
    private var inboxWatcher: Task<Void, Never>?
    private let watchInterval: Duration
    private(set) lazy var suggestions: SuggestionsRuntime = {
        let runtime = SuggestionsRuntime(store: { [unowned self] in try self.database() }, configuration: suggestionsConfiguration)
        runtime.didStart = { [weak self] in
            self?.enqueueUnproposed()
            self?.watchInbox()
        }
        runtime.didStop = { [weak self] in self?.stopWatchingInbox() }
        runtime.didStore = { [weak self] proposal in self?.refreshProposal(forTask: proposal.taskId) }
        return runtime
    }()
    private var suggestionsStarted = false
    /// Settings → Account and the sync loop. Sign-out's "Remove from this Mac", first sign-in's "Use the account's tasks" and every pull that
    /// changed rows change the store, so the windows reload after them.
    private(set) lazy var account: AccountModel = {
        let account = AccountModel.live(store: { [unowned self] in try self.database() })
        account.didChangeStore = { [weak self] in self?.reload() }
        account.sync?.suggestionsOn = { SuggestionsPreferences.load().choice != .off }
        account.sync?.turnOffSuggestions = { [weak self] in
            InstanceScope.current.defaults.set(SuggestionsChoice.off.rawValue, forKey: SuggestionsPreferences.choiceKey)
            guard let self else { return }
            Task { await self.suggestions.apply(.load()) }
        }
        return account
    }()

    /// At launch: a stored session starts syncing. An unconfigured build reads nothing and sends nothing.
    func startSync() {
        Task { await account.load() }
    }
    private let now: @Sendable () -> Date
    private let timeZone: TimeZone
    /// The local day carry-over last ran for. Day change, wake and launch all reach `carryOver()`, which runs at most once a day.
    private var carriedOverDay: String?
    private var dayWatchers: [(NotificationCenter, NSObjectProtocol)] = []

    init(databaseURL: URL? = nil, suggestionsConfiguration: @escaping (SuggestionsPreferences) -> ProposalEngine.Configuration = SuggestionsRuntime.defaultConfiguration, watchInterval: Duration = .seconds(2), now: @escaping @Sendable () -> Date = { Date() }, timeZone: TimeZone = .autoupdatingCurrent) {
        self.suggestionsConfiguration = suggestionsConfiguration
        self.watchInterval = watchInterval
        self.now = now; self.timeZone = timeZone
        if let databaseURL { self.databaseURL = databaseURL }
        #if DEBUG && canImport(E2EBridgeCore) && canImport(E2EBridgeAX)
        // Verified before anything opens the store, and the store opens the resolved path, so the bridge only ever sees the checked file.
        switch DatabaseIsolation.verify(environment: ProcessInfo.processInfo.environment) {
        case .success(let url): if databaseURL == nil { self.databaseURL = url }
        case .failure(let refusal): e2eRefusal = refusal.message
        }
        #else
        e2eRefusal = "bridge not compiled in"
        #endif
    }

    func database() throws -> LekonStore {
        if let store { return store }
        let opened = try LekonStore.open(databaseURL: databaseURL, now: now, timeZone: timeZone)
        store = opened
        return opened
    }

    func startSuggestions() {
        guard !suggestionsStarted else { return }
        suggestionsStarted = true
        let preferences = SuggestionsPreferences.load()
        Task { await suggestions.apply(preferences) }
    }

    private struct Snapshot: Sendable {
        var tasks: [LekonTask]
        var projects: [Project]
        var contexts: [Context]
        var today: TodaySnapshot
        var pending: [String: Proposal]
        var carried: [CarriedTask]
    }

    private nonisolated static func load(_ store: LekonStore, availableContexts: Set<String>) throws -> Snapshot {
        var loaded: [LekonTask] = []
        for status in TaskStatus.allCases {
            var query = TaskQuery(status: status, limit: 500)
            repeat {
                let page = try store.list(query)
                loaded.append(contentsOf: page.items)
                query.cursor = page.nextCursor
            } while query.cursor != nil
        }
        return Snapshot(
            tasks: loaded,
            projects: try store.projects(),
            contexts: try store.contexts(),
            today: try store.today(availableContexts: availableContexts),
            pending: Dictionary(try store.pendingProposals().map { ($0.taskId, $0) }, uniquingKeysWith: { _, latest in latest }),
            carried: try store.carried()
        )
    }

    private func apply(_ snapshot: Snapshot) {
        if proposals != snapshot.pending { proposals = snapshot.pending }
        tasks = snapshot.tasks
        projects = snapshot.projects
        contexts = snapshot.contexts
        today = snapshot.today
        setCarried(snapshot.carried)
        setNextActionCount(snapshot.tasks.count { $0.status == .nextAction })
        if error?.hasPrefix("Could not refresh Lekon.") == true { error = nil }
    }

    func reload() {
        carryOver()
        do { apply(try Self.load(try database(), availableContexts: availableContexts)) }
        catch { self.error = "Could not refresh Lekon. \(error.localizedDescription) Check the database location, then choose Retry." }
        enqueueUnproposed()
    }

    /// One indexed query, and nothing at all while Suggestions are off. The engine dedupes, so a repeat is harmless.
    func enqueueUnproposed() {
        guard suggestions.isOn, suggestions.isReady, let ids = try? database().inboxTaskIdsWithoutProposal(), !ids.isEmpty else { return }
        if Self.hasUnloaded(ids, known: Set(tasks.lazy.map(\.id))) { refreshInbox() }
        let runtime = suggestions
        Task { for id in ids { await runtime.enqueue(id) } }
    }

    nonisolated static func hasUnloaded(_ ids: [String], known: Set<String>) -> Bool { ids.contains { !known.contains($0) } }

    /// Runs whether or not the window is frontmost, because an assistant captures over MCP while Lekon sits in the background.
    var isWatchingInbox: Bool { inboxWatcher != nil }

    func stopWatchingInbox() {
        inboxWatcher?.cancel()
        inboxWatcher = nil
    }

    private func watchInbox() {
        guard inboxWatcher == nil else { return }
        let interval = watchInterval
        inboxWatcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let model = self else { return }
                model.enqueueUnproposed()
            }
        }
    }

    /// Reloads only the inbox rows and their proposals, so a capture made while the window sits behind another app shows up without the full reload that waits for activation.
    func refreshInbox() {
        guard let store = try? database() else { return }
        do {
            let inbox = try store.inboxTasks()
            let pending = Dictionary(try store.pendingProposals().map { ($0.taskId, $0) }, uniquingKeysWith: { _, latest in latest })
            let merged = inbox + tasks.filter { $0.status != .inbox }
            if merged != tasks { tasks = merged }
            if proposals != pending { proposals = pending }
        } catch {}
    }

    /// A stored proposal shows on its row without a full reload.
    func refreshProposal(forTask taskId: String) {
        if !tasks.contains(where: { $0.id == taskId }) { refreshInbox() }
        guard let current = try? database().proposal(forTask: taskId) else { return }
        if proposals[taskId] != current { proposals[taskId] = current }
    }

    /// Recomputes only Today. The MCP helper writes from another process, so the chip polls this instead of a full reload.
    func refreshToday() {
        do {
            let store = try database()
            if carryOver() { setCarried(try store.carried()) }
            setNextActionCount(try store.count(status: .nextAction))
            let snapshot = try store.today(availableContexts: availableContexts)
            // Publishing an unchanged snapshot every poll would re-render the main window's Today rows, which each hit the store.
            guard let current = today, current.day == snapshot.day, current.must == snapshot.must, current.committed == snapshot.committed, current.available == snapshot.available, current.committedTotal == snapshot.committedTotal, current.committedDone == snapshot.committedDone else { today = snapshot; return }
        }
        catch { self.error = "Could not refresh Lekon. \(error.localizedDescription) Check the database location, then choose Retry." }
    }

    /// Commits the last day's unfinished next actions to today, once per local day, before anything reads Today (decision 0004, amended).
    /// The store skips a task already committed or withdrawn today, so running again, or after the phone or MCP did, changes nothing. Returns true when it ran.
    @discardableResult
    func carryOver() -> Bool {
        let day = DateResolver(timeZone: timeZone).day(now())
        guard carriedOverDay != day else { return false }
        do {
            try database().carryOverToToday()
            carriedOverDay = day
            if error?.hasPrefix(Self.carryOverFailure) == true { error = nil }
            return true
        } catch {
            self.error = "\(Self.carryOverFailure) \(error.localizedDescription)"
            return false
        }
    }

    private static let carryOverFailure = "Could not carry unfinished tasks over to today."

    /// Midnight, a time zone change and wake from sleep refresh Today at once rather than on the next poll, so carried tasks appear when the day turns.
    func watchDayChanges() {
        guard dayWatchers.isEmpty else { return }
        let local = NotificationCenter.default, workspace = NSWorkspace.shared.notificationCenter
        for (center, name) in [(local, Notification.Name.NSCalendarDayChanged), (local, Notification.Name.NSSystemTimeZoneDidChange), (workspace, NSWorkspace.didWakeNotification)] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.refreshToday() } }
            dayWatchers.append((center, token))
        }
    }

    private func setCarried(_ list: [CarriedTask]) {
        let byId = Dictionary(list.map { ($0.task.id, $0) }, uniquingKeysWith: { first, _ in first })
        if carried != byId { carried = byId }
    }

    // Publishing an unchanged count every poll would re-render everything observing the model.
    private func setNextActionCount(_ count: Int) { if nextActionCount != count { nextActionCount = count } }

    @discardableResult
    func perform(_ operation: (LekonStore) throws -> Void) -> Bool {
        do { try operation(database()); error = nil; reload(); return true }
        catch { self.error = error.localizedDescription; return false }
    }

    func capture(title: String, notes: String? = nil) -> String? {
        do { _ = try database().capture(Capture(title: title, notes: notes)); reload(); return nil }
        catch { return error.localizedDescription }
    }

    func saveCapture() -> Bool {
        if let message = capture(title: captureTitle, notes: captureNotes.isEmpty ? nil : captureNotes) { captureError = message; return false }
        captureTitle = ""; captureNotes = ""; captureError = nil
        return true
    }

    /// Returns the message to show, or nil once filed. A proposal that is no longer pending after a failed accept went stale.
    @discardableResult
    func accept(_ proposal: Proposal, edits: ProposedClarification? = nil, notes: FieldChange<String> = .unchanged) -> String? {
        do {
            _ = try database().accept(proposalId: proposal.id, edits: edits, notes: notes)
            error = nil
            reload()
            return nil
        } catch {
            reload()
            let message = proposals[proposal.taskId]?.id == proposal.id ? error.localizedDescription : "This item changed after the suggestion was made, so nothing was filed."
            self.error = message
            return message
        }
    }

    func accept(_ proposal: Proposal, draft: ClarifyDraft) -> String? {
        guard case .clarify(let body) = proposal.body else { return "A question cannot be accepted. Clarify the task by hand." }
        do { return accept(proposal, edits: try draft.edits(note: body.note), notes: draft.notesChange(note: body.note)) }
        catch {
            self.error = error.localizedDescription
            return error.localizedDescription
        }
    }

    func dismiss(_ proposal: Proposal) {
        perform { try $0.dismiss(proposalId: proposal.id) }
    }

    func isCommitted(_ task: LekonTask) -> Bool {
        guard let detail = try? database().show(task.id) else { return false }
        let day = DateResolver().day(Date())
        return detail.commitments.contains { $0.localDay == day && $0.withdrawnAt == nil }
    }

    func projectTitle(_ id: String?) -> String? {
        guard let id else { return nil }
        return projects.first { $0.id == id }?.title ?? "Archived project"
    }
}

extension TaskStatus {
    var label: String {
        switch self {
        case .inbox: "Inbox"
        case .nextAction: "Next actions"
        case .waitingFor: "Waiting for"
        case .scheduled: "Scheduled"
        case .someday: "Someday"
        case .done: "Done"
        case .dropped: "Dropped"
        }
    }
    var symbol: String {
        switch self {
        case .inbox: "tray"
        case .nextAction: "arrow.right.circle"
        case .waitingFor: "hourglass"
        case .scheduled: "calendar"
        case .someday: "cloud"
        case .done: "checkmark.circle"
        case .dropped: "archivebox"
        }
    }
}

func dueText(_ due: Due?) -> String {
    guard let due else { return "" }
    if let day = due.day { return day }
    guard let instant = due.instant else { return "" }
    return instant.formatted(date: .abbreviated, time: .shortened)
}

func dueInput(_ due: Due?) -> String {
    guard let due else { return "" }
    if let day = due.day { return day }
    guard let instant = due.instant else { return "" }
    return ISO8601DateFormatter().string(from: instant)
}

#if DEBUG && canImport(E2EBridgeCore) && canImport(E2EBridgeAX)
@MainActor
enum E2EHost {
    private static var server: E2EBridgeServer?

    static func start(model: AppModel, capture: CaptureController?, notch: TodayNotchController?, droplet: TodayDropletController?, morning: MorningController?, settings: @escaping @MainActor () -> Void) {
        guard server == nil else { return }
        if let refusal = model.e2eRefusal {
            FileHandle.standardError.write(Data("E2E bridge not started: \(refusal)\n".utf8))
            return
        }
        // An accessory app never activates, so a harness run cannot take focus from whatever the user is typing in.
        NSApp.setActivationPolicy(.accessory)
        let bridge = E2EBridgeServer(driver: AppKitDebugBridge())
        // Carbon hotkeys fire only from system-level key events, which the bridge's in-process key synthesis never produces.
        bridge.registry.register("lekon.capture.show") { _ in
            for _ in 0..<2 {
                await MainActor.run { capture?.show() }
                for _ in 0..<20 {
                    if await MainActor.run(body: { capture?.isKey == true }) { return .object([:]) }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
            throw E2EOpError(code: "invalid_state", message: "the capture bar did not become the key window")
        }
        // Menu-style Pickers expose every option as the same identifier, and key events on the main window would activate the app, so the clarify card and the sidebar are driven by ops.
        bridge.registry.register("lekon.navigate") { args in
            guard let destination = args?["destination"]?.stringValue else { throw E2EOpError(code: "invalid_args", message: "destination is required") }
            guard ["today", "search", "projects", "contexts"].contains(destination) || TaskStatus(rawValue: destination) != nil else {
                throw E2EOpError(code: "invalid_args", message: "unknown destination \(destination)")
            }
            await MainActor.run { NotificationCenter.default.post(name: .e2eNavigate, object: nil, userInfo: ["destination": destination]) }
            return .object([:])
        }
        bridge.registry.register("lekon.clarify.set") { args in
            guard let field = args?["field"]?.stringValue, let value = args?["value"]?.stringValue else { throw E2EOpError(code: "invalid_args", message: "field and value are required") }
            guard ["title", "status", "project", "due"].contains(field) else { throw E2EOpError(code: "invalid_args", message: "unknown clarify field \(field)") }
            if field == "status", TaskStatus(rawValue: value) == nil { throw E2EOpError(code: "invalid_args", message: "unknown status \(value)") }
            await MainActor.run { NotificationCenter.default.post(name: .e2eClarifySet, object: nil, userInfo: ["field": field, "value": value]) }
            return .object([:])
        }
        // Opening Glance takes a click on the notch, which would move the user's pointer.
        bridge.registry.register("lekon.glance.toggle") { _ in
            let open = await MainActor.run { () -> Bool in
                notch?.toggleGlance()
                return notch?.glance.isOpen ?? false
            }
            return .object(["open": .bool(open)])
        }
        // Hovering the notch would move the user's pointer, so the expanded list has its own route.
        bridge.registry.register("lekon.notch.toggle") { _ in
            let expanded = await MainActor.run { () -> Bool in
                notch?.press()
                return notch?.layout.expanded ?? false
            }
            return .object(["expanded": .bool(expanded)])
        }
        // Hovering the droplet would move the user's pointer too. Without "expanded" it toggles.
        bridge.registry.register("lekon.droplet.toggle") { args in
            let expanded = await MainActor.run { () -> Bool in
                if case .bool(let open)? = args?["expanded"] { droplet?.setExpanded(open) } else { droplet?.press() }
                return droplet?.layout.expanded ?? false
            }
            return .object(["expanded": .bool(expanded)])
        }
        // Dragging the droplet would move the user's pointer as well. A press, its moves and its release, at points on the droplet's display (top-left origin).
        bridge.registry.register("lekon.droplet.drag") { args in
            func number(_ value: E2EBridgeCore.JSONValue?) -> Double? {
                switch value { case .int(let int): Double(int); case .double(let double): double; default: nil }
            }
            guard let phase = args?["phase"]?.stringValue, let x = number(args?["x"]), let y = number(args?["y"]) else {
                throw E2EOpError(code: "invalid_args", message: "phase, x and y are required")
            }
            let point = CGPoint(x: x, y: y)
            return try await MainActor.run { () throws -> E2EBridgeCore.JSONValue in
                guard let droplet else { throw E2EOpError(code: "invalid_state", message: "no droplet") }
                switch phase {
                case "began":
                    guard let screen = TodayNotchController.indicatorScreen() else { throw E2EOpError(code: "invalid_state", message: "no screen") }
                    droplet.pressBegan(at: point, screen: TodayDropletController.metrics(screen))
                case "moved": droplet.pressMoved(to: point)
                case "ended": droplet.pressEnded(at: point)
                default: throw E2EOpError(code: "invalid_args", message: "phase is began, moved or ended")
                }
                return .object(["edge": .string(droplet.layout.edge.rawValue), "lifted": .bool(droplet.layout.lifted), "expanded": .bool(droplet.layout.expanded)])
            }
        }
        bridge.registry.register("lekon.droplet.bump") { _ in
            await MainActor.run { droplet?.bump() }
            return .object([:])
        }
        // Opens Settings without activating the app; the Glance and menu routes both bring Lekon forward.
        bridge.registry.register("lekon.settings.show") { _ in
            await MainActor.run { settings() }
            return .object([:])
        }
        // An isolated instance never opens the morning window by itself and has no menu bar for ⌥⌘M.
        bridge.registry.register("lekon.morning.show") { _ in
            await MainActor.run { morning?.show() }
            return .object([:])
        }
        // A real click would move the user's pointer, so the main window gets a synthesized one at an accessibility (top-left origin) screen point.
        // The mouse-up is queued before the mouse-down is sent: an AppKit control's mouse-down tracks until it dequeues a mouse-up, and would otherwise never return.
        bridge.registry.register("lekon.main.click") { args in
            func number(_ value: E2EBridgeCore.JSONValue?) -> Double? {
                switch value { case .int(let int): Double(int); case .double(let double): double; default: nil }
            }
            guard let x = number(args?["x"]), let y = number(args?["y"]) else { throw E2EOpError(code: "invalid_args", message: "x and y are required") }
            try await MainActor.run {
                guard let main = NSApp.windows.first(where: { $0.isVisible && $0.identifier?.rawValue.hasPrefix(LekonApplication.mainWindowID + "-") == true }),
                      let primary = NSScreen.screens.first else { throw E2EOpError(code: "invalid_state", message: "no main window") }
                let point = NSPoint(x: x, y: primary.frame.maxY - y)
                // A sheet takes the clicks inside it, as it would for the pointer.
                let window = main.attachedSheet.flatMap { $0.frame.contains(point) ? $0 : nil } ?? main
                let location = window.convertPoint(fromScreen: point)
                func event(_ type: NSEvent.EventType) -> NSEvent? {
                    NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                }
                guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { throw E2EOpError(code: "invalid_state", message: "could not make mouse events") }
                NSApp.postEvent(up, atStart: true)
                window.sendEvent(down)
                // A control's tracking loop dequeued the up; anything else gets it now, as a real click would.
                if let queued = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) { window.sendEvent(queued) }
            }
            return .object([:])
        }
        // Accessibility frames follow SwiftUI's layout, which is also where clicks land; this reports where AppKit draws the sidebar's list,
        // as the top of its scroll document in accessibility (top-left origin) screen points, so a test can check the two agree.
        bridge.registry.register("lekon.main.sidebar") { _ in
            let top = try await MainActor.run { () throws -> Double in
                guard let window = NSApp.windows.first(where: { $0.isVisible && $0.identifier?.rawValue.hasPrefix(LekonApplication.mainWindowID + "-") == true }),
                      let primary = NSScreen.screens.first, let root = window.contentView else { throw E2EOpError(code: "invalid_state", message: "no main window") }
                func scrollViews(_ view: NSView) -> [NSScrollView] { (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews) }
                // The sidebar is the leading column, so its scroll view is the one nearest the window's leading edge.
                guard let document = scrollViews(root).min(by: { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX })?.documentView
                else { throw E2EOpError(code: "invalid_state", message: "no sidebar list") }
                return primary.frame.maxY - window.convertToScreen(document.convert(document.bounds, to: nil)).maxY
            }
            return .object(["documentTop": .double(top)])
        }
        // Sync (docs/design/sync.md, phase 5), for the two-instance e2e run against the local stack. Typing into Settings would activate the app,
        // so sign-in, first sign-in's answer and Sync Now have ops. Debug builds pointed at the loopback stack only: they skip the CAPTCHA.
        bridge.registry.register("lekon.sync.signIn") { args in
            guard let email = args?["email"]?.stringValue, let password = args?["password"]?.stringValue else { throw E2EOpError(code: "invalid_args", message: "email and password are required") }
            let create = args?["create"]?.boolValue ?? false
            let result = await MainActor.run { () -> (Bool, String?) in (model.account.isConfigured && !model.account.needsCaptcha, model.account.error) }
            guard result.0 else { throw E2EOpError(code: "invalid_state", message: "sync is not configured for the local stack") }
            let done = await create
                ? model.account.signUp(email: email, password: password, noticeAccepted: true, captchaToken: nil)
                : model.account.signIn(email: email, password: password, captchaToken: nil)
            guard done else { throw E2EOpError(code: "invalid_state", message: await MainActor.run { model.account.error ?? "sign-in failed" }) }
            return .object(["setup": .string(await MainActor.run { String(describing: model.account.sync?.setup ?? .none) })])
        }
        bridge.registry.register("lekon.sync.choose") { args in
            guard let choice = args?["choice"]?.stringValue, ["merge", "replace"].contains(choice) else { throw E2EOpError(code: "invalid_args", message: "choice is merge or replace") }
            await model.account.sync?.join(choice == "merge" ? .merge : .replace)
            return .object(["setup": .string(await MainActor.run { String(describing: model.account.sync?.setup ?? .none) })])
        }
        bridge.registry.register("lekon.sync.now") { _ in
            guard let sync = await MainActor.run(body: { model.account.sync }) else { throw E2EOpError(code: "invalid_state", message: "no sync") }
            let status = await sync.syncNowAndWait()
            await MainActor.run { model.reload() }
            return .object(["phase": .string(status.map { String(describing: $0.phase) } ?? "none"), "pending": .int(status?.pending ?? -1),
                            "held": .int(status?.held.count ?? 0), "setup": .string(await MainActor.run { String(describing: sync.setup) })])
        }
        // Phase 6: the Realtime poke's state, and Delete Account (debug builds on the loopback stack only, which skip the CAPTCHA).
        bridge.registry.register("lekon.sync.state") { _ in
            await MainActor.run {
                let account: String = switch model.account.state { case .unconfigured: "unconfigured"; case .signedOut: "signedOut"; case .signedIn: "signedIn" }
                return .object(["account": .string(account), "phase": .string(model.account.sync?.status.map { String(describing: $0.phase) } ?? "none"),
                                "realtime": .bool(model.account.sync?.realtimeSubscribed ?? false), "running": .bool(model.account.sync?.isRunning ?? false),
                                "enabled": .bool(model.account.syncEnabled)])
            }
        }
        // Settings → Account's sync switch, as its toggle sets it.
        bridge.registry.register("lekon.sync.setEnabled") { args in
            guard let on = args?["on"]?.boolValue else { throw E2EOpError(code: "invalid_args", message: "on is required") }
            await model.account.setSyncEnabled(on)
            return .object(["enabled": .bool(await MainActor.run { model.account.syncEnabled })])
        }
        bridge.registry.register("lekon.sync.deleteAccount") { args in
            guard let password = args?["password"]?.stringValue else { throw E2EOpError(code: "invalid_args", message: "password is required") }
            guard await MainActor.run(body: { model.account.isConfigured && !model.account.needsCaptcha }) else {
                throw E2EOpError(code: "invalid_state", message: "sync is not configured for the local stack")
            }
            guard await model.account.deleteAccount(password: password, captchaToken: nil) else {
                throw E2EOpError(code: "invalid_state", message: await MainActor.run { model.account.error ?? "deletion failed" })
            }
            return await MainActor.run {
                model.reload()
                return .object(["status": .string(model.account.status ?? ""), "error": .string(model.account.error ?? "")])
            }
        }
        bridge.registry.register("lekon.task.complete") { args in
            guard let title = args?["title"]?.stringValue else { throw E2EOpError(code: "invalid_args", message: "title is required") }
            try await MainActor.run {
                let store = try model.database()
                guard let task = try store.list(TaskQuery(limit: 500)).items.first(where: { $0.title == title }) else { throw E2EOpError(code: "not_found", message: "no task titled \(title)") }
                if task.status == .inbox { _ = try store.clarify(task.id, as: Clarification(disposition: .nextAction, duplicates: .allow)) }
                _ = try store.complete(task.id)
                model.reload()
            }
            return .object([:])
        }
        // The Undo of the last quick capture result, as the notch's Undo button does.
        bridge.registry.register("lekon.capture.undo") { _ in
            let undone = await MainActor.run { () -> Bool in
                guard let quick = capture?.capture else { return false }
                quick.undo()
                if case .done(let result) = quick.notice { return result.undone }
                return false
            }
            guard undone else { throw E2EOpError(code: "invalid_state", message: "no quick capture to undo") }
            return .object([:])
        }
        bridge.registry.register("lekon.inbox.titles") { _ in
            let titles = try await MainActor.run { () throws -> [String] in
                let store = try model.database()
                var titles: [String] = []
                var query = TaskQuery(status: .inbox, limit: 500)
                repeat {
                    let page = try store.list(query)
                    titles.append(contentsOf: page.items.map(\.title))
                    query.cursor = page.nextCursor
                } while query.cursor != nil
                return titles
            }
            return try JSONValue(encoding: titles)
        }
        bridge.registry.register("lekon.task.find") { args in
            guard let title = args?["title"]?.stringValue else { throw E2EOpError(code: "invalid_args", message: "title is required") }
            let found = try await MainActor.run { () throws -> [String: String]? in
                let store = try model.database()
                for status in TaskStatus.allCases {
                    var query = TaskQuery(status: status, limit: 500)
                    repeat {
                        let page = try store.list(query)
                        if let task = page.items.first(where: { $0.title == title }) { return ["id": task.id, "status": task.status.rawValue] }
                        query.cursor = page.nextCursor
                    } while query.cursor != nil
                }
                return nil
            }
            guard let found else { throw E2EOpError(code: "not_found", message: "no task titled \(title)") }
            return try JSONValue(encoding: found)
        }
        do { try bridge.start() } catch { FileHandle.standardError.write(Data("E2E bridge failed to start: \(error)\n".utf8)); return }
        server = bridge
    }
}
#endif

extension Notification.Name {
    static let e2eNavigate = Notification.Name("lekon.e2e.navigate")
    static let e2eClarifySet = Notification.Name("lekon.e2e.clarify.set")
}
