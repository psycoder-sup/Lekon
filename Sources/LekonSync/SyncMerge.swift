import Foundation
@_spi(Sync) import LekonCore

/// Hybrid logical clocks (docs/design/sync.md §3, "Clock"). The text form is fixed width, so string order is time order.
public enum SyncClock {
    /// The next clock this device stamps, after `previous` and never behind the wall clock.
    /// Throws on a `previous` that is not a valid clock rather than fall back to the wall clock and go backwards.
    public static func next(after previous: String?, device: String, now: Date) throws -> String { try HLC.next(after: previous, device: device, now: now) }
    /// The later of two clocks. A device takes the latest clock it pulls as its `last_hlc`, so its next write orders after everything it has seen.
    public static func latest(_ a: String?, _ b: String?) -> String? {
        guard let a else { return b }
        guard let b else { return a }
        return max(a, b)
    }
}

/// Last writer wins per field group (docs/design/sync.md §3, "Merge"). The same function runs on the server (`sync_push`) and in a client's apply.
public enum SyncMerge {
    /// One group of a row: its clock and the values of its columns.
    public struct GroupValue: Equatable, Sendable {
        public var clock: String?
        public var values: [String: SyncValue]
    }

    public static func group(_ name: String, of row: SyncRow) -> GroupValue {
        let columns = SyncTable.named(row.table)?.group(name)?.columns.map(\.wire) ?? []
        return GroupValue(clock: row.clocks[name], values: row.fields.filter { columns.contains($0.key) })
    }

    /// Merges `incoming` into `current`. For each group the greater clock wins; a missing clock loses to any clock, and equal clocks are the same write,
    /// so `current` keeps its own. `meta` is a join on both sides.
    public static func merge(_ current: SyncRow?, _ incoming: SyncRow) -> SyncRow {
        guard var result = current else { return incoming }
        guard let table = SyncTable.named(incoming.table) else { return result }
        for name in table.groupNames {
            let mine = result.clocks[name], theirs = incoming.clocks[name]
            if let group = table.group(name), group.join {
                join(&result, incoming, group)
                continue
            }
            guard let theirs, mine.map({ theirs > $0 }) ?? true else { continue }
            result.clocks[name] = theirs
            for column in table.group(name)?.columns ?? [] {
                result.fields[column.wire] = incoming.fields[column.wire]
            }
        }
        return result
    }

    /// `updated_at` is the latest of both, `created_at` the earliest with the `source` that came with it, and the clock the later one.
    private static func join(_ result: inout SyncRow, _ incoming: SyncRow, _ group: SyncTable.Group) {
        guard let theirs = incoming.clocks[group.name] else { return }
        guard let mine = result.clocks[group.name] else {
            result.clocks[group.name] = theirs
            for column in group.columns { result.fields[column.wire] = incoming.fields[column.wire] }
            return
        }
        result.clocks[group.name] = max(mine, theirs)
        let latest = [result.fields["updated_at"]?.number, incoming.fields["updated_at"]?.number].compactMap { $0 }.max()
        result.fields["updated_at"] = latest.map { .number($0) } ?? .null
        // Total order, so the join commutes: a missing created_at sorts last, and a null source before any text, the empty string included.
        // Text compares by UTF-8 bytes, as every implementation can.
        func precedes(_ a: SyncRow, _ b: SyncRow) -> Bool {
            let (x, y) = (a.fields["created_at"]?.number ?? .infinity, b.fields["created_at"]?.number ?? .infinity)
            if x != y { return x < y }
            switch (a.fields["source"]?.text, b.fields["source"]?.text) {
            case (nil, nil), (.some, nil): return false
            case (nil, .some): return true
            case (.some(let p), .some(let q)): return p.utf8.lexicographicallyPrecedes(q.utf8)
            }
        }
        if precedes(incoming, result) {
            result.fields["created_at"] = incoming.fields["created_at"] ?? .null
            result.fields["source"] = incoming.fields["source"] ?? .null
        }
    }
}
