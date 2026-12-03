import Foundation
import LekonCore

/// The task screen's editable copy of one task. Saving turns it into a `Clarification` for an inbox item or a `TaskPatch` for a clarified one,
/// the same two store calls the Mac task editor makes, so both apps file work by the same rules.
public struct TaskDraft: Equatable, Sendable {
    /// The project picker's "new project" choice. Project ids are lowercase UUIDs, so this never collides with one.
    public static let newProject = "new-project"

    public let original: LekonTask
    public var title: String
    public var notes: String
    /// Nil until the user picks a disposition for an inbox item.
    public var status: TaskStatus?
    public var waitingOn: String
    /// Empty for no project, a project id, or `newProject`.
    public var project: String
    public var newProjectTitle = ""
    public var hasDue: Bool
    public var dueDate: Date
    public var dueHasTime: Bool
    public var estimate: String
    public var tags: Set<String>

    private let timeZone: TimeZone

    public init(task: LekonTask, now: Date = Date(), timeZone: TimeZone = .autoupdatingCurrent) {
        original = task
        self.timeZone = timeZone
        title = task.title
        notes = task.notes ?? ""
        status = task.status == .inbox ? nil : task.status
        waitingOn = task.waitingOn ?? ""
        project = task.project ?? ""
        estimate = task.estimateMinutes.map(String.init) ?? ""
        tags = Set(task.tags)
        let dates = DateResolver(timeZone: timeZone)
        if let instant = task.due?.instant {
            hasDue = true; dueDate = instant; dueHasTime = true
        } else if let day = task.due?.day, let date = try? dates.date(day) {
            hasDue = true; dueDate = date; dueHasTime = false
        } else {
            hasDue = false; dueDate = dates.calendar.startOfDay(for: now); dueHasTime = false
        }
    }

    public var isInbox: Bool { original.status == .inbox }

    /// An inbox item can only be clarified into an active bucket; a clarified task can also be finished or dropped.
    public var statusChoices: [TaskStatus] {
        isInbox ? [.nextAction, .waitingFor, .scheduled, .someday] : [.nextAction, .waitingFor, .scheduled, .someday, .done, .dropped]
    }

    /// The due value in the store's input format: a local day, or an RFC3339 time with the zone's offset.
    public var dueInput: String? {
        guard hasDue else { return nil }
        if !dueHasTime { return DateResolver(timeZone: timeZone).day(dueDate) }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: dueDate)
    }

    /// Writes the draft in one store call. Refuses when the task changed since the draft was made, so an edit from the Mac or an assistant is never overwritten.
    @discardableResult
    public func save(to store: LekonStore) throws -> LekonTask {
        guard try store.show(original.id).task.updatedAt == original.updatedAt else {
            throw LekonError("This task changed somewhere else while you were editing. Close it and open it again to see the latest version.")
        }
        let estimateValue: Int?
        let trimmedEstimate = estimate.trimmingCharacters(in: .whitespaces)
        if trimmedEstimate.isEmpty { estimateValue = nil } else {
            guard let number = Int(trimmedEstimate), number > 0 else { throw LekonError("Estimate must be a positive whole number of minutes, or blank.") }
            estimateValue = number
        }
        guard let status else { throw LekonError("Choose what this is before you save it.") }
        if status == .scheduled && !hasDue { throw LekonError("Scheduled needs a due date.") }
        if status == .waitingFor && waitingOn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw LekonError("Say who you are waiting on.") }
        if project == Self.newProject && newProjectTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw LekonError("Name the new project.") }
        let projectValue: ProjectSelection? = project.isEmpty ? nil : project == Self.newProject ? .create(newProjectTitle) : .existing(project)
        let due = dueInput
        if isInbox {
            let disposition: Disposition
            switch status {
            case .nextAction: disposition = .nextAction
            case .waitingFor: disposition = .waitingFor(waitingOn)
            case .scheduled: disposition = .scheduled(due ?? "")
            case .someday: disposition = .someday
            default: throw LekonError("Choose what this is before you save it.")
            }
            var clarification = Clarification(title: title, disposition: disposition, project: projectValue, tags: Array(tags), due: due, estimateMinutes: estimateValue, duplicates: .allow)
            clarification.notes = notes.isEmpty ? .clear : .set(notes)
            return try store.clarify(original.id, as: clarification)
        }
        var patch = TaskPatch(title: title, status: status)
        patch.notes = notes.isEmpty ? .clear : .set(notes)
        if project != (original.project ?? "") { patch.project = projectValue.map { .set($0) } ?? .clear }
        if tags != Set(original.tags) { patch.tags = .set(Array(tags)) }
        if due != TaskDraft(task: original, timeZone: timeZone).dueInput { patch.due = due.map { .set($0) } ?? .clear }
        patch.waitingOn = status == .waitingFor ? .set(waitingOn) : .clear
        patch.estimateMinutes = estimateValue.map { .set($0) } ?? .clear
        return try store.update(original.id, with: patch)
    }
}
