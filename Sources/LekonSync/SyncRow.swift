import Foundation

/// A field value on the wire: JSON null, a boolean, a number, or a string. Timestamps are epoch seconds, sent unchanged.
public enum SyncValue: Codable, Hashable, Sendable {
    case null, bool(Bool), number(Double), text(String)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else { self = .text(try container.decode(String.self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .text(let value): try container.encode(value)
        }
    }
    public var number: Double? { if case .number(let value) = self { value } else { nil } }
    public var text: String? { if case .text(let value) = self { value } else { nil } }
}

/// One row as it travels: its fields by wire name and one clock per field group.
/// A tombstone carries only its `deleted` clock. A row is deleted when that clock is newer than every other clock it has;
/// `deleted` on the wire is computed from the clocks and ignored when read.
public struct SyncRow: Codable, Hashable, Sendable {
    public var table: String
    public var id: String
    public var fields: [String: SyncValue]
    public var clocks: [String: String]
    public init(table: String, id: String, fields: [String: SyncValue] = [:], clocks: [String: String] = [:]) {
        self.table = table; self.id = id; self.fields = fields; self.clocks = clocks
    }
    public var key: SyncKey { SyncKey(table, id) }

    /// The tombstone's clock is newer than every other group's: a later edit to any group brings the row back.
    public var isTombstoned: Bool {
        guard let deleted = clocks[SyncTable.deleted] else { return false }
        return clocks.allSatisfy { $0.key == SyncTable.deleted || $0.value < deleted }
    }
    /// A tag link is live while `present` is true; any other row while it has data and is not tombstoned.
    public var isLive: Bool {
        if table == "task_contexts" { return fields["present"] == .bool(true) }
        return !isTombstoned && !fields.isEmpty
    }
    public func text(_ field: String) -> String? { fields[field]?.text }

    enum CodingKeys: String, CodingKey { case table, id, fields, clocks, deleted }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        table = try container.decode(String.self, forKey: .table)
        id = try container.decode(String.self, forKey: .id)
        fields = try container.decodeIfPresent([String: SyncValue].self, forKey: .fields) ?? [:]
        clocks = try container.decodeIfPresent([String: String].self, forKey: .clocks) ?? [:]
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(table, forKey: .table)
        try container.encode(id, forKey: .id)
        try container.encode(fields, forKey: .fields)
        try container.encode(clocks, forKey: .clocks)
        try container.encode(isTombstoned, forKey: .deleted)
    }
}

/// A row in a replica's model, with the groups this replica has changed and the server has not acknowledged yet.
public struct SyncRecord: Codable, Hashable, Sendable {
    public var row: SyncRow
    public var dirty: Set<String>
    public init(row: SyncRow, dirty: Set<String> = []) { self.row = row; self.dirty = dirty }
    public var key: SyncKey { row.key }
}

/// A row from `sync_pull` with the per-account sequence of its last change.
public struct PulledRow: Codable, Hashable, Sendable {
    public var row: SyncRow
    public var serverSeq: Int64
    public init(row: SyncRow, serverSeq: Int64) { self.row = row; self.serverSeq = serverSeq }
    enum CodingKeys: String, CodingKey { case row, serverSeq = "server_seq" }
}
