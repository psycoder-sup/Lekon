import Foundation
import GRDB
@_spi(Sync) import LekonCore

/// One device's store as sync sees it (docs/design/sync.md §2 and §3): the dirty rows to push, the acknowledgement that cleans them,
/// and the staged pull that is applied in one transaction once the last page has arrived. No network: the caller moves the rows.
public final class SyncReplica: Sendable {
    public let store: LekonStore
    public init(store: LekonStore) { self.store = store }

    public struct Applied: Equatable, Sendable {
        /// Rows the apply changed locally, pulled changes and rule writes.
        public var changed: Int
        /// The cursor the next pull starts after.
        public var cursor: Int64
    }

    public func deviceId() throws -> String {
        try store.syncRead { try String.fetchOne($0, sql: "SELECT device_id FROM sync_state WHERE id = 1")! }
    }

    /// Where the next pull page starts: after the last staged page, or after the last applied pull.
    public func pullCursor() throws -> Int64 {
        try store.syncRead { db in
            let applied = try Int64.fetchOne(db, sql: "SELECT cursor FROM sync_state WHERE id = 1") ?? 0
            return max(applied, try Int64.fetchOne(db, sql: "SELECT MAX(server_seq) FROM sync_incoming") ?? 0)
        }
    }

    /// The whole model: every synced row with its clocks and dirty groups. A row deleted here is a tombstone: with the columns its pulled tombstone
    /// carried (projects and contexts, kept in `sync_tombstones`), or else only its `deleted` clock.
    public func records() throws -> [SyncRecord] { try store.syncRead { try Self.load($0) }.values.sorted { $0.key < $1.key } }

    /// Rows with a change the server has not acknowledged, parents first, so a push split into calls never sends a child before its parent.
    /// A live row goes whole; a deleted row goes as a tombstone with only its `deleted` clock, and a removed tag link as `present = false`.
    /// Throws `SyncLocalRowError` for a row that breaks the input rules, and sends nothing.
    /// The dirty active contexts always travel in one call, past `limit` if they must: the server checks active labels at the end of each call,
    /// so a context activated in one call and its namesake activated in another would be refused every time. Archived and deleted contexts take
    /// no part in that check, so they go first, before the active ones, and split across calls like any row (an archive never makes a duplicate).
    /// The server takes at most 1,000 active contexts in a call and an account; past that it refuses the push, and phase 5 shows why.
    public func pendingChanges(limit: Int = 500) throws -> [SyncRow] {
        let dirty = try outgoing()
        let active = dirty.filter(\.isActiveContext).count
        let firstActive = dirty.firstIndex(where: \.isActiveContext) ?? dirty.count
        let count = firstActive < limit ? max(limit, firstActive + active) : limit
        let rows = dirty.prefix(count)
        // A local row that breaks the wire rules stays here, as an error, instead of reaching other devices.
        if let problem = rows.lazy.compactMap(\.problem).first { throw problem }
        return rows.map(\.row)
    }

    /// One row with a change the server has not acknowledged, as a push sends it.
    public struct Outgoing: Equatable, Sendable {
        /// The row in this replica's model, with its dirty groups.
        public let record: SyncRecord
        /// The wire row: a live row whole, a deleted row as its `deleted` clock alone, a removed tag link as `present = false`.
        public let row: SyncRow
        /// A whole context row, not archived and not deleted: these travel together in one call (see `pendingChanges`).
        public let isActiveContext: Bool
        /// Why this row must not be sent, when it breaks the input rules; the phase 5 loop holds it back and shows the reason.
        public let problem: SyncLocalRowError?
        public var key: SyncKey { record.key }
        /// The server has seen this row before: one of its groups is clean (pushed and acknowledged, or pulled). A row that is entirely dirty
        /// exists only here, so a row that refers to it cannot be sent while it is held back.
        public var isKnownToServer: Bool { record.row.clocks.keys.contains { !record.dirty.contains($0) } }
    }

    /// Every row with a change the server has not acknowledged, in push order: parents first (projects, contexts, tasks, tag links, commitments),
    /// and archived or deleted contexts before the active ones. Nothing is checked away: a row that breaks the input rules carries its `problem`.
    public func outgoing() throws -> [Outgoing] {
        var dirty = try store.syncRead { db in
            let keys = Set(try Row.fetchAll(db, sql: "SELECT DISTINCT tbl, row_id FROM sync_clocks WHERE dirty = 1").map { SyncKey($0["tbl"], $0["row_id"]) })
            return try Self.load(db, only: keys).values.filter { !$0.dirty.isEmpty }.sorted { $0.key < $1.key }
        }
        func isActiveContext(_ record: SyncRecord) -> Bool { record.key.table == "contexts" && record.row.isLive && record.row.fields["archived"] == .bool(false) }
        if let start = dirty.firstIndex(where: { $0.key.table == "contexts" }) {
            let end = dirty[start...].firstIndex { $0.key.table != "contexts" } ?? dirty.count
            let contexts = dirty[start..<end]
            dirty.replaceSubrange(start..<end, with: contexts.filter { !isActiveContext($0) } + contexts.filter(isActiveContext))
        }
        return dirty.map { record in
            let row = !record.row.isLive && record.key.table != "task_contexts"
                ? SyncRow(table: record.row.table, id: record.row.id, clocks: record.row.clocks[SyncTable.deleted].map { [SyncTable.deleted: $0] } ?? [:])
                : record.row
            var problem: SyncLocalRowError?
            do { try SyncValidation.checkLocal(row) } catch let error as SyncLocalRowError { problem = error } catch {
                problem = SyncLocalRowError(table: row.table, id: row.id, reason: error.localizedDescription)
            }
            return Outgoing(record: record, row: row, isActiveContext: isActiveContext(record), problem: problem)
        }
    }

    /// How many rows wait to be pushed.
    public func pendingCount() throws -> Int {
        try store.syncRead { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM (SELECT DISTINCT tbl, row_id FROM sync_clocks WHERE dirty = 1)") ?? 0 }
    }

    /// Cleans the groups the server accepted. A group written again since the push keeps its newer clock and stays dirty.
    public func acknowledge(_ pushed: [SyncRow]) throws {
        try store.syncWrite { db in
            for row in pushed {
                for (group, clock) in row.clocks {
                    try db.execute(sql: "UPDATE sync_clocks SET dirty = 0 WHERE tbl = ? AND row_id = ? AND grp = ? AND hlc = ?", arguments: [row.table, row.id, group, clock])
                }
                // A tombstone replaces every older change to its row.
                if let deleted = row.clocks[SyncTable.deleted], row.isTombstoned {
                    try db.execute(sql: "UPDATE sync_clocks SET dirty = 0 WHERE tbl = ? AND row_id = ? AND hlc <= ?", arguments: [row.table, row.id, deleted])
                }
            }
        }
    }

    /// Keeps one pull page until the whole pull has arrived (`has_more` false), so a tag link never lands before the task it points to.
    /// Every row is checked first (`SyncValidation`); one bad row stages nothing from the page and throws `SyncInputError`.
    /// `clockBound` is the server's time from the pull answer: a pulled clock may not run more than five minutes past it. Without it, this
    /// device's clock is the bound, which refuses every page while this Mac's clock is far behind.
    public func stage(_ page: [PulledRow], clockBound: Date? = nil) throws {
        let now = clockBound ?? store.syncNow()
        for pulled in page { try SyncValidation.check(pulled.row, now: now) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try store.syncWrite { db in
            for pulled in page {
                try db.execute(sql: "INSERT INTO sync_incoming(tbl,row_id,body,server_seq) VALUES (?,?,?,?)", arguments: [pulled.row.table, pulled.row.id, String(decoding: try encoder.encode(pulled.row), as: UTF8.self), pulled.serverSeq])
            }
        }
    }

    /// Applies every staged row in one transaction: merge by group clock, the rules in `SyncApply`, then the domain tables and clocks, written with
    /// `applying = 1` so the triggers mark nothing. On any error nothing changes and the staged rows stay for the next try.
    /// `clockBound` is the server's time from the last pull, as for `stage`.
    ///
    /// Local writes must not wait on sync (docs/design/sync.md, phase 5 item 9), so the merge, which reads the whole store, runs on a read snapshot;
    /// the write lock is held only to check that nothing changed since (every local write to a synced table moves `last_hlc`, and the staged rows,
    /// cursor, device and account must be the same) and to write the rows that differ. If something changed, it computes again; after ten tries it
    /// throws `ApplyBusy` and the staged rows wait for the next pass, rather than hold the write lock while it reads the store. With nothing staged
    /// it does nothing and takes no lock.
    @discardableResult public func applyStaged(lastPush: LastPush, clockBound: Date? = nil) throws -> Applied {
        for _ in 0..<10 {
            guard let plan = try store.syncRead({ try plan($0, lastPush: lastPush, clockBound: clockBound) }) else {
                return Applied(changed: 0, cursor: try store.syncRead { try Int64.fetchOne($0, sql: "SELECT cursor FROM sync_state WHERE id = 1") ?? 0 })
            }
            let applied: Applied? = try store.syncWrite { db in
                guard try Self.fingerprint(db) == plan.fingerprint else { return nil }
                return try commit(db, plan)
            }
            if let applied { return applied }
        }
        throw ApplyBusy()
    }

    /// The store kept changing while an apply was computed; the staged rows stay for the next pass.
    public struct ApplyBusy: Error, Equatable, Sendable, LocalizedError {
        public var errorDescription: String? { "Lekon's data kept changing while sync applied your account's changes. It tries again shortly." }
    }

    private struct Plan {
        var fingerprint: [String?]
        var before: [SyncKey: SyncRecord]
        var result: SyncApplyResult
        var cursor: Int64
    }

    /// What identifies the store's state for an apply: any local write to a synced table moves `last_hlc`.
    private static func fingerprint(_ db: Database) throws -> [String?] {
        let state = try Row.fetchOne(db, sql: "SELECT device_id, account_id, last_hlc, cursor FROM sync_state WHERE id = 1")!
        let staged = try Row.fetchOne(db, sql: "SELECT COUNT(*) AS n, MAX(server_seq) AS s, MAX(rowid) AS r FROM sync_incoming")!
        return [state["device_id"], state["account_id"], state["last_hlc"], String(state["cursor"] as Int64),
                String(staged["n"] as Int64), (staged["s"] as Int64?).map(String.init), (staged["r"] as Int64?).map(String.init)]
    }

    private func plan(_ db: Database, lastPush: LastPush, clockBound: Date?) throws -> Plan? {
        let staged = try Row.fetchAll(db, sql: "SELECT body, server_seq FROM sync_incoming ORDER BY server_seq, rowid")
        guard !staged.isEmpty else { return nil }
        let fingerprint = try Self.fingerprint(db)
        let decoder = JSONDecoder()
        let incoming = try staged.map { try decoder.decode(SyncRow.self, from: Data(($0["body"] as String).utf8)) }
        let state = try Row.fetchOne(db, sql: "SELECT device_id, last_hlc, cursor FROM sync_state WHERE id = 1")!
        let cursor = max(state["cursor"] as Int64, staged.map { $0["server_seq"] as Int64 }.max() ?? 0)
        let before = try Self.load(db)
        let result = try SyncApply.run(local: Array(before.values), incoming: incoming, device: state["device_id"], lastClock: state["last_hlc"], now: store.syncNow(), clockBound: clockBound, lastPush: lastPush)
        return Plan(fingerprint: fingerprint, before: before, result: result, cursor: cursor)
    }

    private func commit(_ db: Database, _ plan: Plan) throws -> Applied {
        try db.execute(sql: "UPDATE sync_state SET applying = 1 WHERE id = 1")
        try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
        try Self.write(db, changed: plan.result.changed.sorted(), before: plan.before, after: plan.result.records, now: store.syncNow())
        try db.execute(sql: "UPDATE sync_state SET applying = 0, last_hlc = ?, cursor = ? WHERE id = 1", arguments: [plan.result.lastClock, plan.cursor])
        try db.execute(sql: "DELETE FROM sync_incoming")
        return Applied(changed: plan.result.changed.count, cursor: plan.cursor)
    }

    /// Forgets the staged pull and the cursor, so the next pull starts from the account's first change: the answer to `resync_required`, and the
    /// recovery for an apply that keeps failing (docs/design/sync.md §10, phase 5). Applying the whole account again changes only what differs.
    public func resetPull() throws {
        try store.syncWrite { db in
            try db.execute(sql: "DELETE FROM sync_incoming")
            try db.execute(sql: "UPDATE sync_state SET cursor = 0 WHERE id = 1")
        }
    }

    /// How many pulled rows wait for the rest of their pull.
    public func stagedCount() throws -> Int {
        try store.syncRead { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_incoming") ?? 0 }
    }

    /// A short name for a row the user can recognise, for the list of changes sync holds back: a task's or project's title, a context's label,
    /// and for a tag link or a commitment its task's title. Nil when the row is not in the store.
    public func describe(_ key: SyncKey) throws -> String? {
        try store.syncRead { db in
            let parts = key.parts
            func task(_ id: String) throws -> String? { try String.fetchOne(db, sql: "SELECT title FROM tasks WHERE id = ?", arguments: [id]) }
            switch key.table {
            case "tasks": return try task(key.id).map { "Task “\($0)”" }
            case "projects": return try String.fetchOne(db, sql: "SELECT title FROM projects WHERE id = ?", arguments: [key.id]).map { "Project “\($0)”" }
            case "contexts": return try String.fetchOne(db, sql: "SELECT label FROM contexts WHERE id = ?", arguments: [key.id]).map { "Context “\($0)”" }
            case "task_contexts":
                let label = try String.fetchOne(db, sql: "SELECT label FROM contexts WHERE id = ?", arguments: [parts.last ?? ""])
                return try task(parts[0]).map { "Context \(label.map { "“\($0)” " } ?? "")on “\($0)”" }
            case "commitments": return try task(parts[0]).map { "Commitment for \(parts.count > 1 ? parts[1] : "a day") on “\($0)”" }
            default: return nil
            }
        }
    }

    /// The account this file belongs to, set by first sign-in (phase 5); nil while the file is local-only.
    public func accountId() throws -> String? {
        try store.syncRead { try String.fetchOne($0, sql: "SELECT account_id FROM sync_state WHERE id = 1") }
    }

    /// Sign-out, "Keep a copy on this Mac" (sync.md §4): the file no longer belongs to an account, so the Mac is local-only and the next sign-in
    /// is a first sign-in. The tasks and their clocks stay; the pull cursor and any staged pull belonged to the account and go.
    public func detach() throws {
        try store.syncWrite { db in
            try db.execute(sql: "UPDATE sync_state SET account_id = NULL, cursor = 0 WHERE id = 1")
            try db.execute(sql: "DELETE FROM sync_incoming")
        }
    }

    /// Why "Remove from this Mac" is not safe now, or nil when it is: the file belongs to an account and every change has reached it.
    public enum RemovalRefusal: Error, Equatable, Sendable, LocalizedError {
        /// The file never finished a first sign-in, so the account holds none of these tasks.
        case notInAccount
        /// Changes made here have not been pushed yet; removing them would lose them.
        case unsyncedChanges(Int)

        public var errorDescription: String? {
            switch self {
            case .notInAccount: "These tasks are not in your account, so Lekon keeps them on this Mac."
            case .unsyncedChanges: "Some changes on this Mac have not reached your account yet, so Lekon keeps the tasks on this Mac."
            }
        }
    }

    /// Nil when every row is in the account: the file belongs to one and no change waits to be pushed.
    public func removalRefusal() throws -> RemovalRefusal? {
        try store.syncRead { try Self.removalRefusal($0) }
    }

    private static func removalRefusal(_ db: Database) throws -> RemovalRefusal? {
        guard try String.fetchOne(db, sql: "SELECT account_id FROM sync_state WHERE id = 1") != nil else { return .notInAccount }
        let dirty = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_clocks WHERE dirty = 1") ?? 0
        return dirty > 0 ? .unsyncedChanges(dirty) : nil
    }

    /// Sign-out, "Remove from this Mac" (sync.md §4), only for a file whose rows are all in the account (`removalRefusal()` is nil, checked
    /// again under the write lock). It copies the whole file beside the database (`VACUUM INTO`), then, in one write transaction on the same
    /// connection, empties the store and its sync bookkeeping with `applying = 1`, so the deletes leave no tombstones to push, and gives the
    /// file a fresh device id, as at first sign-in. If another process (the MCP helper) committed between the copy and the transaction
    /// (`PRAGMA data_version` moved), the copy may miss that write, so it is discarded and the whole step runs again. Returns the backup.
    /// If anything fails, nothing is removed.
    @discardableResult public func removeLocalData(backupName: String = SyncReplica.backupName(reason: "sign-out", at: Date())) throws -> URL {
        try removeLocalData(backupName: backupName, afterBackup: nil)
    }

    /// Another process kept writing while Remove ran, every time it tried.
    public struct RemovalBusy: Error, Equatable, Sendable, LocalizedError {
        public var errorDescription: String? { "Lekon's data kept changing while it tried to remove it, so nothing was removed." }
    }

    /// `afterBackup` runs between the copy and the transaction; tests write from another connection there.
    func removeLocalData(backupName: String, afterBackup: ((URL) throws -> Void)?, attempts: Int = 3) throws -> URL {
        let backup = store.syncDatabaseURL.deletingLastPathComponent().appendingPathComponent(backupName)
        for _ in 0..<attempts {
            let removed: Bool = try store.syncWriterConnection { db in
                if let refusal = try Self.removalRefusal(db) { throw refusal }
                let version = try Int.fetchOne(db, sql: "PRAGMA data_version")
                try store.syncBackup(db, to: backup)
                var unchanged = false
                do {
                try afterBackup?(backup)
                try db.inTransaction(.immediate) {
                    guard try Int.fetchOne(db, sql: "PRAGMA data_version") == version else { return .rollback }
                    if let refusal = try Self.removalRefusal(db) { throw refusal }
                    try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
                    try db.execute(sql: "UPDATE sync_state SET applying = 1 WHERE id = 1")
                    for table in ["task_contexts", "commitments", "proposals", "capture_requests", "tasks", "projects", "contexts", "sync_clocks", "sync_incoming", "sync_tombstones"] {
                        try db.execute(sql: "DELETE FROM \(table)")
                    }
                    try db.execute(sql: "UPDATE sync_state SET applying = 0, account_id = NULL, cursor = 0, device_id = ? WHERE id = 1", arguments: [UUID().uuidString.lowercased()])
                    unchanged = true
                    return .commit
                }
                } catch {
                    try? FileManager.default.removeItem(at: backup)
                    throw error
                }
                return unchanged
            }
            if removed { return backup }
            try? FileManager.default.removeItem(at: backup)
        }
        throw RemovalBusy()
    }

    /// `Lekon-before-<reason>-<UTC date and time>.sqlite`, the name sync.md §5 gives the first sign-in backup, with the time so two never clash.
    public static func backupName(reason: String, at date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyy-MM-dd-HHmmss"
        return "Lekon-before-\(reason)-\(format.string(from: date)).sqlite"
    }

    /// How long the server keeps a tombstone before its purge job removes it (docs/design/sync.md §6).
    public static let tombstoneHorizon: TimeInterval = 180 * 24 * 60 * 60

    /// Drops the kept columns (`sync_tombstones`) of rows a pulled tombstone removed more than `horizon` ago, on the server's schedule:
    /// past it the server has purged the tombstone too, and a device whose cursor is that old resyncs from the start. Returns how many it dropped.
    @discardableResult public func purgeTombstones(olderThan horizon: TimeInterval = SyncReplica.tombstoneHorizon) throws -> Int {
        let cutoff = store.syncNow().timeIntervalSince1970 - horizon
        return try store.syncWrite { db in
            try db.execute(sql: "DELETE FROM sync_tombstones WHERE stored_at < ?", arguments: [cutoff])
            return db.changesCount
        }
    }

    // MARK: SQLite
    // Table and column names in SQL come only from `SyncTable`, never from a row; ids and values are bound as arguments.

    /// The model, or only the rows in `keys`.
    private static func load(_ db: Database, only keys: Set<SyncKey>? = nil) throws -> [SyncKey: SyncRecord] {
        var records: [SyncKey: SyncRecord] = [:]
        for table in SyncTable.all {
            let columns = table.name == "task_contexts" ? [] : table.groups.flatMap(\.columns)
            let select = "SELECT \((table.keys + columns.map(\.local)).joined(separator: ", ")) FROM \(table.name)"
            let rows: [Row]
            if let keys {
                let wanted = keys.filter { $0.table == table.name }.sorted()
                let match = " WHERE " + table.keys.map { "\($0) = ?" }.joined(separator: " AND ")
                rows = try wanted.compactMap { key in
                    let parts = key.parts
                    guard parts.count == table.keys.count else { return nil }
                    return try Row.fetchOne(db, sql: select + match, arguments: StatementArguments(parts))
                }
            } else {
                rows = try Row.fetchAll(db, sql: select)
            }
            for row in rows {
                let id = table.keys.map { row[$0] as String }.joined(separator: "|")
                var fields: [String: SyncValue] = [:]
                if table.name == "task_contexts" { fields["present"] = .bool(true) }
                else { for column in columns { fields[column.wire] = value(row[column.local], column.kind) } }
                records[SyncKey(table.name, id)] = SyncRecord(row: SyncRow(table: table.name, id: id, fields: fields))
            }
        }
        let clocks = try keys.map { keys in
            try keys.sorted().flatMap { try Row.fetchAll(db, sql: "SELECT tbl, row_id, grp, hlc, dirty FROM sync_clocks WHERE tbl = ? AND row_id = ?", arguments: [$0.table, $0.id]) }
        } ?? Row.fetchAll(db, sql: "SELECT tbl, row_id, grp, hlc, dirty FROM sync_clocks")
        for row in clocks {
            let key = SyncKey(row["tbl"], row["row_id"]), group: String = row["grp"]
            var record = records[key] ?? SyncRecord(row: SyncRow(table: key.table, id: key.id))
            record.row.clocks[group] = row["hlc"]
            if (row["dirty"] as Int) != 0 { record.dirty.insert(group) }
            records[key] = record
        }
        let decoder = JSONDecoder()
        // A row this device no longer has keeps only what describes its absence: the tombstone with its kept columns, or a tag link's `present = false`.
        for (key, var record) in records where record.row.fields.isEmpty {
            if key.table == "task_contexts" {
                record.row.fields["present"] = .bool(false)
                record.row.clocks = record.row.clocks.filter { $0.key == "present" }
            } else if let body = try String.fetchOne(db, sql: "SELECT body FROM sync_tombstones WHERE tbl = ? AND row_id = ?", arguments: [key.table, key.id]),
                      let fields = try? decoder.decode([String: SyncValue].self, from: Data(body.utf8)) {
                record.row.fields = fields
                record.dirty = record.dirty.filter { $0 == SyncTable.deleted }
            } else {
                record.row.clocks = record.row.clocks.filter { $0.key == SyncTable.deleted }
            }
            record.dirty = record.dirty.filter { record.row.clocks[$0] != nil }
            records[key] = record
        }
        return records
    }

    private static func value(_ value: DatabaseValue, _ kind: SyncTable.Kind) -> SyncValue {
        switch value.storage {
        case .null: return .null
        case .int64(let number): return kind == .flag ? .bool(number != 0) : .number(Double(number))
        case .double(let number): return kind == .flag ? .bool(number != 0) : .number(number)
        case .string(let text): return .text(text)
        case .blob: return .null
        }
    }

    private static func database(_ value: SyncValue?, _ column: SyncTable.Column) throws -> DatabaseValue {
        switch value ?? .null {
        case .null: return .null
        case .bool(let flag): return (flag ? 1 : 0).databaseValue
        case .number(let number):
            guard column.kind == .integer || column.kind == .flag else { return number.databaseValue }
            guard let whole = Int64(exactly: number) else { throw LekonError("Sync received \(column.wire) = \(number), which is not a whole number. Nothing was applied.") }
            return whole.databaseValue
        case .text(let text): return text.databaseValue
        }
    }

    private static func write(_ db: Database, changed: [SyncKey], before: [SyncKey: SyncRecord], after: [SyncKey: SyncRecord], now: Date) throws {
        // Contexts that change are archived first, so the unique index on active labels never sees two of them in the middle of the swap.
        for key in changed where key.table == "contexts" && before[key]?.row.isLive == true {
            try db.execute(sql: "UPDATE contexts SET archived = 1 WHERE id = ?", arguments: [key.id])
        }
        // Children go first when rows leave, parents first when rows arrive.
        for key in changed.reversed() where after[key]?.row.isLive != true { try remove(db, key) }
        for key in changed { if let record = after[key], record.row.isLive { try upsert(db, record.row) } }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for key in changed {
            try db.execute(sql: "DELETE FROM sync_clocks WHERE tbl = ? AND row_id = ?", arguments: [key.table, key.id])
            try db.execute(sql: "DELETE FROM sync_tombstones WHERE tbl = ? AND row_id = ?", arguments: [key.table, key.id])
            guard let record = after[key] else { continue }
            for (group, clock) in record.row.clocks {
                try db.execute(sql: "INSERT INTO sync_clocks(tbl,row_id,grp,hlc,dirty) VALUES (?,?,?,?,?)", arguments: [key.table, key.id, group, clock, record.dirty.contains(group) ? 1 : 0])
            }
            // A project or context a pulled tombstone removed keeps its last columns, so a task pulled later that still uses it can bring it back archived.
            if ["projects", "contexts"].contains(key.table), !record.row.isLive, !record.row.fields.isEmpty {
                try db.execute(sql: "INSERT INTO sync_tombstones(tbl,row_id,body,stored_at) VALUES (?,?,?,?)", arguments: [key.table, key.id, String(decoding: try encoder.encode(record.row.fields), as: UTF8.self), now.timeIntervalSince1970])
            }
        }
    }

    private static func remove(_ db: Database, _ key: SyncKey) throws {
        let parts = key.parts
        switch key.table {
        case "task_contexts": try db.execute(sql: "DELETE FROM task_contexts WHERE task_id = ? AND context_id = ?", arguments: [parts[0], parts[1]])
        case "commitments": try db.execute(sql: "DELETE FROM commitments WHERE task_id = ? AND local_day = ?", arguments: [parts[0], parts[1]])
        case "tasks":
            // Proposals and the capture journal stay on this device and are not synced, so they let go of the task here.
            try db.execute(sql: "DELETE FROM proposals WHERE task_id = ?", arguments: [key.id])
            try db.execute(sql: "UPDATE capture_requests SET task_id = NULL WHERE task_id = ?", arguments: [key.id])
            try db.execute(sql: "DELETE FROM tasks WHERE id = ?", arguments: [key.id])
        case "projects": try db.execute(sql: "DELETE FROM projects WHERE id = ?", arguments: [key.id])
        case "contexts": try db.execute(sql: "DELETE FROM contexts WHERE id = ?", arguments: [key.id])
        default: throw LekonError("Sync cannot remove a row from \(key.table).")
        }
    }

    private static func upsert(_ db: Database, _ row: SyncRow) throws {
        guard let table = SyncTable.named(row.table) else { throw LekonError("Sync cannot write a row to \(row.table).") }
        let parts = row.key.parts
        guard parts.count == table.keys.count else { throw LekonError("Sync cannot write \(row.key): its id has the wrong number of parts.") }
        if table.name == "task_contexts" {
            try db.execute(sql: "INSERT OR IGNORE INTO task_contexts(task_id,context_id) VALUES (?,?)", arguments: [parts[0], parts[1]])
            return
        }
        let columns = table.groups.flatMap(\.columns)
        let names = table.keys + columns.map(\.local)
        let values: [DatabaseValue] = parts.map(\.databaseValue) + (try columns.map { try database(row.fields[$0.wire], $0) })
        let updates = columns.map { "\($0.local) = excluded.\($0.local)" }.joined(separator: ", ")
        try db.execute(sql: "INSERT INTO \(table.name)(\(names.joined(separator: ","))) VALUES (\(names.map { _ in "?" }.joined(separator: ","))) ON CONFLICT(\(table.keys.joined(separator: ","))) DO UPDATE SET \(updates)", arguments: StatementArguments(values))
        if table.name == "tasks" {
            // The same rule as LekonStore.persist: a pending proposal goes stale once its task leaves inbox or is edited.
            try db.execute(sql: "UPDATE proposals SET state = 'stale' WHERE task_id = ? AND state = 'pending' AND (? != 'inbox' OR task_updated_at != ?)", arguments: [row.id, row.text("status"), row.fields["updated_at"]?.number])
        }
    }
}
