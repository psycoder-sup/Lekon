import Foundation
import GRDB

/// Local change tracking for sync (docs/design/sync.md, "Local SQLite" and "Clock").
/// Triggers on every synced table stamp each changed field group in `sync_clocks` with a hybrid logical clock and mark it dirty.
/// Writes made while `sync_state.applying = 1` (a pulled change being applied) mark nothing.
enum SyncBookkeeping {
    /// The field groups each synced table merges by. A group is the unit of last-writer-wins.
    struct Table {
        let name: String
        /// SQL for the row id stored in `sync_clocks.row_id`, written against a `%` row alias (NEW or OLD). Composite keys join with `|`.
        let key: String
        let groups: [(name: String, columns: [String])]
        /// The group a DELETE marks. Tag links merge add and remove through `present`; every other table records a tombstone.
        let deleteGroup: String
        func key(_ row: String) -> String { key.replacingOccurrences(of: "%", with: row) }
    }

    static let tables: [Table] = [
        Table(name: "tasks", key: "%.id", groups: [
            ("title", ["title"]), ("notes", ["notes"]),
            ("state", ["status", "completed_at", "dropped_at", "merged_into", "waiting_on", "waiting_since", "due_day", "due_at", "due_timezone"]),
            ("project", ["project"]), ("estimate", ["estimate_minutes"]), ("meta", ["updated_at", "created_at", "source"]),
        ], deleteGroup: "deleted"),
        Table(name: "projects", key: "%.id", groups: [("title", ["title"]), ("archived", ["archived"])], deleteGroup: "deleted"),
        Table(name: "contexts", key: "%.id", groups: [("label", ["label"]), ("archived", ["archived"])], deleteGroup: "deleted"),
        Table(name: "task_contexts", key: "%.task_id || '|' || %.context_id", groups: [("present", [])], deleteGroup: "present"),
        Table(name: "commitments", key: "%.task_id || '|' || %.local_day", groups: [
            ("committed", ["committed_at", "time_zone"]), ("withdrawn", ["withdrawn_at"]), ("completed", ["completed_at"]),
        ], deleteGroup: "deleted"),
    ]

    /// Migration v5: the bookkeeping tables, the single sync_state row, the triggers, and contexts with a label unique among active rows only.
    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE contexts_v5 (id TEXT PRIMARY KEY, label TEXT NOT NULL COLLATE NOCASE, archived INTEGER NOT NULL DEFAULT 0);
            INSERT INTO contexts_v5(id,label,archived) SELECT id,label,archived FROM contexts;
            DROP TABLE contexts;
            ALTER TABLE contexts_v5 RENAME TO contexts;
            CREATE UNIQUE INDEX contexts_active_label ON contexts(label) WHERE archived = 0;
            CREATE TABLE sync_clocks (tbl TEXT, row_id TEXT, grp TEXT, hlc TEXT NOT NULL, dirty INTEGER NOT NULL, PRIMARY KEY (tbl, row_id, grp));
            CREATE TABLE sync_state (id INTEGER PRIMARY KEY CHECK (id = 1), account_id TEXT, device_id TEXT NOT NULL, cursor INTEGER NOT NULL DEFAULT 0, applying INTEGER NOT NULL DEFAULT 0, last_hlc TEXT);
            CREATE TABLE sync_incoming (tbl TEXT, row_id TEXT, body TEXT, server_seq INTEGER);
            """)
        try db.execute(sql: "INSERT INTO sync_state(id, device_id) VALUES (1, ?)", arguments: [UUID().uuidString.lowercased()])
        for table in tables { try db.execute(sql: triggers(table)) }
    }

    /// Migration v6: v5's update triggers compared text with the column's collation, so a case-only rename of a project title or a context label
    /// (`NOCASE`) changed the row without stamping its group, and the devices kept different spellings. They now compare exactly.
    static func migrateExactComparison(_ db: Database) throws {
        for table in tables {
            try db.execute(sql: "DROP TRIGGER IF EXISTS sync_\(table.name)_update")
            if let sql = updateTrigger(table) { try db.execute(sql: sql) }
        }
    }

    // A missing sync_state row would silently stop tracking, so it aborts the write instead.
    private static let guardRow = "SELECT RAISE(ABORT, 'Lekon sync bookkeeping is missing its sync_state row.') WHERE NOT EXISTS (SELECT 1 FROM sync_state WHERE id = 1);"
    private static let tick = "UPDATE sync_state SET last_hlc = lekon_hlc(last_hlc, device_id) WHERE id = 1;"
    private static let notApplying = "(SELECT applying FROM sync_state WHERE id = 1) IS NOT 1"
    private static func mark(_ table: Table, _ group: String, row: String, when condition: String? = nil) -> String {
        """
        INSERT INTO sync_clocks(tbl,row_id,grp,hlc,dirty) SELECT '\(table.name)', \(table.key(row)), '\(group)', last_hlc, 1 FROM sync_state WHERE id = 1\(condition.map { " AND (\($0))" } ?? "")
            ON CONFLICT(tbl,row_id,grp) DO UPDATE SET hlc = excluded.hlc, dirty = 1;
        """
    }
    /// BINARY, so a case-only change to a NOCASE column still counts as a change.
    private static func changed(_ columns: [String]) -> String { columns.map { "OLD.\($0) IS NOT NEW.\($0) COLLATE BINARY" }.joined(separator: " OR ") }

    private static func triggers(_ table: Table) -> String {
        func mark(_ group: String, row: String) -> String { Self.mark(table, group, row: row) }
        return """
            CREATE TRIGGER sync_\(table.name)_insert AFTER INSERT ON \(table.name) WHEN \(notApplying) BEGIN
            \(guardRow)
            \(tick)
            \(table.groups.map { mark($0.name, row: "NEW") }.joined(separator: "\n"))
            END;
            CREATE TRIGGER sync_\(table.name)_delete AFTER DELETE ON \(table.name) WHEN \(notApplying) BEGIN
            \(guardRow)
            \(tick)
            \(mark(table.deleteGroup, row: "OLD"))
            END;
            """ + (updateTrigger(table).map { "\n" + $0 } ?? "")
    }

    private static func updateTrigger(_ table: Table) -> String? {
        let updatable = table.groups.filter { !$0.columns.isEmpty }
        guard !updatable.isEmpty else { return nil }
        return """
            CREATE TRIGGER sync_\(table.name)_update AFTER UPDATE ON \(table.name) WHEN \(notApplying) AND (\(changed(updatable.flatMap(\.columns)))) BEGIN
            \(guardRow)
            \(tick)
            \(updatable.map { mark(table, $0.name, row: "NEW", when: changed($0.columns)) }.joined(separator: "\n"))
            END;
            """
    }

    /// `lekon_hlc(previous, device)`: the next clock after `previous` on this device. Every connection that writes the store must register it,
    /// so a tool writing the file without LekonStore fails with "no such function" instead of leaving a change unclocked.
    static func clockFunction(now: @escaping @Sendable () -> Date) -> DatabaseFunction {
        DatabaseFunction("lekon_hlc", argumentCount: 2, pure: false) { values in
            guard let device = String.fromDatabaseValue(values[1]), !device.isEmpty else { throw LekonError("lekon_hlc needs a device id.") }
            return HLC.next(after: String.fromDatabaseValue(values[0]), device: device, now: now())
        }
    }
}

/// The store's side of sync for `LekonSync` (docs/design/sync.md, phase 2): one write transaction with the schema check, a read, and the store's clock.
/// SPI, so the app and the MCP adapter never see it.
extension LekonStore {
    @_spi(Sync) public func syncWrite<T>(_ updates: (Database) throws -> T) throws -> T { try write(updates) }
    @_spi(Sync) public func syncRead<T>(_ value: (Database) throws -> T) throws -> T { try pool.read(value) }
    @_spi(Sync) public func syncNow() -> Date { now() }
}

/// Hybrid logical clock text: `<wall ms, 13 digits>-<counter, 4 hex>-<device id>`. Fixed width, so string order is time order.
@_spi(Sync) public enum HLC {
    public static func next(after previous: String?, device: String, now: Date) -> String {
        let wall = max(Int64(0), Int64((now.timeIntervalSince1970 * 1000).rounded(.down)))
        var millis = wall, counter = 0
        if let (lastMillis, lastCounter) = previous.flatMap(parse), lastMillis >= wall {
            millis = lastMillis; counter = lastCounter + 1
            if counter > 0xFFFF { millis += 1; counter = 0 }
        }
        return format(millis: millis, counter: counter, device: device)
    }
    public static func format(millis: Int64, counter: Int, device: String) -> String {
        let wall = String(millis), count = String(counter, radix: 16)
        return String(repeating: "0", count: max(0, 13 - wall.count)) + wall + "-" + String(repeating: "0", count: max(0, 4 - count.count)) + count + "-" + device
    }
    public static func parse(_ value: String) -> (Int64, Int)? {
        let parts = value.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 13, parts[1].count == 4, let millis = Int64(parts[0]), let counter = Int(parts[1], radix: 16) else { return nil }
        return (millis, counter)
    }
}
