import Foundation
@_spi(Sync) import LekonCore

/// A pulled row that breaks the wire rules (`Tests/Fixtures/sync-vectors/README.md`, "Input rules"). Nothing from its page is staged or applied.
public struct SyncInputError: Error, Equatable, LocalizedError, Sendable {
    public let table: String
    public let id: String
    public let reason: String
    public var errorDescription: String? { "Sync received a row it cannot use (\(table)/\(id): \(reason)). Nothing was applied." }
}

/// A row of this device's own store that breaks the wire rules. `pendingChanges` throws it rather than send the row to other devices.
public struct SyncLocalRowError: Error, Equatable, LocalizedError, Sendable {
    public let table: String
    public let id: String
    public let reason: String
    public var errorDescription: String? { "Sync cannot send a row on this Mac (\(table)/\(id): \(reason)). Nothing was sent." }
}

/// Every pulled row is checked before it is staged and again before it is applied: a malformed row must never crash the apply,
/// reach SQL as a name, overflow a column, break a table's CHECK or NOT NULL rule, or push this device's clock out of range.
/// Every row this device pushes is checked too, so a bad local row never reaches another device.
public enum SyncValidation {
    /// The design's skew bound (§3, "Clock"): the server refuses a change whose clock is more than this ahead of its own time,
    /// and a client refuses a pulled clock more than this ahead of its own.
    public static let maximumSkew: TimeInterval = 5 * 60

    /// With `now`, a clock more than `maximumSkew` ahead of it is refused as well: it would become this device's `last_hlc`.
    public static func check(_ row: SyncRow, now: Date? = nil) throws {
        func fail(_ reason: String) -> SyncInputError { SyncInputError(table: row.table, id: row.id, reason: reason) }
        guard let table = SyncTable.named(row.table) else { throw fail("unknown table") }
        let parts = row.id.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == table.keys.count else { throw fail("the id needs \(table.keys.count) part(s)") }
        for (key, part) in zip(table.keys, parts) {
            guard key == "local_day" ? isDay(part) : isUUID(part) else { throw fail("\(key) is not valid") }
        }
        for (group, clock) in row.clocks {
            guard table.groupNames.contains(group) else { throw fail("unknown group \(group)") }
            guard isClock(clock) else { throw fail("the \(group) clock is not valid") }
            if let now, let (millis, _) = HLC.parse(clock), Double(millis) > (now.timeIntervalSince1970 + maximumSkew) * 1000 {
                throw fail("the \(group) clock is more than five minutes ahead of this device's clock")
            }
        }
        if row.fields.isEmpty {
            guard table.hasTombstone, row.clocks.keys.allSatisfy({ $0 == SyncTable.deleted }) else { throw fail("a row without fields carries only its deleted clock") }
            return
        }
        // A row with fields is whole: every group with its clock and every column, so a row this device does not have yet can always be written.
        for group in table.groups {
            guard row.clocks[group.name] != nil else { throw fail("group \(group.name) has no clock") }
            for column in group.columns {
                guard let value = row.fields[column.wire] else { throw fail("group \(group.name) is missing \(column.wire)") }
                try checkValue(value, column, fail)
            }
        }
        let known = Set(table.groups.flatMap(\.columns).map(\.wire))
        if let unknown = row.fields.keys.first(where: { !known.contains($0) }) { throw fail("unknown field \(unknown)") }
        try checkDomain(row, fail)
    }

    /// Checks a row of this device before it is pushed: the same rules, but a clock of its own is never refused for being ahead.
    public static func checkLocal(_ row: SyncRow) throws {
        do { try check(row) } catch let error as SyncInputError {
            throw SyncLocalRowError(table: error.table, id: error.id, reason: error.reason)
        }
    }

    /// The store's own rules (its CHECK and NOT NULL constraints and `LekonStore.validate`), so a pulled row can never fail its write.
    private static func checkDomain(_ row: SyncRow, _ fail: (String) -> SyncInputError) throws {
        func text(_ field: String) -> String? { row.fields[field]?.text }
        func filled(_ field: String) -> Bool { !(text(field)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
        func present(_ field: String) -> Bool { row.fields[field] != .null }
        switch row.table {
        case "tasks":
            guard filled("title") else { throw fail("a task needs a title") }
            guard let status = text("status"), TaskStatus(rawValue: status) != nil else { throw fail("unknown status") }
            if status == TaskStatus.waitingFor.rawValue, !filled("waiting_on") { throw fail("waiting_for needs waiting_on") }
            if status == TaskStatus.scheduled.rawValue, !present("due_day"), !present("due_at") { throw fail("scheduled needs a due date") }
            if present("due_day"), present("due_at") { throw fail("a task has either due_day or due_at") }
            if let estimate = row.fields["estimate_minutes"]?.number, estimate <= 0 { throw fail("estimate_minutes must be positive") }
            guard present("source"), present("created_at"), present("updated_at") else { throw fail("a task needs source, created_at and updated_at") }
        case "projects": guard filled("title") else { throw fail("a project needs a title") }
        case "contexts": guard filled("label") else { throw fail("a context needs a label") }
        case "commitments": guard present("committed_at"), filled("time_zone") else { throw fail("a commitment needs committed_at and time_zone") }
        default: break
        }
    }

    private static func checkValue(_ value: SyncValue, _ column: SyncTable.Column, _ fail: (String) -> SyncInputError) throws {
        let ok: Bool
        switch (column.kind, value) {
        case (.flag, .bool): ok = true
        case (.flag, _): ok = false
        case (_, .null): ok = true
        // U+0000 cannot be stored as Postgres text, so a row with one could never be pushed and would hold up every push after it.
        case (.text, .text(let text)): ok = !text.unicodeScalars.contains("\u{0}") && (!["project_id", "merged_into"].contains(column.wire) || isUUID(text))
        case (.real, .number(let number)): ok = number.isFinite
        case (.integer, .number(let number)): ok = Int64(exactly: number) != nil
        default: ok = false
        }
        guard ok else { throw fail("\(column.wire) has a value of the wrong kind") }
    }

    /// A lowercase UUID: 8-4-4-4-12 hex digits.
    static func isUUID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 36 else { return false }
        return bytes.enumerated().allSatisfy { index, byte in
            [8, 13, 18, 23].contains(index) ? byte == 45 : (48...57).contains(byte) || (97...102).contains(byte)
        }
    }

    static func isDay(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        return bytes.count == 10 && bytes.enumerated().allSatisfy { index, byte in [4, 7].contains(index) ? byte == 45 : (48...57).contains(byte) }
    }

    /// `HLC.parse`'s strict form with a lowercase UUID device id.
    static func isClock(_ value: String) -> Bool {
        guard HLC.parse(value) != nil else { return false }
        return isUUID(String(value.dropFirst(19)))
    }
}
