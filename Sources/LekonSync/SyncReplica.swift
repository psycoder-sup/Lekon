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

    /// The whole model: every synced row with its clocks and dirty groups. A row deleted here is a tombstone with only its `deleted` clock.
    public func records() throws -> [SyncRecord] { try store.syncRead { try Self.load($0) }.values.sorted { $0.key < $1.key } }

    /// Rows with a change the server has not acknowledged, parents first, so a push split into calls never sends a child before its parent.
    /// A live row goes whole; a deleted row goes as a tombstone with only its `deleted` clock, and a removed tag link as `present = false`.
    /// The dirty contexts always travel in one call, past `limit` if they must: the server checks active labels at the end of each call,
    /// so a context archived in one call and its namesake activated in an earlier one would be refused every time.
    public func pendingChanges(limit: Int = 500) throws -> [SyncRow] {
        let dirty = try records().filter { !$0.dirty.isEmpty }
        let contexts = dirty.filter { $0.key.table == "contexts" }.count
        let firstContext = dirty.firstIndex { $0.key.table == "contexts" } ?? dirty.count
        let count = firstContext < limit ? max(limit, firstContext + contexts) : limit
        return dirty.prefix(count).map { record in
            guard !record.row.isLive, record.key.table != "task_contexts" else { return record.row }
            return SyncRow(table: record.row.table, id: record.row.id, clocks: record.row.clocks[SyncTable.deleted].map { [SyncTable.deleted: $0] } ?? [:])
        }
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
    public func stage(_ page: [PulledRow]) throws {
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
    @discardableResult public func applyStaged(lastPush: LastPush) throws -> Applied {
        try store.syncWrite { db in
            let staged = try Row.fetchAll(db, sql: "SELECT body, server_seq FROM sync_incoming ORDER BY server_seq, rowid")
            let decoder = JSONDecoder()
            let incoming = try staged.map { try decoder.decode(SyncRow.self, from: Data(($0["body"] as String).utf8)) }
            let state = try Row.fetchOne(db, sql: "SELECT device_id, last_hlc, cursor FROM sync_state WHERE id = 1")!
            let cursor = max(state["cursor"] as Int64, staged.map { $0["server_seq"] as Int64 }.max() ?? 0)
            let before = try Self.load(db)
            let result = try SyncApply.run(local: Array(before.values), incoming: incoming, device: state["device_id"], lastClock: state["last_hlc"], now: store.syncNow(), lastPush: lastPush)
            try db.execute(sql: "UPDATE sync_state SET applying = 1 WHERE id = 1")
            try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
            try Self.write(db, changed: result.changed.sorted(), before: before, after: result.records)
            try db.execute(sql: "UPDATE sync_state SET applying = 0, last_hlc = ?, cursor = ? WHERE id = 1", arguments: [result.lastClock, cursor])
            try db.execute(sql: "DELETE FROM sync_incoming")
            return Applied(changed: result.changed.count, cursor: cursor)
        }
    }

    // MARK: SQLite

    private static func load(_ db: Database) throws -> [SyncKey: SyncRecord] {
        var records: [SyncKey: SyncRecord] = [:]
        for table in SyncTable.all {
            let columns = table.groups.flatMap(\.columns)
            let select = table.name == "task_contexts" ? "task_id, context_id" : (table.keys + columns.map(\.local)).joined(separator: ", ")
            for row in try Row.fetchAll(db, sql: "SELECT \(select) FROM \(table.name)") {
                let id = table.keys.map { row[$0] as String }.joined(separator: "|")
                var fields: [String: SyncValue] = [:]
                if table.name == "task_contexts" { fields["present"] = .bool(true) }
                else { for column in columns { fields[column.wire] = value(row[column.local], column.kind) } }
                records[SyncKey(table.name, id)] = SyncRecord(row: SyncRow(table: table.name, id: id, fields: fields))
            }
        }
        for row in try Row.fetchAll(db, sql: "SELECT tbl, row_id, grp, hlc, dirty FROM sync_clocks") {
            let key = SyncKey(row["tbl"], row["row_id"]), group: String = row["grp"]
            var record = records[key] ?? SyncRecord(row: SyncRow(table: key.table, id: key.id))
            record.row.clocks[group] = row["hlc"]
            if (row["dirty"] as Int) != 0 { record.dirty.insert(group) }
            records[key] = record
        }
        // A row this device no longer has keeps only what describes its absence: the tombstone, or a tag link's `present = false`.
        for (key, var record) in records where record.row.fields.isEmpty {
            if key.table == "task_contexts" {
                record.row.fields["present"] = .bool(false)
                record.row.clocks = record.row.clocks.filter { $0.key == "present" }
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

    private static func database(_ value: SyncValue?, _ kind: SyncTable.Kind) -> DatabaseValue {
        switch value ?? .null {
        case .null: return .null
        case .bool(let flag): return (flag ? 1 : 0).databaseValue
        case .number(let number): return kind == .integer || kind == .flag ? Int64(number).databaseValue : number.databaseValue
        case .text(let text): return text.databaseValue
        }
    }

    private static func write(_ db: Database, changed: [SyncKey], before: [SyncKey: SyncRecord], after: [SyncKey: SyncRecord]) throws {
        // Contexts that change are archived first, so the unique index on active labels never sees two of them in the middle of the swap.
        for key in changed where key.table == "contexts" && before[key]?.row.isLive == true {
            try db.execute(sql: "UPDATE contexts SET archived = 1 WHERE id = ?", arguments: [key.id])
        }
        // Children go first when rows leave, parents first when rows arrive.
        for key in changed.reversed() where after[key]?.row.isLive != true { try remove(db, key) }
        for key in changed { if let record = after[key], record.row.isLive { try upsert(db, record.row) } }
        for key in changed {
            try db.execute(sql: "DELETE FROM sync_clocks WHERE tbl = ? AND row_id = ?", arguments: [key.table, key.id])
            guard let record = after[key] else { continue }
            for (group, clock) in record.row.clocks {
                try db.execute(sql: "INSERT INTO sync_clocks(tbl,row_id,grp,hlc,dirty) VALUES (?,?,?,?,?)", arguments: [key.table, key.id, group, clock, record.dirty.contains(group) ? 1 : 0])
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
        default: try db.execute(sql: "DELETE FROM \(key.table) WHERE id = ?", arguments: [key.id])
        }
    }

    private static func upsert(_ db: Database, _ row: SyncRow) throws {
        guard let table = SyncTable.named(row.table) else { return }
        let parts = row.key.parts
        if table.name == "task_contexts" {
            try db.execute(sql: "INSERT OR IGNORE INTO task_contexts(task_id,context_id) VALUES (?,?)", arguments: [parts[0], parts[1]])
            return
        }
        let columns = table.groups.flatMap(\.columns)
        let names = table.keys + columns.map(\.local)
        let values: [DatabaseValue] = parts.map(\.databaseValue) + columns.map { database(row.fields[$0.wire], $0.kind) }
        let updates = columns.map { "\($0.local) = excluded.\($0.local)" }.joined(separator: ", ")
        try db.execute(sql: "INSERT INTO \(table.name)(\(names.joined(separator: ","))) VALUES (\(names.map { _ in "?" }.joined(separator: ","))) ON CONFLICT(\(table.keys.joined(separator: ","))) DO UPDATE SET \(updates)", arguments: StatementArguments(values))
        if table.name == "tasks" {
            // The same rule as LekonStore.persist: a pending proposal goes stale once its task leaves inbox or is edited.
            try db.execute(sql: "UPDATE proposals SET state = 'stale' WHERE task_id = ? AND state = 'pending' AND (? != 'inbox' OR task_updated_at != ?)", arguments: [row.id, row.text("status"), row.fields["updated_at"]?.number])
        }
    }
}
