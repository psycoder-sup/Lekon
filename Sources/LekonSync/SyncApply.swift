import Foundation

/// What happened to the push that ran just before this pull. The client always pushes before it applies a pull, so its own tombstones reach the server first.
public enum LastPush: String, Codable, Sendable {
    case accepted
    /// The server refused this device's clock as too far ahead. The apply stops rather than guess (`SyncApplyError.pushFirst`).
    case refusedClockSkew = "refused_clock_skew"
    /// The account may not write (beta ended or subscription lapsed). Reading never stops, so the apply always goes ahead.
    case refusedNotEntitled = "refused_not_entitled"
    /// The push would have left two active contexts with one label. The pull brings the other context, and the apply deduplicates.
    case refusedConflict = "refused_conflict"
    /// The server is past its 450 MB push block (sync.md §7) and refused changes that add data. Like `refusedNotEntitled`, the apply goes ahead.
    case refusedDatabaseFull = "refused_database_full"
}

public enum SyncApplyError: Error, Equatable, LocalizedError, Sendable {
    /// A pulled row uses a row this device deleted and has not pushed, so it has no copy to bring back. Push, then pull again.
    case pushFirst(SyncKey)
    /// A pulled row uses a row neither this device nor the pull has. The staged pull is kept and nothing is applied.
    case missingReference(SyncKey)
    /// The rules kept writing pass after pass. They cannot by construction; this stops a bug from looping.
    case rulesDidNotSettle
    public var errorDescription: String? {
        switch self {
        case .pushFirst(let key): "Sync must send this Mac's changes before it can apply the pulled ones (\(key))."
        case .missingReference(let key): "A pulled change refers to \(key), which this Mac does not have. Nothing was applied."
        case .rulesDidNotSettle: "Sync could not settle the pulled changes. Nothing was applied."
        }
    }
}

public struct SyncApplyResult: Equatable, Sendable {
    /// Every row of the model after the apply, pulled changes and rule writes included.
    public var records: [SyncKey: SyncRecord]
    /// The rows that differ from the model before the apply.
    public var changed: Set<SyncKey>
    /// The new `last_hlc`: past every pulled clock and every rule write.
    public var lastClock: String?
}

/// Applying pulled rows to a replica's model (docs/design/sync.md §3, "Other rules"). Pure: the SQLite side is `SyncReplica`, and the JSON
/// vectors in `Tests/Fixtures/sync-vectors/apply.json` pin this function for every other implementation.
///
/// After the merge, the rules run until nothing changes. Each rule writes like a local edit: one fresh clock per pass, the groups it changes marked dirty,
/// so the next push sends them and every device ends with the same rows.
/// 1. A tombstoned task removes its tag links and commitments, and clears `merged_into` on tasks merged into it.
/// 2. A tombstoned project or context that a live row still uses comes back archived, from the columns the pulled tombstone carried
///    (`SyncReplica` keeps them after the row is gone). With no columns: when this device deleted the row and its tombstone is still dirty
///    (never pushed), after a clock-skew refusal the apply stops (`pushFirst`); otherwise the task leaves the project, with a line in its notes
///    saying why, and a tag link to such a context is removed. A tombstone with no columns that is not dirty stops the apply (`missingReference`).
/// 3. Active contexts that share a label (ASCII case folded) keep the smallest id; the others are archived and their tag links move to it.
public enum SyncApply {
    public static let projectRemovedNote = "Lekon took this task out of its project: the project was undone on this device before sync could share it."

    /// `clockBound` is the time a pulled clock may not run more than five minutes past: the server's time from the pull when the caller has it
    /// (phase 5), so a Mac whose own clock is behind still applies what the server accepted; `now` when it is nil. Rule writes always stamp `now`.
    public static func run(local: [SyncRecord], incoming: [SyncRow], device: String, lastClock: String?, now: Date, clockBound: Date? = nil, lastPush: LastPush) throws -> SyncApplyResult {
        for row in incoming { try SyncValidation.check(row, now: clockBound ?? now) }
        let before = Dictionary(local.map { ($0.key, $0) }, uniquingKeysWith: { $1 })
        var remote: [SyncKey: SyncRow] = [:]
        for row in incoming { remote[row.key] = SyncMerge.merge(remote[row.key], row) }
        var rules = Rules(records: before, device: device, clock: lastClock, now: now, lastPush: lastPush)
        for row in remote.values { for clock in row.clocks.values { rules.clock = SyncClock.latest(rules.clock, clock) } }
        for (key, theirs) in remote {
            let merged = SyncMerge.merge(before[key]?.row, theirs)
            let groups = SyncTable.named(key.table)?.groupNames ?? []
            // A group the server already holds as merged is clean; anything else this device still has to push.
            // A tombstoned row only ever pushes its tombstone.
            let dirty = Set(groups.filter { SyncMerge.group($0, of: merged) != SyncMerge.group($0, of: theirs) && merged.clocks[$0] != nil && (!merged.isTombstoned || $0 == SyncTable.deleted) })
            rules.records[key] = SyncRecord(row: merged, dirty: dirty)
        }
        try rules.enforce()
        let changed = Set(rules.records.keys.filter { before[$0] != rules.records[$0] })
        return SyncApplyResult(records: rules.records, changed: changed, lastClock: rules.clock)
    }
}

private struct Rules {
    var records: [SyncKey: SyncRecord]
    let device: String
    var clock: String?
    let now: Date
    let lastPush: LastPush
    /// This pass's clock, made on the first write of the pass.
    private var stamp: String?

    init(records: [SyncKey: SyncRecord], device: String, clock: String?, now: Date, lastPush: LastPush) {
        self.records = records; self.device = device; self.clock = clock; self.now = now; self.lastPush = lastPush
    }

    mutating func enforce() throws {
        for _ in 0..<20 {
            stamp = nil
            try pass()
            guard stamp != nil else { return }
        }
        throw SyncApplyError.rulesDidNotSettle
    }

    private func live(_ table: String) -> [SyncRecord] { records.values.filter { $0.key.table == table && $0.row.isLive }.sorted { $0.key < $1.key } }
    private func isLive(_ key: SyncKey) -> Bool { records[key]?.row.isLive == true }

    private mutating func tick() throws -> String {
        if let stamp { return stamp }
        let next = try SyncClock.next(after: clock, device: device, now: now)
        stamp = next; clock = next
        return next
    }

    private mutating func set(_ key: SyncKey, _ group: String, _ values: [String: SyncValue]) throws {
        let clock = try tick()
        var record = records[key] ?? SyncRecord(row: SyncRow(table: key.table, id: key.id))
        for (column, value) in values { record.row.fields[column] = value }
        record.row.clocks[group] = clock
        record.dirty.insert(group)
        records[key] = record
    }

    private mutating func tombstone(_ key: SyncKey) throws {
        let clock = try tick()
        guard var record = records[key] else { return }
        record.row.clocks[SyncTable.deleted] = clock
        record.dirty = [SyncTable.deleted]
        records[key] = record
    }

    private mutating func pass() throws {
        let tasks = Set(live("tasks").map(\.key.id))

        // 1. Children of tombstoned tasks.
        for link in live("task_contexts") where !tasks.contains(link.key.parts[0]) {
            try requireRecord(SyncKey("tasks", link.key.parts[0]))
            try set(link.key, "present", ["present": .bool(false)])
        }
        for commitment in live("commitments") where !tasks.contains(commitment.key.parts[0]) {
            try requireRecord(SyncKey("tasks", commitment.key.parts[0]))
            try tombstone(commitment.key)
        }
        for task in live("tasks") {
            guard let target = task.row.text("merged_into"), !tasks.contains(target) else { continue }
            try requireRecord(SyncKey("tasks", target))
            var state = SyncMerge.group("state", of: task.row).values
            state["merged_into"] = .null
            try set(task.key, "state", state)
        }

        // 2. Projects and contexts a live row still uses.
        for task in live("tasks") {
            guard let project = task.row.text("project_id"), !isLive(SyncKey("projects", project)) else { continue }
            if try revive(SyncKey("projects", project)) { continue }
            try set(task.key, "project", ["project_id": .null])
            let notes = task.row.text("notes").map { $0.isEmpty ? SyncApply.projectRemovedNote : $0 + "\n\n" + SyncApply.projectRemovedNote } ?? SyncApply.projectRemovedNote
            try set(task.key, "notes", ["notes": .text(notes)])
        }
        for link in live("task_contexts") {
            let context = SyncKey("contexts", link.key.parts[1])
            guard !isLive(context) else { continue }
            if try revive(context) { continue }
            try set(link.key, "present", ["present": .bool(false)])
        }

        // 3. One active context per label.
        let active = live("contexts").filter { $0.row.fields["archived"] != .bool(true) }
        for (_, same) in Dictionary(grouping: active, by: { SyncLabel.fold($0.row.text("label") ?? "") }).sorted(by: { $0.key < $1.key }) where same.count > 1 {
            let keep = same.min { $0.key.id < $1.key.id }!.key.id
            for other in same where other.key.id != keep {
                try set(other.key, "archived", ["archived": .bool(true)])
                for link in live("task_contexts") where link.key.parts[1] == other.key.id {
                    try set(link.key, "present", ["present": .bool(false)])
                    let moved = SyncKey("task_contexts", "\(link.key.parts[0])|\(keep)")
                    if !isLive(moved) { try set(moved, "present", ["present": .bool(true)]) }
                }
            }
        }
    }

    private func requireRecord(_ key: SyncKey) throws {
        guard records[key] != nil else { throw SyncApplyError.missingReference(key) }
    }

    /// Brings back a tombstoned project or context as archived. False when there is no copy to bring back and the caller must remove the reference instead.
    private mutating func revive(_ key: SyncKey) throws -> Bool {
        guard let record = records[key] else { throw SyncApplyError.missingReference(key) }
        if !record.row.fields.isEmpty {
            try set(key, "archived", ["archived": .bool(true)])
            return true
        }
        // Only a tombstone this device made and never pushed may cost the reference. Any other row without columns is one this device
        // should have a copy of, so nothing is guessed.
        guard record.dirty.contains(SyncTable.deleted) else { throw SyncApplyError.missingReference(key) }
        guard lastPush != .refusedClockSkew else { throw SyncApplyError.pushFirst(key) }
        return false
    }
}
