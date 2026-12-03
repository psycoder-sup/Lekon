import Foundation

/// The synced tables as the wire sees them (docs/design/sync.md §2 and §3). Wire names follow the Postgres columns;
/// `local` is the SQLite column when it differs. Tables are listed parents first, the order a push sends them in.
public struct SyncTable: Sendable {
    public enum Kind: Sendable { case text, real, integer, flag }
    public struct Column: Sendable {
        public let wire: String
        public let local: String
        public let kind: Kind
        init(_ wire: String, _ kind: Kind, local: String? = nil) { self.wire = wire; self.local = local ?? wire; self.kind = kind }
    }
    public struct Group: Sendable {
        public let name: String
        public let columns: [Column]
        /// `meta` is a join, not last writer wins: the latest `updated_at`, the earliest `created_at` with its `source`.
        public let join: Bool
        init(_ name: String, _ columns: [Column], join: Bool = false) { self.name = name; self.columns = columns; self.join = join }
    }
    public let name: String
    /// The local key columns, joined with `|` into the row id.
    public let keys: [String]
    public let groups: [Group]
    /// Tag links have no tombstone: their `present` group carries add and remove. Every other table has a `deleted` group.
    public var hasTombstone: Bool { name != "task_contexts" }
    public var groupNames: [String] { groups.map(\.name) + (hasTombstone ? [SyncTable.deleted] : []) }
    public func group(_ name: String) -> Group? { groups.first { $0.name == name } }

    public static let deleted = "deleted"
    public static let all: [SyncTable] = [
        SyncTable(name: "projects", keys: ["id"], groups: [Group("title", [Column("title", .text)]), Group("archived", [Column("archived", .flag)])]),
        SyncTable(name: "contexts", keys: ["id"], groups: [Group("label", [Column("label", .text)]), Group("archived", [Column("archived", .flag)])]),
        SyncTable(name: "tasks", keys: ["id"], groups: [
            Group("title", [Column("title", .text)]),
            Group("notes", [Column("notes", .text)]),
            Group("state", [Column("status", .text), Column("completed_at", .real), Column("dropped_at", .real), Column("merged_into", .text), Column("waiting_on", .text), Column("waiting_since", .real), Column("due_day", .text), Column("due_at", .real), Column("due_timezone", .text)]),
            Group("project", [Column("project_id", .text, local: "project")]),
            Group("estimate", [Column("estimate_minutes", .integer)]),
            Group("meta", [Column("updated_at", .real), Column("created_at", .real), Column("source", .text)], join: true),
        ]),
        SyncTable(name: "task_contexts", keys: ["task_id", "context_id"], groups: [Group("present", [Column("present", .flag)])]),
        SyncTable(name: "commitments", keys: ["task_id", "local_day"], groups: [
            Group("committed", [Column("committed_at", .real), Column("time_zone", .text)]),
            Group("withdrawn", [Column("withdrawn_at", .real)]),
            Group("completed", [Column("completed_at", .real)]),
        ]),
    ]
    public static func named(_ name: String) -> SyncTable? { all.first { $0.name == name } }
    static func order(_ name: String) -> Int { all.firstIndex { $0.name == name } ?? all.count }
}

/// A row's place in the model: its table and its id (`<task_id>|<context_id>` and `<task_id>|<local_day>` for the two-part keys).
public struct SyncKey: Hashable, Comparable, Sendable, CustomStringConvertible {
    public var table: String
    public var id: String
    public init(_ table: String, _ id: String) { self.table = table; self.id = id }
    public static func < (a: SyncKey, b: SyncKey) -> Bool { (SyncTable.order(a.table), a.id) < (SyncTable.order(b.table), b.id) }
    public var description: String { "\(table)/\(id)" }
    /// The parts of a two-part id. No UUID or day contains `|`.
    public var parts: [String] { id.split(separator: "|", omittingEmptySubsequences: false).map(String.init) }
}

/// Label matching folds ASCII case only, the way SQLite's NOCASE does, so it agrees with the local unique index on active labels.
public enum SyncLabel {
    public static func fold(_ label: String) -> String {
        String(String.UnicodeScalarView(label.unicodeScalars.map { ("A"..."Z").contains($0) ? Unicode.Scalar($0.value + 32)! : $0 }))
    }
}
