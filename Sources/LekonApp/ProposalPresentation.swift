import Foundation
import LekonCore

enum ProposalSummary {
    static func listLabel(_ disposition: ProposedDisposition) -> String {
        switch disposition {
        case .nextAction: "Next action"
        case .scheduled: "Scheduled"
        case .waitingFor(let person): person.isEmpty ? "Waiting for" : "Waiting for \(person)"
        case .someday: "Someday"
        case .drop(let reason): reason.isEmpty ? "Drop" : "Drop: \(reason)"
        }
    }

    static func line(for proposal: ProposedClarification, projects: [Project], contexts: [Context]) -> String {
        var parts = [listLabel(proposal.disposition)]
        switch proposal.project {
        case .existing(let id): parts.append(projects.first { $0.id == id }?.title ?? "Archived project")
        case .create(let title): parts.append("New project \(title)")
        case nil: break
        }
        if let due = proposal.due { parts.append("Due \(dueLabel(due))") }
        let labels = proposal.contexts.map { context -> String in
            switch context {
            case .existing(let id): contexts.first { $0.id == id }?.label ?? "Archived context"
            case .create(let label): "\(label) (new)"
            }
        }
        if !labels.isEmpty { parts.append(labels.joined(separator: ", ")) }
        if case .nextAction(today: true) = proposal.disposition { parts.append("Today") }
        return parts.joined(separator: " · ")
    }

    static func dueLabel(_ due: String) -> String {
        guard due.contains("T"), let instant = instant(due) else { return due }
        return instant.formatted(date: .abbreviated, time: .shortened)
    }

    private static func instant(_ due: String) -> Date? {
        if let zoned = ISO8601DateFormatter().date(from: due) { return zoned }
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm"] {
            local.dateFormat = format
            if let date = local.date(from: due) { return date }
        }
        return nil
    }
}

enum SuggestedField: Hashable {
    case title, status, project, contexts, due, waiting, dropReason, today, estimate
}

/// The clarify card's field values. A card opened from a proposal starts with the proposal's values and a mark on each seeded field, and an edit clears that field's mark.
struct ClarifyDraft: Equatable {
    static let newProject = "__new__"

    var title: String
    var notes: String
    var status: String
    var project: String
    var newProjectTitle = ""
    var tags: Set<String>
    var newContexts: Set<String> = []
    var due: String
    var waiting: String
    var dropReason = ""
    var estimate: String
    var today = false
    private(set) var suggested: Set<SuggestedField> = []
    private let originalNotes: String
    private let originalProject: String
    private let originalTags: Set<String>
    private var seededProject: String?
    private var seededTags: Set<String> = []

    init(task: LekonTask) {
        title = task.title
        notes = task.notes ?? ""
        originalNotes = task.notes ?? ""
        originalProject = task.project ?? ""
        originalTags = Set(task.tags)
        status = task.status == .inbox ? "" : task.status.rawValue
        project = task.project ?? ""
        tags = Set(task.tags)
        due = dueInput(task.due)
        waiting = task.waitingOn ?? ""
        estimate = task.estimateMinutes.map(String.init) ?? ""
    }

    init(task: LekonTask, seededFrom proposal: ProposedClarification) {
        self.init(task: task)
        title = proposal.title
        suggested = [.title, .status]
        switch proposal.disposition {
        case .nextAction(let flag):
            status = TaskStatus.nextAction.rawValue
            today = flag
            if flag { suggested.insert(.today) }
        case .scheduled: status = TaskStatus.scheduled.rawValue
        case .waitingFor(let person):
            status = TaskStatus.waitingFor.rawValue
            waiting = person
            suggested.insert(.waiting)
        case .someday: status = TaskStatus.someday.rawValue
        case .drop(let reason):
            status = TaskStatus.dropped.rawValue
            dropReason = reason
            suggested.insert(.dropReason)
        }
        switch proposal.project {
        case .existing(let id): project = id; seededProject = id; suggested.insert(.project)
        case .create(let name): project = Self.newProject; newProjectTitle = name; suggested.insert(.project)
        case nil: break
        }
        for context in proposal.contexts {
            switch context {
            case .existing(let id): tags.insert(id); seededTags.insert(id)
            case .create(let label): newContexts.insert(label)
            }
        }
        if !proposal.contexts.isEmpty { suggested.insert(.contexts) }
        if let value = proposal.due { due = value; suggested.insert(.due) }
        if let minutes = proposal.estimateMinutes { estimate = String(minutes); suggested.insert(.estimate) }
    }

    /// Selections the card must keep showing even after the project or context was archived, so the user can remove them.
    func archivedTags(active: [Context]) -> [String] {
        originalTags.union(seededTags).subtracting(active.map(\.id)).sorted()
    }

    func archivedProject(active: [Project]) -> String? {
        [originalProject, seededProject ?? ""].first { id in !id.isEmpty && !active.contains { $0.id == id } }
    }

    var notesChanged: Bool { notes.trimmingCharacters(in: .whitespacesAndNewlines) != originalNotes.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The user's final notes, written by accept in the filing transaction: their text first, then the suggested note.
    func notesChange(note: String?) -> FieldChange<String> {
        guard notesChanged else { return .unchanged }
        return Self.joined(notes, note).map { .set($0) } ?? .clear
    }

    private static func joined(_ parts: String?...) -> String? {
        let kept = parts.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return kept.isEmpty ? nil : kept.joined(separator: "\n\n")
    }

    func isSuggested(_ field: SuggestedField) -> Bool { suggested.contains(field) }

    mutating func edited(_ field: SuggestedField) { suggested.remove(field) }

    func edits(note: String?) throws -> ProposedClarification {
        let disposition: ProposedDisposition
        switch TaskStatus(rawValue: status) {
        case .nextAction: disposition = .nextAction(today: today)
        case .scheduled: disposition = .scheduled
        case .waitingFor: disposition = .waitingFor(person: waiting)
        case .someday: disposition = .someday
        case .dropped: disposition = .drop(reason: dropReason)
        default: throw LekonError("Choose a disposition to clarify this item.")
        }
        let minutes: Int?
        if estimate.trimmingCharacters(in: .whitespaces).isEmpty { minutes = nil }
        else {
            guard let number = Int(estimate), number > 0 else { throw LekonError("Estimate must be a positive whole number of minutes, or blank.") }
            minutes = number
        }
        let proposedProject: ProposedProject? = project.isEmpty ? nil : project == Self.newProject ? .create(title: newProjectTitle) : .existing(id: project)
        let contexts = tags.sorted().map { ProposedContext.existing(id: $0) } + newContexts.sorted().map { ProposedContext.create(label: $0) }
        let trimmedDue = due.trimmingCharacters(in: .whitespacesAndNewlines)
        return ProposedClarification(title: title, disposition: disposition, project: proposedProject, contexts: contexts, due: trimmedDue.isEmpty ? nil : trimmedDue, estimateMinutes: minutes, note: note)
    }
}
