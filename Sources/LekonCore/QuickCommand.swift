import Foundation
import GRDB

/// Where a task made by a quick capture command lands.
public enum CommandBucket: String, Codable, CaseIterable, Sendable {
    case inbox, nextAction = "next_action", scheduled, waitingFor = "waiting_for", someday
    public var status: TaskStatus {
        switch self {
        case .inbox: .inbox
        case .nextAction: .nextAction
        case .scheduled: .scheduled
        case .waitingFor: .waitingFor
        case .someday: .someday
        }
    }
}

/// A listed project by id, or a new one by title. Several steps naming the same new title share one project.
public enum CommandProject: Equatable, Sendable { case existing(String), create(String) }

public struct CommandNewTask: Equatable, Sendable {
    public var title: String
    public var notes: String?
    public var bucket: CommandBucket
    public var project: CommandProject?
    public var contexts: [String]
    public var due: String?
    public var waitingOn: String?
    public var estimateMinutes: Int?
    public var today: Bool
    public init(title: String, notes: String? = nil, bucket: CommandBucket, project: CommandProject? = nil, contexts: [String] = [], due: String? = nil, waitingOn: String? = nil, estimateMinutes: Int? = nil, today: Bool = false) {
        self.title = title; self.notes = notes; self.bucket = bucket; self.project = project; self.contexts = contexts; self.due = due; self.waitingOn = waitingOn; self.estimateMinutes = estimateMinutes; self.today = today
    }
}

/// Fields a command changes on an existing task. Nil leaves a field as it is.
public struct CommandEdit: Equatable, Sendable {
    public var title: String?
    public var bucket: CommandBucket?
    public var project: CommandProject?
    public var due: String?
    public var waitingOn: String?
    public var estimateMinutes: Int?
    public init(title: String? = nil, bucket: CommandBucket? = nil, project: CommandProject? = nil, due: String? = nil, waitingOn: String? = nil, estimateMinutes: Int? = nil) {
        self.title = title; self.bucket = bucket; self.project = project; self.due = due; self.waitingOn = waitingOn; self.estimateMinutes = estimateMinutes
    }
    public var isEmpty: Bool { self == CommandEdit() }
}

/// One Lekon operation a quick capture command asks for. The list is closed: nothing outside it can run.
public enum CommandStep: Equatable, Sendable {
    case capture(title: String, notes: String?)
    case createTask(CommandNewTask)
    case editTask(id: String, CommandEdit)
    case complete(id: String)
    case commitToday(id: String)
    case uncommitToday(id: String)
    case dropTask(id: String)
    case createProject(title: String)
    case renameProject(id: String, title: String)
    case archiveProject(id: String)

    /// Steps Undo cannot fully hide from the user's history, or that remove something from view, ask first.
    public var isDestructive: Bool {
        switch self {
        case .dropTask, .archiveProject: true
        default: false
        }
    }

    /// The existing task this step changes, if any.
    public var existingTask: String? {
        switch self {
        case .editTask(let id, _), .complete(let id), .commitToday(let id), .uncommitToday(let id), .dropTask(let id): id
        default: nil
        }
    }
}

public struct CommandPlan: Equatable, Sendable {
    /// A plan that changes more existing tasks than this asks first.
    public static let bulkLimit = 3
    public var steps: [CommandStep]
    public init(steps: [CommandStep]) { self.steps = steps }
    public var isEmpty: Bool { steps.isEmpty }
    public var changedTaskCount: Int { Set(steps.compactMap(\.existingTask)).count }
    public var isBulk: Bool { changedTaskCount > Self.bulkLimit }
    public var needsConfirmation: Bool { isBulk || steps.contains(where: \.isDestructive) }
}

/// What one step did, for the summary the capture bar shows.
public struct CommandApplied: Equatable, Sendable {
    public enum Kind: String, Sendable { case captured, created, edited, completed, committed, uncommitted, dropped, projectCreated, projectRenamed, projectArchived }
    public var kind: Kind
    public var title: String
    public var status: TaskStatus?
    public var projectTitle: String?
    public var due: Due?
    public var previousTitle: String?
}

/// Everything needed to put the store back as it was before a plan ran.
public struct CommandUndo: Equatable, Sendable {
    var createdTasks: [String] = []
    var createdProjects: [String] = []
    var tasksBefore: [LekonTask] = []
    var commitmentsBefore: [String: [Commitment]] = [:]
    var projectsBefore: [Project] = []
    var tasksAfter: [String: Date] = [:]
    var commitmentsAfter: [String: [Commitment]] = [:]
    var projectsAfter: [Project] = []
}

public struct CommandReceipt: Equatable, Sendable {
    public var applied: [CommandApplied]
    public var undo: CommandUndo
}

/// The submission was already settled, by an earlier apply or by recovery after a restart.
public struct CommandAlreadySettled: Error, LocalizedError, Equatable, Sendable {
    public var errorDescription: String? { "This capture was already saved." }
}

/// The plan ran without changing anything, for example a project that already exists.
public struct CommandChangedNothing: Error, LocalizedError, Equatable, Sendable {
    public var errorDescription: String? { "That changed nothing." }
}

extension LekonStore {
    /// Runs every step in one transaction, so a step the store refuses leaves nothing half done.
    /// With a `reference`, the transaction also records that submission as settled, so recovering it after a restart never saves it twice.
    /// A plan that changes nothing throws `CommandChangedNothing` and writes nothing.
    public func apply(_ plan: CommandPlan, reference: String? = nil, text: String? = nil) throws -> CommandReceipt {
        guard !plan.isEmpty else { throw CommandChangedNothing() }
        return try write { db in
            if let reference, try isSettled(db, reference) { throw CommandAlreadySettled() }
            let run = CommandRun(store: self, db: db)
            for step in plan.steps { try run.perform(step) }
            guard !run.applied.isEmpty else { throw CommandChangedNothing() }
            if let reference {
                try db.execute(sql: "INSERT INTO capture_requests(source,client_ref,title,notes,task_id) VALUES (?,?,?,NULL,?)", arguments: [origin, reference, text ?? "", run.undo.createdTasks.first])
            }
            return try run.receipt()
        }
    }

    /// Whether a quick capture submission was already applied or saved.
    public func isSettled(reference: String) throws -> Bool { try pool.read { try isSettled($0, reference) } }

    private func isSettled(_ db: Database, _ reference: String) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM capture_requests WHERE source = ? AND client_ref = ?)", arguments: [origin, reference]) == true
    }

    /// Puts back every task, commitment, and project a plan touched, and removes what it created, in one transaction.
    /// Refuses when a touched task changed afterwards, so Undo never overwrites the user's later edit.
    public func undo(_ undo: CommandUndo) throws {
        try write { db in
            for (id, after) in undo.tasksAfter {
                guard let current = try? load(db, id) else { continue }
                guard current.updatedAt == after, try CommandRun.commitments(db, id) == undo.commitmentsAfter[id] ?? [] else { throw LekonError("Undo is no longer possible: “\(current.title)” changed after this was done.") }
            }
            for after in undo.projectsAfter {
                guard let current = try CommandRun.project(db, after.id), current == after else { throw LekonError("Undo is no longer possible: the project “\(after.title)” changed after this was done.") }
            }
            let touched = Set(undo.createdTasks + undo.tasksBefore.map(\.id))
            for id in undo.createdProjects {
                let users = try String.fetchAll(db, sql: "SELECT id FROM tasks WHERE project = ?", arguments: [id])
                guard users.allSatisfy(touched.contains) else { throw LekonError("Undo is no longer possible: a project it created is now in use.") }
            }
            for task in undo.tasksBefore {
                try persist(db, task)
                // Only the rows that differ are written back, so commitments the plan left alone keep their sync clocks.
                let before = undo.commitmentsBefore[task.id] ?? [], current = try CommandRun.commitments(db, task.id)
                for row in current where !before.contains(where: { $0.localDay == row.localDay }) {
                    try db.execute(sql: "DELETE FROM commitments WHERE task_id = ? AND local_day = ?", arguments: [row.taskId, row.localDay])
                }
                for row in before where !current.contains(row) {
                    try db.execute(sql: "INSERT INTO commitments(task_id,local_day,time_zone,committed_at,withdrawn_at,completed_at) VALUES (?,?,?,?,?,?) ON CONFLICT(task_id,local_day) DO UPDATE SET time_zone=excluded.time_zone,committed_at=excluded.committed_at,withdrawn_at=excluded.withdrawn_at,completed_at=excluded.completed_at", arguments: [row.taskId, row.localDay, row.timeZone, row.committedAt.timeIntervalSince1970, row.withdrawnAt?.timeIntervalSince1970, row.completedAt?.timeIntervalSince1970])
                }
            }
            for id in undo.createdTasks {
                for table in ["proposals", "task_contexts", "commitments"] { try db.execute(sql: "DELETE FROM \(table) WHERE task_id = ?", arguments: [id]) }
                // The submission stays settled after Undo, so a restart never brings the text back.
                try db.execute(sql: "UPDATE capture_requests SET task_id = NULL WHERE task_id = ?", arguments: [id])
                try db.execute(sql: "UPDATE tasks SET merged_into = NULL WHERE merged_into = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM tasks WHERE id = ?", arguments: [id])
            }
            for project in undo.projectsBefore {
                try db.execute(sql: "UPDATE projects SET title = ?, archived = ? WHERE id = ?", arguments: [project.title, project.archived, project.id])
            }
            for id in undo.createdProjects {
                if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM tasks WHERE project = ?)", arguments: [id]) == true {
                    try db.execute(sql: "UPDATE projects SET archived = 1 WHERE id = ?", arguments: [id])
                } else {
                    try db.execute(sql: "DELETE FROM projects WHERE id = ?", arguments: [id])
                }
            }
        }
    }
}

private final class CommandRun {
    let store: LekonStore
    let db: Database
    var undo = CommandUndo()
    var applied: [CommandApplied] = []
    var newProjects: [String: String] = [:]
    var touched: [String] = []

    init(store: LekonStore, db: Database) { self.store = store; self.db = db }

    func perform(_ step: CommandStep) throws {
        switch step {
        case .capture(let title, let notes):
            let task = try store.insertCapture(db, Capture(title: title, notes: notes))
            created(task)
            record(.captured, task)
        case .createTask(let new):
            let task = try create(new)
            record(.created, task)
        case .editTask(let id, let edit):
            try remember(id)
            var patch = TaskPatch(title: edit.title, status: edit.bucket?.status)
            if let project = edit.project { patch.project = .set(.existing(try projectId(project))) }
            if let due = edit.due { patch.due = .set(due) }
            if let person = edit.waitingOn { patch.waitingOn = .set(person) }
            if let estimate = edit.estimateMinutes { patch.estimateMinutes = .set(estimate) }
            let before = try store.load(db, id)
            let task = try store.applyUpdate(db, id, patch, allowingInbox: true)
            record(.edited, task, previousTitle: before.title != task.title ? before.title : nil)
        case .complete(let id):
            try remember(id)
            record(.completed, try store.applyComplete(db, id))
        case .commitToday(let id):
            try remember(id)
            record(.committed, try store.applyCommitToday(db, id))
        case .uncommitToday(let id):
            try remember(id)
            record(.uncommitted, try store.applyUncommitToday(db, id))
        case .dropTask(let id):
            try remember(id)
            record(.dropped, try store.applyUpdate(db, id, TaskPatch(status: .dropped), allowingInbox: true))
        case .createProject(let title):
            let created = undo.createdProjects.count
            let id = try projectId(.create(title))
            // A project with that title already exists, so nothing was created and nothing is reported.
            guard undo.createdProjects.count > created else { return }
            applied.append(CommandApplied(kind: .projectCreated, title: try projectTitle(id) ?? title))
        case .renameProject(let id, let title):
            let before = try rememberProject(id)
            let project = try store.applySaveProject(db, id: id, title: title)
            applied.append(CommandApplied(kind: .projectRenamed, title: project.title, previousTitle: before.title))
        case .archiveProject(let id):
            _ = try rememberProject(id)
            applied.append(CommandApplied(kind: .projectArchived, title: try store.applyArchiveProject(db, id).title))
        }
    }

    private func create(_ new: CommandNewTask) throws -> LekonTask {
        let captured = try store.insertCapture(db, Capture(title: new.title, notes: new.notes))
        created(captured)
        let disposition: Disposition
        switch new.bucket {
        case .inbox: return captured
        case .nextAction: disposition = .nextAction
        case .someday: disposition = .someday
        case .waitingFor: disposition = .waitingFor(new.waitingOn ?? "")
        case .scheduled: disposition = .scheduled(new.due ?? "")
        }
        let project = try new.project.map { ProjectSelection.existing(try projectId($0)) }
        let clarification = Clarification(disposition: disposition, project: project, tags: new.contexts, due: new.bucket == .scheduled ? nil : new.due, estimateMinutes: new.estimateMinutes, duplicates: .allow)
        let task = try store.applyClarification(db, captured.id, clarification)
        if new.today, new.bucket == .nextAction { _ = try store.applyCommitToday(db, task.id) }
        return task
    }

    private func created(_ task: LekonTask) {
        undo.createdTasks.append(task.id)
        touched.append(task.id)
    }

    private func remember(_ id: String) throws {
        guard !touched.contains(id) else { return }
        undo.tasksBefore.append(try store.load(db, id))
        undo.commitmentsBefore[id] = try Self.commitments(db, id)
        touched.append(id)
    }

    static func commitments(_ db: Database, _ id: String) throws -> [Commitment] {
        try Row.fetchAll(db, sql: "SELECT * FROM commitments WHERE task_id = ? ORDER BY local_day", arguments: [id]).map { row in
            Commitment(taskId: row["task_id"], localDay: row["local_day"], timeZone: row["time_zone"], committedAt: Date(timeIntervalSince1970: row["committed_at"]), withdrawnAt: (row["withdrawn_at"] as Double?).map(Date.init(timeIntervalSince1970:)), completedAt: (row["completed_at"] as Double?).map(Date.init(timeIntervalSince1970:)))
        }
    }

    static func project(_ db: Database, _ id: String) throws -> Project? {
        try Row.fetchOne(db, sql: "SELECT * FROM projects WHERE id = ?", arguments: [id]).map { Project(id: $0["id"], title: $0["title"], archived: $0["archived"]) }
    }

    private func rememberProject(_ id: String) throws -> Project {
        guard let project = try Self.project(db, id) else { throw LekonError("Project not found.") }
        if !undo.projectsBefore.contains(where: { $0.id == id }), !undo.createdProjects.contains(id) { undo.projectsBefore.append(project) }
        return project
    }

    private func projectId(_ project: CommandProject) throws -> String {
        switch project {
        case .existing(let id):
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM projects WHERE id = ? AND archived = 0)", arguments: [id]) == true else { throw LekonError("Unknown project.") }
            return id
        case .create(let title):
            let key = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let id = newProjects[key] { return id }
            if let id = try String.fetchOne(db, sql: "SELECT id FROM projects WHERE archived = 0 AND title = ? COLLATE NOCASE", arguments: [title.trimmingCharacters(in: .whitespacesAndNewlines)]) {
                newProjects[key] = id
                return id
            }
            let project = try store.applySaveProject(db, id: nil, title: title)
            undo.createdProjects.append(project.id)
            newProjects[key] = project.id
            return project.id
        }
    }

    private func projectTitle(_ id: String?) throws -> String? {
        guard let id else { return nil }
        return try String.fetchOne(db, sql: "SELECT title FROM projects WHERE id = ?", arguments: [id])
    }

    private func record(_ kind: CommandApplied.Kind, _ task: LekonTask, previousTitle: String? = nil) {
        applied.append(CommandApplied(kind: kind, title: task.title, status: task.status, projectTitle: (try? projectTitle(task.project)) ?? nil, due: task.due, previousTitle: previousTitle))
    }

    func receipt() throws -> CommandReceipt {
        for id in touched {
            undo.tasksAfter[id] = try store.load(db, id).updatedAt
            undo.commitmentsAfter[id] = try Self.commitments(db, id)
        }
        undo.projectsAfter = try (undo.projectsBefore.map(\.id) + undo.createdProjects).compactMap { try Self.project(db, $0) }
        return CommandReceipt(applied: applied, undo: undo)
    }
}
