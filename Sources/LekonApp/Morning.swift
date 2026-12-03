import AppKit
import Combine
import Foundation
import SwiftUI
import LekonAgent
import LekonCore

/// What the morning window remembers for one local day. A record for another day reads as empty, so skips and cached picks expire at the day rollover.
struct MorningDay: Codable, Equatable {
    var day: String
    var shown = false
    var finished = false
    var skipped: [String] = []
    var picks: [MorningPick]?
    var pickedBy: String?
}

struct MorningJournal {
    static let key = "morningDay"
    let defaults: UserDefaults

    func load(day: String) -> MorningDay {
        guard let data = defaults.data(forKey: Self.key), let stored = try? JSONDecoder().decode(MorningDay.self, from: data), stored.day == day else { return MorningDay(day: day) }
        return stored
    }

    func save(_ record: MorningDay) {
        if let data = try? JSONEncoder().encode(record) { defaults.set(data, forKey: Self.key) }
    }

    func update(day: String, _ change: (inout MorningDay) -> Void) {
        var record = load(day: day)
        change(&record)
        save(record)
    }
}

/// Opens the window at most once a day, on the first unlock or launch at or after `cutoffHour`.
struct MorningSchedule {
    static let enabledKey = "morningOnUnlock"
    static let cutoffKey = "morningCutoffHour"
    static let defaultCutoff = 5
    let journal: MorningJournal
    let dates: DateResolver
    let cutoffHour: Int

    /// True once per day, and records it, so a second unlock that day stays quiet.
    func claim(at now: Date) -> Bool {
        guard dates.calendar.component(.hour, from: now) >= cutoffHour else { return false }
        let day = dates.day(now)
        guard !journal.load(day: day).shown else { return false }
        journal.update(day: day) { $0.shown = true }
        return true
    }
}

enum MorningRowState: Equatable { case pending, added, skipped }

/// The morning window's data: Must rows and the carried-over note read from the store, picks from the agent, skips from the journal.
/// Carried tasks are already on Today (`AppModel.carryOver`), so the window only lists them. Adding a pick goes through `LekonStore.commitToday`, the same path as the Today view; the agent never writes.
@MainActor
final class MorningModel: ObservableObject {
    enum Picks: Equatable {
        case idle
        case waiting(since: Date)
        case ready([MorningPick])
        case failed(String)
        case unavailable(String)
    }

    @Published private(set) var day = ""
    @Published private(set) var must: [LekonTask] = []
    /// What carry-over put on Today and is still there: tasks the user since removed or finished drop out.
    @Published private(set) var carried: [CarriedTask] = []
    @Published private(set) var picks: Picks = .idle
    @Published private(set) var pickTasks: [String: LekonTask] = [:]
    @Published private(set) var committed: Set<String> = []
    @Published private(set) var skipped: Set<String> = []
    @Published private(set) var todayMinutes = 0
    @Published private(set) var todayCount = 0
    @Published private(set) var agentName = "The agent"
    @Published var error: String?

    private let app: AppModel
    private let journal: MorningJournal
    private let now: () -> Date
    private var request: Task<Void, Never>?
    private var availabilityWatch: AnyCancellable?

    init(app: AppModel, journal: MorningJournal, now: @escaping () -> Date = Date.init) {
        self.app = app; self.journal = journal; self.now = now
    }

    /// Off, or an engine whose first availability probe has finished.
    private var runtimeKnown: Bool { runtime.settled && (!runtime.isOn || runtime.availability != nil) }

    private var dates: DateResolver { DateResolver(timeZone: .autoupdatingCurrent) }
    private var runtime: SuggestionsRuntime { app.suggestions }

    func load() {
        let stamp = now()
        day = dates.day(stamp)
        let record = journal.load(day: day)
        skipped = Set(record.skipped)
        app.carryOver()
        do {
            let store = try app.database()
            refreshToday(store)
            carried = try store.carried().filter { committed.contains($0.task.id) }
        } catch { self.error = "Could not read Today. \(error.localizedDescription)" }
        if let cached = record.picks {
            agentName = record.pickedBy ?? agentName
            show(cached)
        } else if case .waiting = picks {} else {
            fetchPicks()
        }
    }

    private func refreshToday(_ store: LekonStore) {
        guard let today = try? store.today() else { return }
        must = today.must
        committed = Set(today.committed.map(\.id))
        todayCount = today.must.count + today.committed.count
        todayMinutes = (today.must + today.committed).compactMap(\.estimateMinutes).reduce(0, +)
    }

    /// Picks whose task has since left next actions are dropped rather than offered.
    private func show(_ list: [MorningPick]) {
        let store = try? app.database()
        var tasks: [String: LekonTask] = [:]
        for pick in list { if let task = try? store?.show(pick.taskId).task, task.status == .nextAction { tasks[pick.taskId] = task } }
        pickTasks = tasks
        picks = .ready(list.filter { tasks[$0.taskId] != nil })
    }

    var hasAnything: Bool {
        if !must.isEmpty || !carried.isEmpty { return true }
        if case .ready(let list) = picks { return !list.isEmpty }
        return false
    }

    /// Retry passes `force`, which drops today's cached answer.
    func fetchPicks(force: Bool = false) {
        if force { journal.update(day: day) { $0.picks = nil } }
        request?.cancel()
        availabilityWatch = nil
        guard runtimeKnown else {
            agentName = runtime.agentName
            picks = .waiting(since: now())
            // At launch the engine starts in a later task; retry once the runtime has decided Off or reported availability.
            availabilityWatch = runtime.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self, self.runtimeKnown else { return }
                self.availabilityWatch = nil
                self.fetchPicks(force: force)
            }
            return
        }
        guard runtime.isOn else {
            picks = .unavailable("Daily picks need Claude Code or Codex. Turn one on in Settings; Must and carried items work without it.")
            return
        }
        guard runtime.isReady else {
            picks = .unavailable(Self.unavailableText(runtime.availability))
            return
        }
        agentName = runtime.agentName
        picks = .waiting(since: now())
        let requestedDay = day
        request = Task { [weak self, runtime] in
            let outcome: Result<[MorningPick], Error>
            do { outcome = .success(try await runtime.suggestToday()) } catch { outcome = .failure(error) }
            guard !Task.isCancelled, let self, self.day == requestedDay else { return }
            self.received(outcome)
        }
    }

    private func received(_ outcome: Result<[MorningPick], Error>) {
        agentName = runtime.agentName
        switch outcome {
        case .success(let list):
            journal.update(day: day) { $0.picks = list; $0.pickedBy = runtime.agentName }
            show(list)
        case .failure(ProposalEngine.SuggestError.superseded): break
        case .failure(ProposalEngine.SuggestError.unavailable(let availability)): picks = .unavailable(Self.unavailableText(availability))
        case .failure(ProposalEngine.SuggestError.rateLimited(let until)): picks = .failed("\(agentName) is rate limited until \(until.formatted(date: .omitted, time: .shortened)).")
        case .failure(ProposalEngine.MorningFailure.timedOut): picks = .failed("\(agentName) took too long to answer.")
        case .failure(ProposalEngine.MorningFailure.failed(let reason)): picks = .failed(reason.isEmpty ? "\(agentName) stopped before it answered." : reason)
        case .failure(let error): picks = .failed(error.localizedDescription)
        }
    }

    static func unavailableText(_ availability: AgentAvailability?) -> String {
        switch availability {
        case .notInstalled, nil: "No AI agent found. Must and carried items still work. Install Claude Code or Codex for daily picks with reasons."
        case .notSignedIn: "The agent is not signed in. Sign in from Terminal, then choose Retry."
        case .unsupportedVersion(let version): "This agent version (\(version)) is too old for picks. Update it, then choose Retry."
        case .failed(let message): message
        case .ready: ""
        }
    }

    func state(of id: String) -> MorningRowState {
        if committed.contains(id) { return .added }
        if skipped.contains(id) { return .skipped }
        return .pending
    }

    /// Only picks wait for a decision; carried tasks are already on Today.
    var offeredIDs: [String] {
        if case .ready(let list) = picks { return list.map(\.taskId) }
        return []
    }

    var counts: (added: Int, skipped: Int, left: Int) {
        let states = offeredIDs.map(state(of:))
        return (states.count { $0 == .added }, states.count { $0 == .skipped }, states.count { $0 == .pending })
    }

    func add(_ id: String) {
        mutate { _ = try $0.commitToday(id) }
    }

    /// Undo of an add withdraws today's commitment, the same as Uncommit in Today.
    func undoAdd(_ id: String) {
        mutate { _ = try $0.uncommitToday(id) }
    }

    private func mutate(_ change: (LekonStore) throws -> Void) {
        do {
            let store = try app.database()
            try change(store)
            refreshToday(store)
            app.refreshToday()
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func skip(_ id: String) { setSkipped(skipped.union([id])) }
    func undoSkip(_ id: String) { setSkipped(skipped.subtracting([id])) }
    func skipRest() { setSkipped(skipped.union(offeredIDs.filter { state(of: $0) == .pending })) }

    private func setSkipped(_ value: Set<String>) {
        skipped = value
        journal.update(day: day) { $0.skipped = value.sorted() }
    }

    func finish() { journal.update(day: day) { $0.finished = true } }

    /// Still worth reopening from the notch: not finished today, and some row still waits for a decision.
    var isPending: Bool { !journal.load(day: dates.day(now())).finished && counts.left > 0 }
}

/// Owns the morning window and decides when it opens by itself.
@MainActor
final class MorningController {
    let model: MorningModel
    var openMain: (String?) -> Void = { _ in }
    var openSettings: () -> Void = {}
    private var window: NSWindow?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private let defaults: UserDefaults

    init(app: AppModel, defaults: UserDefaults = InstanceScope.current.defaults) {
        self.defaults = defaults
        model = MorningModel(app: app, journal: MorningJournal(defaults: defaults))
    }

    private var schedule: MorningSchedule {
        let cutoff = defaults.object(forKey: MorningSchedule.cutoffKey) as? Int ?? MorningSchedule.defaultCutoff
        return MorningSchedule(journal: MorningJournal(defaults: defaults), dates: DateResolver(timeZone: .autoupdatingCurrent), cutoffHour: cutoff)
    }

    private var enabled: Bool { defaults.object(forKey: MorningSchedule.enabledKey) as? Bool ?? true }

    /// Unlock, wake and launch all count as the morning's first open; the schedule lets only the first one through each day.
    func startWatching() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        for (center, name) in [(workspace, NSWorkspace.sessionDidBecomeActiveNotification), (workspace, NSWorkspace.screensDidWakeNotification), (distributed, Notification.Name("com.apple.screenIsUnlocked"))] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.morningCheck() } }
            observers.append((center, token))
        }
        morningCheck()
    }

    func morningCheck() {
        guard enabled, !InstanceScope.current.isolated, schedule.claim(at: Date()) else { return }
        model.load()
        if case .waiting = model.picks {} else if !model.hasAnything { return }
        show()
    }

    /// The notch's sun opens the window while the morning still has rows to decide; otherwise it opens Glance.
    func openIfPending() -> Bool {
        model.load()
        guard model.isPending else { return false }
        show()
        return true
    }

    func show() {
        model.load()
        if window == nil {
            let height = min(940, (NSScreen.main?.visibleFrame.height ?? 800) - 60)
            let created = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: height), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            created.titlebarAppearsTransparent = true
            created.titleVisibility = .hidden
            created.title = "Good morning"
            created.isReleasedWhenClosed = false
            created.identifier = NSUserInterfaceItemIdentifier("morning")
            created.contentView = NSHostingView(rootView: MorningView(model: model, actions: MorningActions(
                openToday: { [weak self] in self?.openToday() },
                edit: { [weak self] id in self?.edit(id) },
                settings: { [weak self] in self?.openSettings() }
            )))
            created.center()
            window = created
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    private func openToday() {
        model.finish()
        window?.close()
        openMain("today")
    }

    private func edit(_ id: String) {
        openMain("today")
        model.requestEdit(id)
    }
}

extension MorningModel {
    func requestEdit(_ id: String) { app.requestedEdit = id }
}
