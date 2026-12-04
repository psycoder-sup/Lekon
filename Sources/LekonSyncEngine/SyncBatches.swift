import Foundation
import LekonSync

/// Splits a push into calls the server takes (docs/design/sync.md §3, "Details settled when phase 3 was built", items 9 and 11): at most 4 MB of
/// JSON counted in the encoded bytes actually sent, at most 500 changes besides active contexts, and at most 1,000 active contexts, which always
/// travel together in one call. Rows keep their order (parents first), so a split never sends a child before its parent.
public struct SyncBatches: Sendable {
    public struct Limits: Equatable, Sendable {
        public var bytes: Int
        public var changes: Int
        public var activeContexts: Int
        public init(bytes: Int = 4_194_304, changes: Int = 500, activeContexts: Int = 1_000) {
            self.bytes = bytes; self.changes = changes; self.activeContexts = activeContexts
        }
        public static let server = Limits()
    }

    /// One call: its rows and the exact body that goes out.
    public struct Call: Equatable, Sendable {
        public var rows: [SyncRow]
        public var body: Data
    }

    /// One row to send; `activeContext` marks the rows that must share a call.
    public struct Item: Sendable {
        public var row: SyncRow
        public var activeContext: Bool
        public init(row: SyncRow, activeContext: Bool) { self.row = row; self.activeContext = activeContext }
    }

    /// The calls for `items`, in order. Every row is encoded once, the same way `SyncRow` always encodes (every row carries `table`, `id`,
    /// `fields`, `clocks` and `deleted`, so PostgREST never refuses mixed keys with `PGRST102`), and a body is `[` rows joined by `,` `]`.
    /// The active contexts start a new call when the current one cannot also hold all of them.
    public static func calls(_ items: [Item], limits: Limits = .server) throws -> [Call] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let encoded = try items.map { (item: $0, data: try encoder.encode($0.row)) }
        var calls: [Call] = []
        var rows: [SyncRow] = [], parts: [Data] = [], bytes = 2, changes = 0
        func flush() {
            guard !rows.isEmpty else { return }
            var body = Data("[".utf8)
            for (index, part) in parts.enumerated() {
                if index > 0 { body.append(contentsOf: Array(",".utf8)) }
                body.append(part)
            }
            body.append(contentsOf: Array("]".utf8))
            calls.append(Call(rows: rows, body: body))
            rows = []; parts = []; bytes = 2; changes = 0
        }
        func add(_ row: SyncRow, _ data: Data) {
            bytes += data.count + (rows.isEmpty ? 0 : 1)
            rows.append(row); parts.append(data)
        }
        var index = 0
        while index < encoded.count {
            let (item, data) = encoded[index]
            if item.activeContext {
                let block = encoded[index...].prefix { $0.item.activeContext }
                let blockBytes = block.reduce(0) { $0 + $1.data.count + 1 }
                if bytes + blockBytes > limits.bytes { flush() }
                for (blockItem, blockData) in block { add(blockItem.row, blockData) }
                index += block.count
                continue
            }
            if changes + 1 > limits.changes || bytes + data.count + 1 > limits.bytes { flush() }
            add(item.row, data)
            changes += 1
            index += 1
        }
        flush()
        return calls
    }
}
