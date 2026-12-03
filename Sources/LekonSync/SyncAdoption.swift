import Foundation
import GRDB
@_spi(Sync) import LekonCore

/// First sign-in (docs/design/sync.md §5): the file joins an account. No network: the phase 5 loop asks the account whether it holds data,
/// asks the user when both sides do, then calls `adopt` and syncs.
extension SyncReplica {
    /// What first sign-in needs to know about this file before it asks anything.
    public struct LocalSummary: Equatable, Sendable {
        /// The account the file belongs to, or nil while it is local-only.
        public var accountId: String?
        /// Tasks, projects and contexts in the store, archived ones included.
        public var rows: Int
        public var hasData: Bool { rows > 0 }
    }

    public func localSummary() throws -> LocalSummary {
        try store.syncRead { db in
            let rows = try ["tasks", "projects", "contexts"].reduce(0) { $0 + (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($1)") ?? 0) }
            return LocalSummary(accountId: try String.fetchOne(db, sql: "SELECT account_id FROM sync_state WHERE id = 1"), rows: rows)
        }
    }

    /// How the file joins the account.
    public enum Adoption: String, Sendable {
        /// "Merge this Mac into your account" (and, for a file of another account, "Add these tasks to this account"): every live row is marked
        /// to push, and the merge rules settle overlaps.
        case merge
        /// "Use your account's data on this Mac": the store is emptied, and the next pull fills it from the account. The backup keeps the old rows.
        case replace
    }

    /// Joins `account`: writes `Lekon-before-sync-<UTC time>.sqlite` beside the database when the store holds anything (`VACUUM INTO`, mode 0600),
    /// then in one transaction on the same connection rewrites any id that is not a lowercase UUID (with its references), sets `account_id`, a fresh
    /// `device_id` and the pull cursor 0, and either marks every group of every live row to push (`merge`, see `stampForFirstPush`) or empties the
    /// store (`replace`, with `applying = 1`, so nothing is marked). For `replace`, a write by another process between the copy and the transaction
    /// would be in neither, so the copy is discarded and the step runs again (three tries), as sign-out's Remove does. Returns the backup.
    @discardableResult
    public func adopt(account: String, as adoption: Adoption, backupName: String = SyncReplica.backupName(reason: "sync", at: Date())) throws -> URL? {
        let backup = store.syncDatabaseURL.deletingLastPathComponent().appendingPathComponent(backupName)
        for _ in 0..<3 {
            let done: Bool = try store.syncWriterConnection { db in
                let hasData = try ["tasks", "projects", "contexts"].contains { try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)") ?? 0 > 0 }
                let version = try Int.fetchOne(db, sql: "PRAGMA data_version")
                if hasData { try store.syncBackup(db, to: backup) }
                var committed = false
                do {
                    try db.inTransaction(.immediate) {
                        if adoption == .replace, hasData, try Int.fetchOne(db, sql: "PRAGMA data_version") != version { return .rollback }
                        let device = UUID().uuidString.lowercased()
                        try db.execute(sql: "UPDATE sync_state SET account_id = ?, device_id = ?, cursor = 0 WHERE id = 1", arguments: [account, device])
                        try db.execute(sql: "DELETE FROM sync_incoming")
                        switch adoption {
                        case .merge:
                            try Self.rewriteInvalidIds(db)
                            try Self.stamp(db, device: device, now: store.syncNow(), everyLiveRow: true)
                        case .replace:
                            try Self.empty(db)
                        }
                        committed = true
                        return .commit
                    }
                } catch {
                    try? FileManager.default.removeItem(at: backup)
                    throw error
                }
                if !committed { try? FileManager.default.removeItem(at: backup) }
                return committed
            }
            if done { return FileManager.default.fileExists(atPath: backup.path) ? backup : nil }
        }
        throw AdoptionBusy()
    }

    /// Another process kept writing while `replace` ran, every time it tried.
    public struct AdoptionBusy: Error, Equatable, Sendable, LocalizedError {
        public var errorDescription: String? { "Lekon's data kept changing while it tried to replace it with your account's, so nothing was changed. Try again." }
    }

    /// A clock more than the skew bound past this device's wall clock would be refused by the server for as long as it stays ahead (`clock_skew`).
    /// Such a clock comes from a time this Mac's clock ran fast. This gives every unpushed group that holds one a fresh clock from the wall clock, and
    /// moves `last_hlc` back to the newest clock that is not ahead, so later writes stamp the right time again. Returns how many groups it changed.
    @discardableResult
    public func restampClocksAhead() throws -> Int {
        try store.syncWrite { db in
            let device = try String.fetchOne(db, sql: "SELECT device_id FROM sync_state WHERE id = 1")!
            return try Self.stamp(db, device: device, now: store.syncNow(), everyLiveRow: false)
        }
    }

    // MARK: SQLite

    /// Marks rows to push and pulls clocks that run ahead back to now. With `everyLiveRow` (first sign-in), every group of every live row is marked
    /// dirty, and a group with no clock yet (a row from before migration `v5`, or one never edited since) gets one. A clock past the skew bound is
    /// replaced: on a live row only that group gets the fresh clock (a group in range keeps its own, so another device's newer edit to it still wins);
    /// on a deleted row its tombstone gets it and its other group clocks go, so it stays deleted. Without `everyLiveRow`, only dirty groups are looked at. Clean clocks the server already holds are never
    /// moved (the server accepted them, so they are not ahead).
    @discardableResult
    static func stamp(_ db: Database, device: String, now: Date, everyLiveRow: Bool) throws -> Int {
        let bound = Int64(((now.timeIntervalSince1970 + SyncValidation.maximumSkew) * 1000).rounded(.down))
        func ahead(_ clock: String) -> Bool { HLC.parse(clock).map { $0.0 > bound } ?? true }
        var clocks: [SyncKey: [String: (hlc: String, dirty: Bool)]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT tbl, row_id, grp, hlc, dirty FROM sync_clocks") {
            clocks[SyncKey(row["tbl"], row["row_id"]), default: [:]][row["grp"]] = (row["hlc"], (row["dirty"] as Int) != 0)
        }
        var live: [SyncKey: SyncTable] = [:]
        for table in SyncTable.all {
            for row in try Row.fetchAll(db, sql: "SELECT \(table.keys.joined(separator: ", ")) FROM \(table.name)") {
                live[SyncKey(table.name, table.keys.map { row[$0] as String }.joined(separator: "|"))] = table
            }
        }
        let current = try String.fetchOne(db, sql: "SELECT last_hlc FROM sync_state WHERE id = 1")
        let kept = (clocks.values.flatMap { $0.values.map(\.hlc) } + [current].compactMap { $0 }).filter { !ahead($0) }.max()
        let fresh = try HLC.next(after: kept, device: device, now: now)
        var changed = 0
        func set(_ key: SyncKey, _ group: String, _ clock: String, dirty: Bool) throws {
            try db.execute(sql: "INSERT INTO sync_clocks(tbl,row_id,grp,hlc,dirty) VALUES (?,?,?,?,?) ON CONFLICT(tbl,row_id,grp) DO UPDATE SET hlc = excluded.hlc, dirty = excluded.dirty",
                           arguments: [key.table, key.id, group, clock, dirty ? 1 : 0])
            changed += 1
        }
        for key in Set(clocks.keys).union(live.keys).sorted() {
            let groups = clocks[key] ?? [:]
            if let table = live[key] {
                // Only a group whose own clock runs ahead (or that has none yet) gets the fresh clock. A group in range keeps its clock, so a newer
                // edit another device made to it still wins; giving it the fresh clock would make this Mac's older value beat that edit.
                for group in table.groups.map(\.name) {
                    guard let old = groups[group] else {
                        if everyLiveRow { try set(key, group, fresh, dirty: true) }
                        continue
                    }
                    if (everyLiveRow || old.dirty) && ahead(old.hlc) {
                        try set(key, group, fresh, dirty: true)
                    } else if everyLiveRow, !old.dirty {
                        try set(key, group, old.hlc, dirty: true)
                    }
                }
                // A tombstone clock that runs ahead would outrank the row's data and delete it: a live row drops it.
                if let tombstone = groups[SyncTable.deleted], (everyLiveRow || tombstone.dirty) && ahead(tombstone.hlc) {
                    try db.execute(sql: "DELETE FROM sync_clocks WHERE tbl = ? AND row_id = ? AND grp = ?", arguments: [key.table, key.id, SyncTable.deleted])
                    changed += 1
                }
            } else {
                let deleted = key.table == "task_contexts" ? "present" : SyncTable.deleted
                guard let tombstone = groups[deleted], groups.contains(where: { (everyLiveRow || $0.value.dirty) && ahead($0.value.hlc) }) else { continue }
                try db.execute(sql: "DELETE FROM sync_clocks WHERE tbl = ? AND row_id = ? AND grp != ?", arguments: [key.table, key.id, deleted])
                try set(key, deleted, fresh, dirty: tombstone.dirty || everyLiveRow)
            }
        }
        if changed > 0 || current.map(ahead) == true {
            try db.execute(sql: "UPDATE sync_state SET last_hlc = ? WHERE id = 1", arguments: [changed > 0 ? fresh : kept])
        }
        return changed
    }

    /// Only hand-made test data has ids that are not lowercase UUIDs (sync.md §5, step 2). Each such project, context or task gets one (its own,
    /// lowercased, when that is a UUID nobody uses), with every reference to it, and its old clocks go: the row is stamped afresh right after.
    private static func rewriteInvalidIds(_ db: Database) throws {
        var renamed: [String: [String: String]] = [:]
        for table in ["projects", "contexts", "tasks"] {
            var used = Set(try String.fetchAll(db, sql: "SELECT id FROM \(table)"))
            for id in used.sorted() where !SyncValidation.isUUID(id) {
                let lower = id.lowercased()
                let next = SyncValidation.isUUID(lower) && !used.contains(lower) ? lower : UUID().uuidString.lowercased()
                used.insert(next)
                renamed[table, default: [:]][id] = next
            }
        }
        guard !renamed.isEmpty else { return }
        try db.execute(sql: "UPDATE sync_state SET applying = 1 WHERE id = 1")
        try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
        for (old, new) in renamed["projects"] ?? [:] {
            try db.execute(sql: "UPDATE projects SET id = ? WHERE id = ?", arguments: [new, old])
            try db.execute(sql: "UPDATE tasks SET project = ? WHERE project = ?", arguments: [new, old])
            try db.execute(sql: "DELETE FROM sync_clocks WHERE tbl = 'projects' AND row_id = ?", arguments: [old])
        }
        for (old, new) in renamed["contexts"] ?? [:] {
            try db.execute(sql: "UPDATE contexts SET id = ? WHERE id = ?", arguments: [new, old])
            try db.execute(sql: "UPDATE task_contexts SET context_id = ? WHERE context_id = ?", arguments: [new, old])
            try db.execute(sql: "DELETE FROM sync_clocks WHERE tbl = 'contexts' AND row_id = ?", arguments: [old])
        }
        for (old, new) in renamed["tasks"] ?? [:] {
            try db.execute(sql: "UPDATE tasks SET id = ? WHERE id = ?", arguments: [new, old])
            try db.execute(sql: "UPDATE tasks SET merged_into = ? WHERE merged_into = ?", arguments: [new, old])
            for table in ["task_contexts", "commitments", "proposals", "capture_requests"] {
                try db.execute(sql: "UPDATE \(table) SET task_id = ? WHERE task_id = ?", arguments: [new, old])
            }
            try db.execute(sql: "DELETE FROM sync_clocks WHERE tbl = 'tasks' AND row_id = ?", arguments: [old])
        }
        // Tag links and commitments are keyed by their task and context ids, so their clocks under the old ids go too.
        for row in try Row.fetchAll(db, sql: "SELECT tbl, row_id FROM sync_clocks WHERE tbl IN ('task_contexts', 'commitments')") {
            let key = SyncKey(row["tbl"], row["row_id"])
            let parts = key.parts
            if parts.count != 2 || !SyncValidation.isUUID(parts[0]) || (key.table == "task_contexts" && !SyncValidation.isUUID(parts[1])) {
                try db.execute(sql: "DELETE FROM sync_clocks WHERE tbl = ? AND row_id = ?", arguments: [key.table, key.id])
            }
        }
        try db.execute(sql: "UPDATE sync_state SET applying = 0 WHERE id = 1")
    }

    /// Empties the synced tables, the rows that hang off them on this device, and the sync bookkeeping, without marking anything to push.
    private static func empty(_ db: Database) throws {
        try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
        try db.execute(sql: "UPDATE sync_state SET applying = 1 WHERE id = 1")
        for table in ["task_contexts", "commitments", "proposals", "tasks", "projects", "contexts", "sync_clocks", "sync_incoming", "sync_tombstones"] {
            try db.execute(sql: "DELETE FROM \(table)")
        }
        // The capture journal stays, so a retried MCP capture is still recognised, but lets go of the tasks.
        try db.execute(sql: "UPDATE capture_requests SET task_id = NULL")
        try db.execute(sql: "UPDATE sync_state SET applying = 0, last_hlc = NULL WHERE id = 1")
    }
}
