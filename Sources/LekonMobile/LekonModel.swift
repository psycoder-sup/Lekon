import Foundation
import Observation
import LekonCore

/// What every iPhone screen reads and the only thing that writes. All data goes through `LekonStore`, so a sync layer can sit behind the
/// store later without any screen changing: after it applies remote changes it only has to make the app call `reload()`.
@MainActor @Observable
public final class LekonModel {
    public private(set) var today: TodaySnapshot?
    /// Unfinished commitments from the last day with any, not yet added again today or skipped. Adding one commits it again, as the Mac's morning window does.
    public private(set) var carried: [CarriedTask] = []
    /// Every task except dropped ones, in capture order.
    public private(set) var tasks: [LekonTask] = []
    public private(set) var projects: [Project] = []
    public private(set) var contexts: [Context] = []
    /// Tasks committed to today, Must tasks included, so a row can offer Uncommit.
    public private(set) var committedToday: Set<String> = []
    public var error: String?

    @ObservationIgnored public let store: LekonStore
    @ObservationIgnored private let skips: CarriedSkips
    @ObservationIgnored private let dates: DateResolver
    @ObservationIgnored private let now: () -> Date

    public init(store: LekonStore, defaults: UserDefaults = .standard, timeZone: TimeZone = .autoupdatingCurrent, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.skips = CarriedSkips(defaults: defaults)
        self.dates = DateResolver(timeZone: timeZone)
        self.now = now
    }

    public var day: String { dates.day(now()) }

    public func reload() {
        do {
            let snapshot = try store.today()
            let day = day
            var committed = Set(snapshot.committed.map(\.id))
            // Today lists a committed task that is also due under Must only, so look its commitment up.
            for task in snapshot.must where task.status == .nextAction || task.status == .done {
                if try store.show(task.id).commitments.contains(where: { $0.localDay == day && $0.withdrawnAt == nil }) { committed.insert(task.id) }
            }
            let skipped = skips.skipped(on: day)
            tasks = try store.tasks(with: [.inbox, .nextAction, .waitingFor, .scheduled, .someday, .done])
            projects = try store.projects()
            contexts = try store.contexts()
            carried = try store.carried().filter { !committed.contains($0.task.id) && !skipped.contains($0.task.id) }
            committedToday = committed
            today = snapshot
        } catch {
            self.error = "Could not read Lekon. \(error.localizedDescription)"
        }
    }

    // MARK: Reads

    public var inbox: [LekonTask] { tasks.filter { $0.status == .inbox } }

    /// One bucket. Done shows the most recently finished first.
    public func tasks(in status: TaskStatus) -> [LekonTask] {
        let matching = tasks.filter { $0.status == status }
        guard status == .done else { return matching }
        return matching.sorted { ($0.completedAt ?? $0.updatedAt) > ($1.completedAt ?? $1.updatedAt) }
    }

    public func activeTasks(inProject id: String) -> [LekonTask] {
        tasks.filter { $0.project == id && $0.status.isActive }
    }

    /// A project with no next action has stalled: nothing moves it forward.
    public func isStalled(_ project: Project) -> Bool {
        !tasks.contains { $0.project == project.id && $0.status == .nextAction }
    }

    public func projectTitle(_ id: String?) -> String? {
        guard let id else { return nil }
        return projects.first { $0.id == id }?.title ?? "Archived project"
    }

    public func contextLabel(_ id: String) -> String {
        contexts.first { $0.id == id }?.label ?? "Archived context"
    }

    public func isMust(_ task: LekonTask) -> Bool { today?.must.contains { $0.id == task.id } ?? false }

    public func isCommitted(_ task: LekonTask) -> Bool { committedToday.contains(task.id) }

    /// Must and committed tasks not yet done.
    public var remainingToday: Int {
        guard let today else { return 0 }
        return (today.must + today.committed).filter { $0.status != .done }.count
    }

    public func task(_ id: String) -> LekonTask? { tasks.first { $0.id == id } }

    /// "since Mon", or "since Mon · 3rd day" once a task has been carried more than once, worded as the Mac's morning window words it.
    public func carriedFlag(_ item: CarriedTask) -> String {
        guard let since = try? dates.date(item.since) else { return "" }
        let days = dates.calendar.dateComponents([.day], from: since, to: dates.calendar.startOfDay(for: now())).day ?? 0
        var style = Date.FormatStyle.dateTime
        style.timeZone = dates.timeZone
        let label = days < 7 ? since.formatted(style.weekday(.abbreviated)) : since.formatted(style.month(.abbreviated).day())
        return item.day >= 3 ? "since \(label) · \(Self.ordinal(item.day)) day" : "since \(label)"
    }

    static func ordinal(_ n: Int) -> String {
        let suffix = (11...13).contains(n % 100) ? "th" : [1: "st", 2: "nd", 3: "rd"][n % 10] ?? "th"
        return "\(n)\(suffix)"
    }

    // MARK: Writes

    /// Runs one store operation, then reloads. A failure lands in `error` for the screen's banner.
    @discardableResult
    public func perform(_ operation: (LekonStore) throws -> Void) -> Bool {
        do {
            try operation(store)
            error = nil
            reload()
            return true
        } catch {
            self.error = error.localizedDescription
            reload()
            return false
        }
    }

    /// Plain capture to Inbox. Blank text is ignored rather than reported, since the field is simply empty.
    @discardableResult
    public func capture(_ title: String) -> Bool {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        return perform { _ = try $0.capture(Capture(title: clean)) }
    }

    @discardableResult public func complete(_ id: String) -> Bool { perform { _ = try $0.complete(id) } }
    @discardableResult public func commit(_ id: String) -> Bool { perform { _ = try $0.commitToday(id) } }
    @discardableResult public func uncommit(_ id: String) -> Bool { perform { _ = try $0.uncommitToday(id) } }

    @discardableResult
    public func toggleCommit(_ task: LekonTask) -> Bool { isCommitted(task) ? uncommit(task.id) : commit(task.id) }

    /// Hides a carried task for the rest of today without touching the store, like Skip in the Mac's morning window.
    public func skipCarried(_ id: String) {
        skips.skip(id, on: day)
        reload()
    }

    @discardableResult
    public func createProject(_ title: String) -> Bool { perform { _ = try $0.saveProject(title: title) } }
    @discardableResult
    public func renameProject(_ id: String, to title: String) -> Bool { perform { _ = try $0.saveProject(id: id, title: title) } }
    @discardableResult
    public func archiveProject(_ id: String) -> Bool { perform { try $0.archiveProject(id) } }

    /// Saves a task draft. Returns the error message for the task screen to show, or nil once it is saved.
    public func save(_ draft: TaskDraft) -> String? {
        do {
            try draft.save(to: store)
            error = nil
            reload()
            return nil
        } catch {
            reload()
            return error.localizedDescription
        }
    }
}

/// The carried tasks the user skipped today. A record for another day reads as empty, so skips expire at the day rollover.
struct CarriedSkips {
    static let key = "carriedSkips"
    private struct Record: Codable { var day: String; var ids: [String] }
    let defaults: UserDefaults

    func skipped(on day: String) -> Set<String> {
        guard let data = defaults.data(forKey: Self.key), let record = try? JSONDecoder().decode(Record.self, from: data), record.day == day else { return [] }
        return Set(record.ids)
    }

    func skip(_ id: String, on day: String) {
        let ids = skipped(on: day).union([id]).sorted()
        if let data = try? JSONEncoder().encode(Record(day: day, ids: ids)) { defaults.set(data, forKey: Self.key) }
    }
}

extension TaskStatus {
    public var label: String {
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

    /// A short name for a segmented control.
    public var shortLabel: String {
        switch self {
        case .nextAction: "Next"
        case .waitingFor: "Waiting"
        default: label
        }
    }

    public var symbol: String {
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
