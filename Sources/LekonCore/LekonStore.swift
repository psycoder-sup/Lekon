import Foundation
import Darwin
import GRDB

public enum ProposalSave: Equatable, Sendable { case saved(Proposal), stale, notNeeded }

/// The database carries migrations this build does not know, so a newer Lekon has changed its schema. Writing with the older rules could damage it.
public struct NewerSchemaError: Error, LocalizedError, Equatable, Sendable {
    public let unknownMigrations: [String]
    public var errorDescription: String? {
        "This Lekon database was upgraded by a newer version of Lekon (schema \(unknownMigrations.joined(separator: ", "))), and this older version cannot safely use it. Nothing was changed. Update Lekon to the latest version, quit every older copy, then reconnect your assistant so it starts the updated helper."
    }
}

public final class LekonStore: @unchecked Sendable {
    let pool: DatabasePool
    private let knownMigrations: Set<String>
    let origin: String
    let now: @Sendable () -> Date
    let dates: DateResolver

    public static func open(databaseURL: URL = StoreLocation.defaultDatabaseURL, origin: String = "mac_app", now: @escaping @Sendable () -> Date = { Date() }, timeZone: TimeZone = .autoupdatingCurrent) throws -> LekonStore {
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockPath = databaseURL.path + ".startup.lock"
        let descriptor = Darwin.open(lockPath, O_CREAT | O_RDWR, mode_t(0o600))
        guard descriptor >= 0 else { throw LekonError("Could not open the database startup lock. Check the database folder permissions.") }
        defer { Darwin.close(descriptor) }
        let deadline = Date().addingTimeInterval(10)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EAGAIN else { throw LekonError("Could not lock database startup. Check the database folder permissions.") }
            guard Date() < deadline else { throw LekonError("Another Lekon process is still opening this database. Try again shortly.") }
            Thread.sleep(forTimeInterval: 0.025)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try LekonStore(databaseURL: databaseURL, origin: origin, now: now, timeZone: timeZone)
    }
    private init(databaseURL: URL, origin: String, now: @escaping @Sendable () -> Date, timeZone: TimeZone) throws {
        self.origin = origin; self.now = now; self.dates = DateResolver(timeZone: timeZone)
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var config = Configuration()
        config.busyMode = .timeout(10)
        config.foreignKeysEnabled = true
        let clock = SyncBookkeeping.clockFunction(now: now)
        config.prepareDatabase { $0.add(function: clock) }
        pool = try DatabasePool(path: databaseURL.path, configuration: config)
        let migrator = Self.migrator()
        knownMigrations = Set(migrator.migrations)
        // Checked before migrating, so an older build never adds its own migrations on top of a newer schema. The caller holds the startup lock.
        try pool.read { [knownMigrations] in try Self.refuseNewerSchema($0, known: knownMigrations) }
        try migrator.migrate(pool)
    }
    static func migrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE projects (id TEXT PRIMARY KEY, title TEXT NOT NULL COLLATE NOCASE, archived INTEGER NOT NULL DEFAULT 0);
                CREATE TABLE contexts (id TEXT PRIMARY KEY, label TEXT NOT NULL COLLATE NOCASE UNIQUE, archived INTEGER NOT NULL DEFAULT 0);
                CREATE TABLE tasks (
                    seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE,
                    title TEXT NOT NULL CHECK(length(trim(title)) > 0), notes TEXT,
                    status TEXT NOT NULL CHECK(status IN ('inbox','next_action','waiting_for','scheduled','someday','done','dropped')),
                    project TEXT REFERENCES projects(id), due_day TEXT, due_at REAL, due_timezone TEXT,
                    waiting_on TEXT, waiting_since REAL, estimate_minutes INTEGER CHECK(estimate_minutes > 0),
                    source TEXT NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL, completed_at REAL, dropped_at REAL,
                    CHECK(due_day IS NULL OR due_at IS NULL),
                    CHECK(status != 'waiting_for' OR (waiting_on IS NOT NULL AND length(trim(waiting_on)) > 0)),
                    CHECK(status != 'scheduled' OR due_day IS NOT NULL OR due_at IS NOT NULL)
                );
                CREATE TABLE task_contexts (task_id TEXT REFERENCES tasks(id), context_id TEXT REFERENCES contexts(id), PRIMARY KEY(task_id,context_id));
                CREATE TABLE commitments (task_id TEXT REFERENCES tasks(id), local_day TEXT, time_zone TEXT NOT NULL, committed_at REAL NOT NULL, withdrawn_at REAL, completed_at REAL, PRIMARY KEY(task_id,local_day));
                CREATE TABLE capture_requests (source TEXT, client_ref TEXT, title TEXT NOT NULL, notes TEXT, task_id TEXT REFERENCES tasks(id), PRIMARY KEY(source,client_ref));
                CREATE INDEX tasks_status ON tasks(status,seq);
                CREATE INDEX tasks_project ON tasks(project);
                CREATE INDEX commitments_day ON commitments(local_day,withdrawn_at);
                """)
        }
        migrator.registerMigration("v2") { db in
            try db.execute(sql: "ALTER TABLE tasks ADD COLUMN merged_into TEXT REFERENCES tasks(id)")
        }
        migrator.registerMigration("v3") { db in
            try db.execute(sql: """
                CREATE TABLE proposals (id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES tasks(id), task_updated_at REAL NOT NULL, body TEXT NOT NULL, agent TEXT NOT NULL, model TEXT NOT NULL, state TEXT NOT NULL CHECK(state IN ('pending','accepted','dismissed','stale')), created_at REAL NOT NULL);
                CREATE UNIQUE INDEX proposals_one_pending ON proposals(task_id) WHERE state = 'pending';
                """)
        }
        migrator.registerMigration("v4") { db in
            try db.execute(sql: "CREATE INDEX proposals_task ON proposals(task_id, state)")
        }
        migrator.registerMigration("v5") { try SyncBookkeeping.migrate($0) }
        migrator.registerMigration("v6") { try SyncBookkeeping.migrateV6($0) }
        migrator.registerMigration("v7") { try SyncBookkeeping.migrateV7($0) }
        return migrator
    }
    static func refuseNewerSchema(_ db: Database, known: Set<String>) throws {
        guard try db.tableExists("grdb_migrations") else { return }
        let unknown = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations").filter { !known.contains($0) }.sorted()
        guard unknown.isEmpty else { throw NewerSchemaError(unknownMigrations: unknown) }
    }
    /// Every mutation goes through here. A helper can outlive an app update, so the schema is checked again inside each write transaction.
    func write<T>(_ updates: (Database) throws -> T) throws -> T {
        try pool.write { db in
            try Self.refuseNewerSchema(db, known: knownMigrations)
            return try updates(db)
        }
    }
    func text(_ value: String, field: String) throws -> String {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw LekonError("\(field) cannot be empty.") }
        return clean
    }
    func load(_ db: Database, _ id: String) throws -> LekonTask {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM tasks WHERE id = ?", arguments: [id]) else { throw LekonError("Task not found. Use list or search to find its id.") }
        return try task(db, row)
    }
    private func task(_ db: Database, _ row: Row) throws -> LekonTask {
        let id: String = row["id"]
        let dueDay: String? = row["due_day"], dueAt: Double? = row["due_at"]
        let zone: String? = row["due_timezone"]
        func date(_ column: String) -> Date? { (row[column] as Double?).map(Date.init(timeIntervalSince1970:)) }
        return LekonTask(id: id, title: row["title"], notes: row["notes"], status: TaskStatus(rawValue: row["status"])!, project: row["project"], projectTitle: try String.fetchOne(db, sql: "SELECT title FROM projects WHERE id = ?", arguments: [row["project"] as String?]), tags: try String.fetchAll(db, sql: "SELECT context_id FROM task_contexts WHERE task_id = ? ORDER BY context_id", arguments: [id]), due: dueDay != nil || dueAt != nil ? Due(day: dueDay, instant: dueAt.map(Date.init(timeIntervalSince1970:)), timeZone: zone ?? dates.timeZone.identifier) : nil, waitingOn: row["waiting_on"], waitingSince: date("waiting_since"), estimateMinutes: row["estimate_minutes"], source: row["source"], createdAt: date("created_at")!, updatedAt: date("updated_at")!, completedAt: date("completed_at"), droppedAt: date("dropped_at"), mergedInto: row["merged_into"])
    }
    private func all(_ db: Database) throws -> [(Int64, LekonTask)] {
        try Row.fetchAll(db, sql: "SELECT * FROM tasks ORDER BY seq").map { (row: Row) in (row["seq"], try task(db, row)) }
    }
    func persist(_ db: Database, _ task: LekonTask) throws {
        try db.execute(sql: """
            INSERT INTO tasks(id,title,notes,status,project,due_day,due_at,due_timezone,waiting_on,waiting_since,estimate_minutes,source,created_at,updated_at,completed_at,dropped_at,merged_into)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET title=excluded.title,notes=excluded.notes,status=excluded.status,project=excluded.project,due_day=excluded.due_day,due_at=excluded.due_at,due_timezone=excluded.due_timezone,waiting_on=excluded.waiting_on,waiting_since=excluded.waiting_since,estimate_minutes=excluded.estimate_minutes,updated_at=excluded.updated_at,completed_at=excluded.completed_at,dropped_at=excluded.dropped_at,merged_into=excluded.merged_into
            """, arguments: [task.id,task.title,task.notes,task.status.rawValue,task.project,task.due?.day,task.due?.instant?.timeIntervalSince1970,task.due?.timeZone,task.waitingOn,task.waitingSince?.timeIntervalSince1970,task.estimateMinutes,task.source,task.createdAt.timeIntervalSince1970,task.updatedAt.timeIntervalSince1970,task.completedAt?.timeIntervalSince1970,task.droppedAt?.timeIntervalSince1970,task.mergedInto])
        // Only the difference is written, so an edit that keeps the tags leaves their sync clocks alone.
        let stored = Set(try String.fetchAll(db, sql: "SELECT context_id FROM task_contexts WHERE task_id = ?", arguments: [task.id])), wanted = Set(task.tags)
        for tag in stored.subtracting(wanted).sorted() { try db.execute(sql: "DELETE FROM task_contexts WHERE task_id = ? AND context_id = ?", arguments: [task.id,tag]) }
        for tag in wanted.subtracting(stored).sorted() { try db.execute(sql: "INSERT INTO task_contexts VALUES (?,?)", arguments: [task.id,tag]) }
        try db.execute(sql: "UPDATE proposals SET state = 'stale' WHERE task_id = ? AND state = 'pending' AND (? != 'inbox' OR task_updated_at != ?)", arguments: [task.id,task.status.rawValue,task.updatedAt.timeIntervalSince1970])
    }
    private func resolveProject(_ db: Database, _ selection: ProjectSelection) throws -> String {
        switch selection {
        case .existing(let value):
            let rows = try Row.fetchAll(db, sql: "SELECT id FROM projects WHERE archived = 0 AND (id = ? OR title = ? COLLATE NOCASE)", arguments: [value,value])
            guard rows.count == 1 else { throw LekonError("Unknown or ambiguous project. Read lekon://projects and use its id.") }
            return rows[0]["id"]
        case .create(let title):
            let id = UUID().uuidString.lowercased()
            try db.execute(sql: "INSERT INTO projects(id,title) VALUES (?,?)", arguments: [id,try text(title,field: "Project title")])
            return id
        }
    }
    private func resolveTags(_ db: Database, _ tags: [String]) throws -> [String] {
        try Set(tags.map { value in
            let rows = try Row.fetchAll(db, sql: "SELECT id FROM contexts WHERE archived = 0 AND (id = ? OR label = ? COLLATE NOCASE)", arguments: [value,value])
            guard rows.count == 1 else { throw LekonError("Unknown context '\(value)'. Read lekon://contexts and use a context id or label.") }
            return rows[0]["id"] as String
        }).sorted()
    }
    private func validate(_ task: LekonTask) throws {
        if task.status == .waitingFor && (task.waitingOn?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) { throw LekonError("waiting_for requires waiting_on. Who is this blocked on?") }
        if task.status == .scheduled && task.due == nil { throw LekonError("scheduled requires due. Supply a date or time.") }
        if let estimate = task.estimateMinutes, estimate <= 0 { throw LekonError("estimate_minutes must be a positive integer.") }
    }
    public func capture(_ input: Capture) throws -> LekonTask { try write { try insertCapture($0, input) } }
    func insertCapture(_ db: Database, _ input: Capture) throws -> LekonTask {
        let title = try text(input.title,field: "Title")
        if let reference = input.clientReference {
            _ = try text(reference,field: "client_ref")
            if let row = try Row.fetchOne(db, sql: "SELECT * FROM capture_requests WHERE source = ? AND client_ref = ?", arguments: [origin,reference]) {
                guard (row["title"] as String) == title, (row["notes"] as String?) == input.notes else { throw LekonError("client_ref was already used for a different capture. Reuse its original title and notes or choose a new client_ref.") }
                return try load(db,row["task_id"])
            }
        }
        let stamp = now()
        let result = LekonTask(id: UUID().uuidString.lowercased(), title: title, notes: input.notes, status: .inbox, project: nil, tags: [], due: nil, waitingOn: nil, waitingSince: nil, estimateMinutes: nil, source: origin, createdAt: stamp, updatedAt: stamp, completedAt: nil, droppedAt: nil)
        try persist(db,result)
        if let reference = input.clientReference { try db.execute(sql: "INSERT INTO capture_requests VALUES (?,?,?,?,?)", arguments: [origin,reference,title,input.notes,result.id]) }
        return result
    }
    public func clarify(_ id: String, as input: Clarification) throws -> LekonTask { try write { try applyClarification($0, id, input) } }
    func applyClarification(_ db: Database, _ id: String, _ input: Clarification) throws -> LekonTask {
        var result = try load(db,id)
        guard result.status == .inbox else { throw LekonError("Only inbox tasks can be clarified. Use update to edit an already clarified task.") }
        if let title = input.title { result.title = try text(title,field: "Title") }
        if input.duplicates == .refuse { try refuseDuplicates(db,of: result) }
        let stamp = now()
        switch input.notes { case .unchanged: break; case .clear: result.notes = nil; case .set(let value): result.notes = value }
        result.project = try input.project.map { try resolveProject(db,$0) }
        result.tags = try resolveTags(db,input.tags)
        result.due = try input.due.map { try dates.resolve($0,now: stamp) }
        result.estimateMinutes = input.estimateMinutes
        switch input.disposition {
        case .nextAction: result.status = .nextAction
        case .someday: result.status = .someday
        case .waitingFor(let person): result.status = .waitingFor; result.waitingOn = try text(person,field: "waiting_on"); result.waitingSince = stamp
        case .scheduled(let due): result.status = .scheduled; result.due = try dates.resolve(due,now: stamp)
        }
        result.updatedAt = stamp
        try validate(result); try persist(db,result); return try load(db,id)
    }
    private struct DuplicateCandidate: Encodable { var id: String; var title: String; var status: TaskStatus; var projectTitle: String?; var due: Due? }
    private func refuseDuplicates(_ db: Database, of task: LekonTask) throws {
        let matches = try all(db).map(\.1).filter { $0.id != task.id && $0.status.isActive }.map { ($0, TitleSimilarity.score(task.title,$0.title)) }
            .filter { $0.1 > TitleSimilarity.duplicateThreshold }.sorted { $0.1 > $1.1 }.map(\.0)
        guard !matches.isEmpty else { return }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase; encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let candidates = String(decoding: try encoder.encode(matches.map { DuplicateCandidate(id: $0.id,title: $0.title,status: $0.status,projectTitle: $0.projectTitle,due: $0.due) }), as: UTF8.self)
        throw LekonError("Nothing was clarified: '\(task.title)' looks like existing active work. Candidates: \(candidates). Show these to the user and ask whether this is the same work. If it is, call merge with id \(task.id) and into set to the matching candidate's id. If it is different work, call clarify again with confirm_distinct: true. Do not choose for the user.")
    }
    public func update(_ id: String, with patch: TaskPatch) throws -> LekonTask { try write { try applyUpdate($0, id, patch, allowingInbox: false) } }
    func applyUpdate(_ db: Database, _ id: String, _ patch: TaskPatch, allowingInbox: Bool) throws -> LekonTask {
        var result = try load(db,id)
        guard allowingInbox || result.status != .inbox else { throw LekonError("This task is still in inbox. Use clarify to decide its next action.") }
        if let status = patch.status, status == .inbox { throw LekonError("update cannot return a task to inbox. Choose a clarified status.") }
        let stamp = now(), previousStatus = result.status, previousWaitingOn = result.waitingOn
        if let title = patch.title { result.title = try text(title,field: "Title") }
        if let status = patch.status { result.status = status }
        switch patch.notes { case .unchanged: break; case .clear: result.notes = nil; case .set(let value): result.notes = value }
        switch patch.project { case .unchanged: break; case .clear: result.project = nil; case .set(let value): result.project = try resolveProject(db,value) }
        switch patch.tags { case .unchanged: break; case .clear: result.tags = []; case .set(let value): result.tags = try resolveTags(db,value) }
        switch patch.due { case .unchanged: break; case .clear: result.due = nil; case .set(let value): result.due = try dates.resolve(value,now: stamp) }
        switch patch.waitingOn { case .unchanged: break; case .clear: result.waitingOn = nil; case .set(let value): result.waitingOn = try text(value,field: "waiting_on") }
        switch patch.estimateMinutes { case .unchanged: break; case .clear: result.estimateMinutes = nil; case .set(let value): result.estimateMinutes = value }
        if result.status == .waitingFor && (previousStatus != .waitingFor || previousWaitingOn != result.waitingOn) { result.waitingSince = stamp }
        if result.status != .waitingFor { result.waitingSince = nil; result.waitingOn = nil }
        if result.status == .done && previousStatus != .done { result.completedAt = stamp; try recordCompletion(db,id,stamp) }
        if result.status != .done {
            result.completedAt = nil
            if previousStatus == .done {
                try db.execute(sql: "UPDATE commitments SET completed_at = NULL WHERE task_id = ? AND local_day = ?", arguments: [id,dates.day(stamp)])
            }
        }
        if result.status == .dropped && previousStatus != .dropped { result.droppedAt = stamp }
        if result.status != .dropped { result.droppedAt = nil; result.mergedInto = nil }
        if result != (try load(db,id)) { result.updatedAt = stamp }
        try validate(result); try persist(db,result); return try load(db,id)
    }
    public func merge(_ sourceId: String, into targetId: String) throws -> MergeResult {
        try write { db in
            guard sourceId != targetId else { throw LekonError("A task cannot be merged into itself. Pass the duplicate as id and the task to keep as into.") }
            var source = try load(db,sourceId), target = try load(db,targetId)
            if let inactive = [source,target].first(where: { !$0.status.isActive }) { throw LekonError("Only active tasks can be merged; '\(inactive.title)' is already \(inactive.status.rawValue). Use show to check both ids.") }
            let stamp = now()
            let carried = [source.title != target.title ? "Merged from: \(source.title)" : nil, source.notes].compactMap { $0 }.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if !carried.isEmpty { target.notes = [target.notes, carried.joined(separator: "\n")].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n") }
            target.updatedAt = stamp
            source.status = .dropped; source.droppedAt = stamp; source.updatedAt = stamp; source.mergedInto = target.id
            try persist(db,target); try persist(db,source)
            try db.execute(sql: "UPDATE commitments SET withdrawn_at = COALESCE(withdrawn_at,?) WHERE task_id = ? AND local_day = ? AND completed_at IS NULL", arguments: [stamp.timeIntervalSince1970,sourceId,dates.day(stamp)])
            return MergeResult(task: try load(db,targetId), merged: try load(db,sourceId))
        }
    }
    private func recordCompletion(_ db: Database, _ id: String, _ stamp: Date) throws {
        try db.execute(sql: "UPDATE commitments SET completed_at = COALESCE(completed_at,?) WHERE task_id = ? AND local_day = ? AND withdrawn_at IS NULL", arguments: [stamp.timeIntervalSince1970,id,dates.day(stamp)])
    }
    public func complete(_ id: String) throws -> LekonTask { try write { try applyComplete($0, id) } }
    func applyComplete(_ db: Database, _ id: String) throws -> LekonTask {
        var result = try load(db,id)
        if result.status == .done { return result }
        guard result.status != .dropped else { throw LekonError("This task was dropped. Use update to reactivate it before completing it.") }
        let stamp = now(); result.status = .done; result.completedAt = stamp; result.updatedAt = stamp
        try recordCompletion(db,id,stamp); try persist(db,result); return result
    }
    public func commitToday(_ id: String) throws -> LekonTask { try write { try applyCommitToday($0, id) } }
    func applyCommitToday(_ db: Database, _ id: String) throws -> LekonTask { try applyCommitToday(db, id, at: now()) }
    /// Commits to the local day of `stamp`, so a caller committing several tasks in one transaction can pin them all to one day.
    private func applyCommitToday(_ db: Database, _ id: String, at stamp: Date) throws -> LekonTask {
        let result = try load(db,id)
        guard result.status == .nextAction else { throw LekonError("Only next_action tasks can be committed to today. Clarify or update it first.") }
        try db.execute(sql: "INSERT INTO commitments(task_id,local_day,time_zone,committed_at) VALUES (?,?,?,?) ON CONFLICT(task_id,local_day) DO UPDATE SET withdrawn_at = NULL", arguments: [id,dates.day(stamp),dates.timeZone.identifier,stamp.timeIntervalSince1970])
        return result
    }
    public func uncommitToday(_ id: String) throws -> LekonTask { try write { try applyUncommitToday($0, id) } }
    func applyUncommitToday(_ db: Database, _ id: String) throws -> LekonTask {
        let result = try load(db,id), stamp = now()
        try db.execute(sql: "UPDATE commitments SET withdrawn_at = COALESCE(withdrawn_at,?) WHERE task_id = ? AND local_day = ?", arguments: [stamp.timeIntervalSince1970,id,dates.day(stamp)])
        return result
    }
    private func commitments(_ db: Database, id: String? = nil) throws -> [Commitment] {
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM commitments" + (id == nil ? "" : " WHERE task_id = ?") + " ORDER BY local_day,task_id", arguments: id.map { StatementArguments([$0]) } ?? StatementArguments())
        return rows.map { row in Commitment(taskId: row["task_id"], localDay: row["local_day"], timeZone: row["time_zone"], committedAt: Date(timeIntervalSince1970: row["committed_at"]), withdrawnAt: (row["withdrawn_at"] as Double?).map(Date.init(timeIntervalSince1970:)), completedAt: (row["completed_at"] as Double?).map(Date.init(timeIntervalSince1970:))) }
    }
    public func show(_ id: String) throws -> TaskDetail { try pool.read { db in TaskDetail(task: try load(db,id),commitments: try commitments(db,id:id)) } }
    public func today(availableContexts: Set<String> = []) throws -> TodaySnapshot {
        let stamp = now(), day = dates.day(stamp)
        return try pool.read { db in
            let tasks = try all(db).map(\.1)
            let commitments = try commitments(db).filter { $0.localDay == day && $0.withdrawnAt == nil }
            let ids = Set(commitments.map(\.taskId))
            let must = tasks.filter { $0.status.isActive && $0.status != .inbox && $0.due.map { dates.dueDay($0) <= day } == true }
            let mustIDs = Set(must.map(\.id))
            let committed = tasks.filter { ids.contains($0.id) && !mustIDs.contains($0.id) && $0.status != .dropped }
            let available = tasks.filter { $0.status == .nextAction && !ids.contains($0.id) && !mustIDs.contains($0.id) && (availableContexts.isEmpty || !availableContexts.isDisjoint(with: $0.tags)) }
            return TodaySnapshot(day: day,timeZone: dates.timeZone.identifier,must: must,committed: committed,available: available,committedTotal: commitments.count,committedDone: commitments.filter { $0.completedAt != nil }.count)
        }
    }
    /// Next actions left unfinished on the last day before today with any commitment, so a weekend away does not lose Friday's list.
    /// A day the task was withdrawn or completed, or a commitment day it sat out, breaks its run. Tasks already committed today stay in the list, so a caller can show them as added.
    public func carried() throws -> [CarriedTask] {
        let today = dates.day(now())
        return try pool.read { try carriedTasks($0, today: today) }
    }
    private func carriedTasks(_ db: Database, today: String) throws -> [CarriedTask] {
        let past = try commitments(db).filter { $0.localDay < today }
        // Every past commitment day counts, withdrawn ones included, so a day the user withdrew a task still breaks that task's run.
        let days = Array(Set(past.map(\.localDay))).sorted()
        guard let last = days.last else { return [] }
        let held = past.filter { $0.withdrawnAt == nil && $0.completedAt == nil }
        let open = Set(held.map { "\($0.taskId)|\($0.localDay)" })
        let must = Set(try all(db).map(\.1).filter { $0.due.map { dates.dueDay($0) <= today } == true }.map(\.id))
        return try held.filter { $0.localDay == last && !must.contains($0.taskId) }.enumerated().sorted { ($0.element.committedAt, $0.offset) < ($1.element.committedAt, $1.offset) }.map(\.element).compactMap { row in
            let task = try load(db, row.taskId)
            guard task.status == .nextAction else { return nil }
            let run = days.reversed().prefix { open.contains("\(row.taskId)|\($0)") }
            return CarriedTask(task: task, since: run.last!, day: run.count + 1)
        }.enumerated().sorted { ($1.element.day, $0.offset) < ($0.element.day, $1.offset) }.map(\.element)
    }
    /// Commits every carried task to today, in one transaction, so unfinished Today items stay in Today on their own (decision 0004, amended).
    /// A task that already has a commitment row today is left alone, so one the user withdrew today is not put back. Returns the tasks it committed.
    @discardableResult public func carryOverToToday() throws -> [LekonTask] {
        try write { db in
            // One clock read for the whole transaction: a carry that runs across midnight must choose, skip and commit against the same day,
            // or tasks committed to two different days would break the carry chain the next time.
            let stamp = now(), today = dates.day(stamp)
            let touched = Set(try String.fetchAll(db, sql: "SELECT task_id FROM commitments WHERE local_day = ?", arguments: [today]))
            return try carriedTasks(db, today: today).filter { !touched.contains($0.task.id) }.map { try applyCommitToday(db, $0.task.id, at: stamp) }
        }
    }
    private struct Cursor: Codable { var version: Int; var last: Int64; var upper: Int64; var query: String }
    public func list(_ query: TaskQuery = TaskQuery()) throws -> TaskPage {
        guard (1...500).contains(query.limit) else { throw LekonError("limit must be between 1 and 500.") }
        let fingerprint = [query.status?.rawValue ?? "",query.project ?? "",query.tag ?? "",query.dueBefore ?? ""].map { "\($0.utf8.count):\($0)" }.joined()
        let boundary = try query.dueBefore.map { try dates.resolve($0,now: now()) }
        func dueInstant(_ due: Due) throws -> Date { if let instant = due.instant { return instant }; return try dates.date(due.day!) }
        let beforeInstant = try boundary.map(dueInstant)
        return try pool.read { db in
            var cursor = Cursor(version: 1,last: 0,upper: try Int64.fetchOne(db,sql:"SELECT COALESCE(MAX(seq),0) FROM tasks")!,query: fingerprint)
            if let input = query.cursor {
                guard let data = Data(base64Encoded: input), let decoded = try? JSONDecoder().decode(Cursor.self,from:data), decoded.version == 1, decoded.query == fingerprint, decoded.last >= 0, decoded.upper >= decoded.last else { throw LekonError("Invalid cursor or filters changed. Start list again without cursor.") }
                cursor = decoded
            }
            let projectId = try query.project.map { try resolveProject(db,.existing($0)) }
            let tagId = try query.tag.map { try resolveTags(db,[$0])[0] }
            let matches = try all(db).filter { seq,task in
                seq > cursor.last && seq <= cursor.upper && (query.status.map { task.status == $0 } ?? task.status.isActive) && (projectId == nil || task.project == projectId) && (tagId == nil || task.tags.contains(tagId!)) && (beforeInstant == nil || task.due.map { (try? dueInstant($0)) ?? .distantFuture }.map { $0 < beforeInstant! } == true)
            }
            let page = Array(matches.prefix(query.limit))
            let next: String?
            if matches.count > query.limit { cursor.last = page.last!.0; next = try JSONEncoder().encode(cursor).base64EncodedString() } else { next = nil }
            return TaskPage(items: page.map(\.1),nextCursor:next)
        }
    }
    public func search(_ query: String) throws -> [LekonTask] {
        let needle = try text(query,field:"Search query")
        return try pool.read { db in try all(db).map(\.1).filter { $0.title.localizedCaseInsensitiveContains(needle) || ($0.notes?.localizedCaseInsensitiveContains(needle) ?? false) } }
    }
    /// How many tasks hold one status, without loading them: the notch polls this beside Today.
    public func count(status: TaskStatus) throws -> Int {
        try pool.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks WHERE status = ?", arguments: [status.rawValue]) ?? 0 }
    }
    /// Every task holding one of these statuses, in one indexed read rather than a full scan per page like `list`.
    public func tasks(with statuses: [TaskStatus]) throws -> [LekonTask] {
        guard !statuses.isEmpty else { return [] }
        let marks = Array(repeating: "?", count: statuses.count).joined(separator: ",")
        return try pool.read { db in try Row.fetchAll(db, sql: "SELECT * FROM tasks WHERE status IN (\(marks)) ORDER BY seq", arguments: StatementArguments(statuses.map(\.rawValue))).map { try task(db, $0) } }
    }
    public func inboxTasks() throws -> [LekonTask] {
        try pool.read { db in try Row.fetchAll(db, sql: "SELECT * FROM tasks WHERE status = 'inbox' ORDER BY seq").map { try task(db, $0) } }
    }
    public func projects() throws -> [Project] { try pool.read { try projectRows($0) } }
    private func projectRows(_ db: Database) throws -> [Project] { try Row.fetchAll(db,sql:"SELECT * FROM projects WHERE archived = 0 ORDER BY title,id").map { Project(id:$0["id"],title:$0["title"],archived:false) } }
    public func contexts() throws -> [Context] { try pool.read { db in try Row.fetchAll(db,sql:"SELECT * FROM contexts WHERE archived = 0 ORDER BY label,id").map { Context(id:$0["id"],label:$0["label"],archived:false) } } }
    public func saveProject(id: String? = nil, title: String) throws -> Project { try write { try applySaveProject($0, id: id, title: title) } }
    func applySaveProject(_ db: Database, id: String?, title: String) throws -> Project {
        let value = Project(id:id ?? UUID().uuidString.lowercased(),title:try text(title,field:"Project title"),archived:false)
        if id != nil { guard try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM projects WHERE id = ?)",arguments:[value.id]) == true else { throw LekonError("Project not found.") } }
        try db.execute(sql:"INSERT INTO projects(id,title) VALUES (?,?) ON CONFLICT(id) DO UPDATE SET title=excluded.title",arguments:[value.id,value.title]); return value
    }
    public func saveContext(id: String? = nil, label: String) throws -> Context {
        try write { db in
            let value = Context(id:id ?? UUID().uuidString.lowercased(),label:try text(label,field:"Context label"),archived:false)
            if id != nil { guard try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM contexts WHERE id = ?)",arguments:[value.id]) == true else { throw LekonError("Context not found.") } }
            // The index only keeps active labels unique, so that sync can apply an archived duplicate. Saving still refuses any label in use, archived included.
            guard try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM contexts WHERE label = ? AND id != ?)",arguments:[value.label,value.id]) == false else { throw LekonError("A context named “\(value.label)” already exists, possibly archived. Choose another label.") }
            try db.execute(sql:"INSERT INTO contexts(id,label) VALUES (?,?) ON CONFLICT(id) DO UPDATE SET label=excluded.label",arguments:[value.id,value.label]); return value
        }
    }
    /// Lekon's only way to remove a project, shared by the app's Archive button and the MCP archive_project tool. The row stays, so its tasks keep their project and stay in their buckets.
    @discardableResult public func archiveProject(_ id: String) throws -> Project { try write { try applyArchiveProject($0, id) } }
    func applyArchiveProject(_ db: Database, _ id: String) throws -> Project {
        guard let title = try String.fetchOne(db,sql:"SELECT title FROM projects WHERE id = ?",arguments:[id]) else { throw LekonError("Project not found. Read lekon://projects and pass its exact id.") }
        try db.execute(sql:"UPDATE projects SET archived = 1 WHERE id = ?",arguments:[id]); return Project(id:id,title:title,archived:true)
    }
    public func archiveContext(_ id: String) throws { try write { try $0.execute(sql:"UPDATE contexts SET archived = 1 WHERE id = ?",arguments:[id]) } }
    private func proposal(_ row: Row) throws -> Proposal {
        guard let agent = AgentKind(rawValue: row["agent"]), let state = ProposalState(rawValue: row["state"]) else { throw InvalidProposal(message: "A stored proposal has an unknown agent or state.") }
        return Proposal(id: row["id"], taskId: row["task_id"], taskUpdatedAt: Date(timeIntervalSince1970: row["task_updated_at"]), body: try ProposalCodec.decode(row["body"]), agent: agent, model: row["model"], state: state, createdAt: Date(timeIntervalSince1970: row["created_at"]))
    }
    private func insertProposal(_ db: Database, _ value: Proposal) throws {
        try db.execute(sql: "INSERT INTO proposals(id,task_id,task_updated_at,body,agent,model,state,created_at) VALUES (?,?,?,?,?,?,?,?)", arguments: [value.id,value.taskId,value.taskUpdatedAt.timeIntervalSince1970,try ProposalCodec.encode(value.body),value.agent.rawValue,value.model,value.state.rawValue,value.createdAt.timeIntervalSince1970])
    }
    private func clarification(_ body: ProposalBody, now stamp: Date, refusing what: String) throws -> ProposedClarification {
        switch try ProposalCodec.sanitized(body, now: stamp, timeZone: dates.timeZone) {
        case .clarify(let proposed): return try canonicalClarification(proposed)
        case .question(let reason): throw LekonError("\(what) \(reason)")
        }
    }
    private func canonicalClarification(_ proposed: ProposedClarification) throws -> ProposedClarification {
        guard case .clarify(let value) = try canonical(.clarify(proposed)) else { throw LekonError("Proposal body is invalid.") }
        return value
    }
    private func canonical(_ body: ProposalBody) throws -> ProposalBody {
        do { return try ProposalCodec.canonical(body) } catch let invalid as InvalidProposal { throw LekonError(invalid.message) }
    }
    private func markStale(_ db: Database, _ id: String) throws {
        try db.execute(sql: "UPDATE proposals SET state = 'stale' WHERE id = ? AND state = 'pending'", arguments: [id])
    }
    private func readable(_ rows: [Row]) throws -> [Proposal] {
        var good: [Proposal] = [], bad: [String] = []
        for row in rows { if let value = try? proposal(row) { good.append(value) } else { bad.append(row["id"]) } }
        guard !bad.isEmpty else { return good }
        try write { db in for id in bad { try markStale(db, id) } }
        return good
    }
    private func pendingRow(_ db: Database, task: String) throws -> Proposal? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM proposals WHERE task_id = ? AND state = 'pending'", arguments: [task]) else { return nil }
        if let value = try? proposal(row) { return value }
        try markStale(db, row["id"])
        return nil
    }
    public func saveProposal(taskId: String, body: ProposalBody, agent: AgentKind, model: String) throws -> Proposal {
        guard case .saved(let proposal) = try saveProposal(taskId: taskId, body: body, agent: agent, model: model, expectedTaskUpdatedAt: nil) else { throw LekonError("The task changed while its proposal was saved.") }
        return proposal
    }
    public func saveProposal(taskId: String, body: ProposalBody, agent: AgentKind, model: String, expectedTaskUpdatedAt: Date?) throws -> ProposalSave {
        return try write { db in
            let stamp = now()
            let body = try canonical(try ProposalCodec.sanitized(body, now: stamp, timeZone: dates.timeZone))
            let target = try load(db, taskId)
            guard target.status == .inbox else { throw LekonError("Only inbox tasks take proposals.") }
            if let expectedTaskUpdatedAt {
                if target.updatedAt != expectedTaskUpdatedAt { return .stale }
                guard try needsProposal(db, taskId) else { return .notNeeded }
            }
            if let existing = try pendingRow(db, task: taskId) {
                if existing.body == body && existing.taskUpdatedAt == target.updatedAt { return .saved(existing) }
                try db.execute(sql: "DELETE FROM proposals WHERE id = ?", arguments: [existing.id])
            }
            let value = Proposal(id: UUID().uuidString.lowercased(), taskId: taskId, taskUpdatedAt: target.updatedAt, body: body, agent: agent, model: model, state: .pending, createdAt: stamp)
            try insertProposal(db, value)
            return .saved(value)
        }
    }
    public func pendingProposals() throws -> [Proposal] {
        let rows = try pool.read { db in try Row.fetchAll(db, sql: "SELECT * FROM proposals WHERE state = 'pending' ORDER BY created_at, id") }
        return try readable(rows)
    }
    public func proposal(forTask taskId: String) throws -> Proposal? {
        let rows = try pool.read { db in try Row.fetchAll(db, sql: "SELECT * FROM proposals WHERE task_id = ? AND state = 'pending'", arguments: [taskId]) }
        return try readable(rows).first
    }
    /// A stale proposal does not count unless it was made for the task's current updated_at, so an edited item is proposed again and a dismissed or accepted one never is.
    public func inboxTaskIdsWithoutProposal() throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT t.id FROM tasks t WHERE t.status = 'inbox' AND t.id NOT IN (
                    SELECT p.task_id FROM proposals p JOIN tasks u ON u.id = p.task_id
                    WHERE p.state IN ('pending','dismissed','accepted') OR p.task_updated_at = u.updated_at)
                ORDER BY t.seq
                """)
        }
    }
    /// The same rule as inboxTaskIdsWithoutProposal for one task, so a background worker can recheck just before it spends a request.
    public func needsProposal(taskId: String) throws -> Bool { try pool.read { try needsProposal($0, taskId) } }
    private func needsProposal(_ db: Database, _ taskId: String) throws -> Bool {
        do {
            return try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM tasks t WHERE t.id = ? AND t.status = 'inbox' AND NOT EXISTS (
                    SELECT 1 FROM proposals p WHERE p.task_id = t.id AND (p.state IN ('pending','dismissed','accepted') OR p.task_updated_at = t.updated_at)))
                """, arguments: [taskId]) ?? false
        }
    }
    func proposalHistory(forTask taskId: String) throws -> [Proposal] {
        try pool.read { db in try Row.fetchAll(db, sql: "SELECT * FROM proposals WHERE task_id = ? ORDER BY created_at DESC, id", arguments: [taskId]).compactMap { try? proposal($0) } }
    }
    public func dismiss(proposalId: String) throws {
        try write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM proposals WHERE id = ?", arguments: [proposalId]) else { throw LekonError("Proposal not found.") }
            guard (row["state"] as String) == ProposalState.pending.rawValue else { throw LekonError("Only a pending proposal can be dismissed.") }
            try db.execute(sql: "UPDATE proposals SET state = 'dismissed' WHERE id = ?", arguments: [proposalId])
        }
    }
    private func joined(_ notes: String?, _ extra: String?) -> String? {
        let parts = [notes, extra].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }
    private func resolveProposedContext(_ db: Database, _ value: ProposedContext) throws -> String {
        switch value {
        case .existing(let id): return id
        case .create(let label):
            let clean = try text(label, field: "Context label")
            let rows = try Row.fetchAll(db, sql: "SELECT id, label, archived FROM contexts ORDER BY archived, id")
            if let row = rows.first(where: { LabelMatch.same($0["label"], clean) }) {
                if (row["archived"] as Int) != 0 { try db.execute(sql: "UPDATE contexts SET archived = 0 WHERE id = ?", arguments: [row["id"] as String]) }
                return row["id"]
            }
            let id = UUID().uuidString.lowercased()
            try db.execute(sql: "INSERT INTO contexts(id,label) VALUES (?,?)", arguments: [id, clean])
            return id
        }
    }
    private func resolveProposedProject(_ db: Database, _ value: ProposedProject) throws -> ProjectSelection {
        switch value {
        case .existing(let id): return .existing(id)
        case .create(let title):
            let clean = try text(title, field: "Project title")
            let rows = try Row.fetchAll(db, sql: "SELECT id, title, archived FROM projects ORDER BY archived, title, id")
            guard let row = rows.first(where: { LabelMatch.same($0["title"], clean) }) else { return .create(clean) }
            if (row["archived"] as Int) != 0 { try db.execute(sql: "UPDATE projects SET archived = 0 WHERE id = ?", arguments: [row["id"] as String]) }
            return .existing(row["id"])
        }
    }
    private func file(_ db: Database, task id: String, _ proposed: ProposedClarification, notes override: FieldChange<String>) throws -> LekonTask {
        let base: String?, overridden: Bool
        switch override {
        case .unchanged: base = joined(try load(db, id).notes, proposed.note); overridden = false
        case .set(let value): base = joined(value, nil); overridden = true
        case .clear: base = nil; overridden = true
        }
        switch proposed.disposition {
        case .drop(let reason):
            var patch = TaskPatch(title: proposed.title, status: .dropped)
            let combined = joined(base, reason.isEmpty ? nil : "Dropped: \(reason)")
            if overridden || combined != nil { patch.notes = combined.map { .set($0) } ?? .clear }
            return try applyUpdate(db, id, patch, allowingInbox: true)
        case .nextAction(let today): return try fileClarified(db, id, proposed, base, overridden, .nextAction, commitsToday: today)
        case .scheduled:
            guard let due = proposed.due else { throw LekonError("scheduled requires due. Supply a date or time.") }
            return try fileClarified(db, id, proposed, base, overridden, .scheduled(due), commitsToday: false)
        case .waitingFor(let person): return try fileClarified(db, id, proposed, base, overridden, .waitingFor(person), commitsToday: false)
        case .someday: return try fileClarified(db, id, proposed, base, overridden, .someday, commitsToday: false)
        }
    }
    private func fileClarified(_ db: Database, _ id: String, _ proposed: ProposedClarification, _ notes: String?, _ overridden: Bool, _ disposition: Disposition, commitsToday: Bool) throws -> LekonTask {
        let tags = try proposed.contexts.map { try resolveProposedContext(db, $0) }
        let project = try proposed.project.map { try resolveProposedProject(db, $0) }
        let noteChange: FieldChange<String> = overridden ? (notes.map { .set($0) } ?? .clear) : (proposed.note == nil ? .unchanged : notes.map { .set($0) } ?? .unchanged)
        let filed = try applyClarification(db, id, Clarification(title: proposed.title, disposition: disposition, notes: noteChange, project: project, tags: tags, due: proposed.due, estimateMinutes: proposed.estimateMinutes, duplicates: .allow))
        if commitsToday { _ = try applyCommitToday(db, id) }
        return filed
    }
    private enum AcceptOutcome { case filed(LekonTask), stale }
    /// `notes` is the user's final notes text from the card, written in the same transaction as the filing so a failure or a concurrent edit cannot leave the task half filed.
    public func accept(proposalId: String, edits: ProposedClarification? = nil, notes: FieldChange<String> = .unchanged) throws -> LekonTask {
        let outcome: AcceptOutcome = try write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM proposals WHERE id = ?", arguments: [proposalId]) else { throw LekonError("Proposal not found.") }
            guard (row["state"] as String) == ProposalState.pending.rawValue else { throw LekonError("This proposal is already \(row["state"] as String).") }
            guard let stored = try? proposal(row) else { try markStale(db, proposalId); return .stale }
            guard case .clarify(let body) = stored.body else { throw LekonError("A question cannot be accepted. Clarify the task by hand.") }
            let current = try load(db, stored.taskId)
            guard current.status == .inbox, current.updatedAt == stored.taskUpdatedAt else {
                try markStale(db, proposalId)
                return .stale
            }
            let filedBody = try edits.map { try clarification(.clarify($0), now: now(), refusing: "The edits were not accepted.") } ?? body
            let filed = try file(db, task: stored.taskId, filedBody, notes: notes)
            try db.execute(sql: "UPDATE proposals SET state = 'accepted', body = ? WHERE id = ?", arguments: [try ProposalCodec.encode(.clarify(filedBody)), proposalId])
            return .filed(filed)
        }
        switch outcome {
        case .filed(let task): return task
        case .stale: throw LekonError("The task changed after this proposal was made, so the proposal is stale. Nothing was filed.")
        }
    }
    public func review() throws -> ReviewSnapshot {
        let stamp = now(), calendar = dates.calendar
        return try pool.read { db in
            let tasks = try all(db).map(\.1), projects = try projectRows(db)
            let since = dates.day(calendar.date(byAdding:.day,value:-6,to:stamp)!)
            let history = try commitments(db).filter { $0.localDay >= since && $0.localDay <= dates.day(stamp) && $0.withdrawnAt == nil }
            let counts = Dictionary(grouping:history,by:\.taskId)
            let stats = CommitmentStats(since:since,total:history.count,completed:history.filter { $0.completedAt != nil }.count,repeated:tasks.compactMap { task in let n = counts[task.id]?.count ?? 0; return n >= 3 ? Recommitment(task:task,days:n) : nil })
            return ReviewSnapshot(asOf:stamp,waitingThresholdDays:14,somedayThresholdDays:30,stalledProjects:projects.filter { project in !tasks.contains { $0.project == project.id && $0.status == .nextAction } },staleWaiting:tasks.filter { $0.status == .waitingFor && ($0.waitingSince ?? $0.updatedAt) <= calendar.date(byAdding:.day,value:-14,to:stamp)! },staleSomeday:tasks.filter { $0.status == .someday && $0.updatedAt <= calendar.date(byAdding:.day,value:-30,to:stamp)! },commitmentStats:stats)
        }
    }
}
