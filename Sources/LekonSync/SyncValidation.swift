import Foundation
@_spi(Sync) import LekonCore

/// A pulled row that breaks the wire rules (`Tests/Fixtures/sync-vectors/README.md`, "Input rules"). Nothing from its page is staged or applied.
public struct SyncInputError: Error, Equatable, LocalizedError, Sendable {
    public let table: String
    public let id: String
    public let reason: String
    public var errorDescription: String? { "Sync received a row it cannot use (\(table)/\(id): \(reason)). Nothing was applied." }
}

/// Every pulled row is checked before it is staged and again before it is applied: a malformed row must never crash the apply,
/// reach SQL as a name, or overflow a column.
public enum SyncValidation {
    public static func check(_ row: SyncRow) throws {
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
        }
        if row.fields.isEmpty {
            guard table.hasTombstone, row.clocks.keys.allSatisfy({ $0 == SyncTable.deleted }) else { throw fail("a row without fields carries only its deleted clock") }
            return
        }
        for group in table.groups {
            let present = group.columns.filter { row.fields[$0.wire] != nil }
            if row.clocks[group.name] != nil {
                guard present.count == group.columns.count else { throw fail("group \(group.name) is missing a column") }
            } else {
                guard present.isEmpty else { throw fail("group \(group.name) has fields but no clock") }
            }
            for column in present { try checkValue(row.fields[column.wire]!, column, fail) }
        }
        let known = Set(table.groups.flatMap(\.columns).map(\.wire))
        if let unknown = row.fields.keys.first(where: { !known.contains($0) }) { throw fail("unknown field \(unknown)") }
        if table.name == "task_contexts", row.clocks["present"] == nil { throw fail("a tag link needs its present clock") }
    }

    private static func checkValue(_ value: SyncValue, _ column: SyncTable.Column, _ fail: (String) -> SyncInputError) throws {
        let ok: Bool
        switch (column.kind, value) {
        case (.flag, .bool): ok = true
        case (.flag, _): ok = false
        case (_, .null): ok = true
        case (.text, .text(let text)): ok = !["project_id", "merged_into"].contains(column.wire) || isUUID(text)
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
