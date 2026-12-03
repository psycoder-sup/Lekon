import Foundation
import GRDB
@_spi(Sync) import LekonCore
@testable import LekonSync

/// The server side of the protocol in memory, for tests: `sync_push` merges each row by group clock under one per-account sequence, and refuses a push
/// that would leave two active contexts with one label (checked at the end, so a swap passes). `sync_pull` pages rows after a cursor.
/// A tombstoned row keeps its columns, so a pull carries the data a client needs to bring it back.
final class FakeServer {
    let world = WorldClock()
    private(set) var rows: [SyncKey: (row: SyncRow, seq: Int64)] = [:]
    private(set) var seq: Int64 = 0

    func push(_ changes: [SyncRow]) -> Bool {
        var next = rows, sequence = seq
        for change in changes {
            let merged = SyncMerge.merge(next[change.key]?.row, change)
            guard merged != next[change.key]?.row else { continue }
            sequence += 1
            next[change.key] = (merged, sequence)
        }
        let active = next.values.map(\.row).filter { $0.table == "contexts" && $0.isLive && $0.fields["archived"] != .bool(true) }
        guard Set(active.map { SyncLabel.fold($0.text("label") ?? "") }).count == active.count else { return false }
        rows = next; seq = sequence
        return true
    }

    func pull(after cursor: Int64, limit: Int) -> (page: [PulledRow], hasMore: Bool) {
        let newer = rows.values.filter { $0.seq > cursor }.sorted { $0.seq < $1.seq }
        return (newer.prefix(limit).map { PulledRow(row: $0.row, serverSeq: $0.seq) }, newer.count > limit)
    }

    var liveRows: [SyncRow] { rows.values.map(\.row).filter(\.isLive).sorted { $0.key < $1.key } }
}

/// One wall clock for every device in a test, as in the real world: it moves forward on every reading, so each write gets a new updated_at.
final class WorldClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = testStart
    func tick() -> Date { lock.withLock { current = current.addingTimeInterval(1); return current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// A device's view of the world clock, off by a fixed `skew` (kept within the design's five-minute bound).
final class DeviceClock: @unchecked Sendable {
    let world: WorldClock
    let skew: TimeInterval
    init(_ world: WorldClock, skew: TimeInterval) { self.world = world; self.skew = skew }
    func next() -> Date { world.tick().addingTimeInterval(skew) }
    /// Moves the shared world clock, so every device of the test moves with it.
    func advance(_ seconds: TimeInterval) { world.advance(seconds) }
}

let testStart = ISO8601DateFormatter().date(from: "2026-10-30T03:00:00Z")!
let testZone = TimeZone(identifier: "Asia/Seoul")!

/// One device: its own database file, clock, and sync state.
final class Device {
    let name: String
    let clock: DeviceClock
    let store: LekonStore
    let sync: SyncReplica
    var undos: [CommandUndo] = []
    var online = true
    var entitled = true
    var skewed = false
    var lastPush = LastPush.accepted

    init(_ name: String, skew: TimeInterval = 0, on server: FakeServer) throws {
        self.name = name
        let clock = DeviceClock(server.world, skew: skew)
        self.clock = clock
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-sync-\(UUID().uuidString)/db.sqlite")
        store = try LekonStore.open(databaseURL: url, origin: name, now: { clock.next() }, timeZone: testZone)
        sync = SyncReplica(store: store)
    }

    /// Push before pull, as the sync loop will: pages of a few rows, so both a split push and a staged multi-page pull are exercised.
    @discardableResult func sync(with server: FakeServer, pushPage: Int = 7, pullPage: Int = 5) throws -> SyncReplica.Applied {
        var last = LastPush.accepted
        for _ in 0..<1000 {
            let changes = try sync.pendingChanges(limit: pushPage)
            if changes.isEmpty { break }
            if skewed { last = .refusedClockSkew; break }
            if !entitled { last = .refusedNotEntitled; break }
            guard server.push(changes) else { last = .refusedConflict; break }
            try sync.acknowledge(changes)
        }
        var cursor = try sync.pullCursor()
        while true {
            let (page, more) = server.pull(after: cursor, limit: pullPage)
            try sync.stage(page)
            cursor = page.last?.serverSeq ?? cursor
            if !more { break }
        }
        lastPush = last
        return try sync.applyStaged(lastPush: last)
    }

    /// Every domain row, the way a user would see the store, without the local `seq`.
    func dump() throws -> [String] {
        try store.syncRead { db in
            var lines: [String] = []
            for (table, order) in [("projects", "id"), ("contexts", "id"), ("tasks", "id"), ("task_contexts", "task_id, context_id"), ("commitments", "task_id, local_day")] {
                for row in try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY \(order)") {
                    lines.append(table + " " + row.columnNames.filter { $0 != "seq" }.map { "\($0)=\(row[$0] as DatabaseValue)" }.joined(separator: " "))
                }
            }
            return lines
        }
    }

    /// Store invariants that must hold after every apply.
    func violations() throws -> [String] {
        try store.syncRead { db in
            var problems: [String] = []
            for row in try Row.fetchAll(db, sql: "PRAGMA foreign_key_check") { problems.append("foreign key: \(row)") }
            if let row = try Row.fetchOne(db, sql: "PRAGMA integrity_check"), (row[0] as String) != "ok" { problems.append("integrity: \(row)") }
            let labels = try String.fetchAll(db, sql: "SELECT label FROM contexts WHERE archived = 0").map(SyncLabel.fold)
            if Set(labels).count != labels.count { problems.append("duplicate active labels \(labels)") }
            if try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks WHERE status = 'waiting_for' AND (waiting_on IS NULL OR trim(waiting_on) = '')")! > 0 { problems.append("waiting_for without waiting_on") }
            if try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks WHERE status = 'scheduled' AND due_day IS NULL AND due_at IS NULL")! > 0 { problems.append("scheduled without due") }
            if try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks WHERE due_day IS NOT NULL AND due_at IS NOT NULL")! > 0 { problems.append("due_day and due_at both set") }
            if try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM commitments c WHERE committed_at IS NULL OR time_zone IS NULL OR NOT EXISTS (SELECT 1 FROM tasks t WHERE t.id = c.task_id)")! > 0 { problems.append("commitment without its task or commit time") }
            if try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks WHERE merged_into IS NOT NULL AND status != 'dropped'")! > 0 { problems.append("merged_into on a task that is not dropped") }
            if try Int.fetchOne(db, sql: "SELECT applying FROM sync_state")! != 0 { problems.append("applying left on") }
            return problems
        }
    }
}
