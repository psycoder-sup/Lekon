import Foundation
import Testing
@testable import LekonSync

private let vectors = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/sync-vectors")

private func load<T: Decodable>(_ name: String, as: T.Type) throws -> T {
    try JSONDecoder().decode(T.self, from: Data(contentsOf: vectors.appendingPathComponent(name)))
}

/// A row as the vectors write it: a `SyncRow`, plus `dirty` in apply cases and the computed `deleted` flag in expectations.
private struct VectorRow: Decodable {
    var row: SyncRow
    var dirty: Set<String>
    var deleted: Bool?
    enum Keys: String, CodingKey { case dirty, deleted }
    init(from decoder: Decoder) throws {
        row = try SyncRow(from: decoder)
        let container = try decoder.container(keyedBy: Keys.self)
        dirty = Set(try container.decodeIfPresent([String].self, forKey: .dirty) ?? [])
        deleted = try container.decodeIfPresent(Bool.self, forKey: .deleted)
    }
    var record: SyncRecord { SyncRecord(row: row, dirty: dirty) }
}

private struct HLCVectors: Decodable {
    struct Next: Decodable { var name: String; var previous: String?; var device: String; var now_ms: Int64; var expect: String }
    struct Order: Decodable { var name: String; var earlier: String; var later: String }
    var next: [Next]
    var order: [Order]
}

private struct MergeVectors: Decodable {
    struct Case: Decodable { var name: String; var table: String; var current: VectorRow?; var incoming: VectorRow; var expect: VectorRow }
    var cases: [Case]
}

private struct ApplyVectors: Decodable {
    struct Failure: Decodable { var kind: String; var table: String; var id: String }
    struct Expect: Decodable { var last_hlc: String?; var records: [VectorRow]?; var error: Failure? }
    struct Case: Decodable { var name: String; var device: String; var last_hlc: String?; var now_ms: Int64; var last_push: LastPush; var local: [VectorRow]; var incoming: [VectorRow]; var expect: Expect }
    var cases: [Case]
}

private func date(_ millis: Int64) -> Date { Date(timeIntervalSince1970: Double(millis) / 1000) }

@Test func hlcVectors() throws {
    let file = try load("hlc.json", as: HLCVectors.self)
    #expect(!file.next.isEmpty && !file.order.isEmpty)
    for vector in file.next {
        #expect(SyncClock.next(after: vector.previous, device: vector.device, now: date(vector.now_ms)) == vector.expect, "\(vector.name)")
    }
    for vector in file.order { #expect(vector.earlier < vector.later, "\(vector.name)") }
}

@Test func mergeVectors() throws {
    let file = try load("merge.json", as: MergeVectors.self)
    #expect(!file.cases.isEmpty)
    for vector in file.cases {
        let forward = SyncMerge.merge(vector.current?.row, vector.incoming.row)
        #expect(forward == vector.expect.row, "\(vector.name)")
        if let current = vector.current { #expect(SyncMerge.merge(vector.incoming.row, current.row) == vector.expect.row, "\(vector.name), reversed") }
        if let deleted = vector.expect.deleted { #expect(forward.isTombstoned == deleted, "\(vector.name), deleted") }
        #expect(forward.table == vector.table)
    }
}

@Test func applyVectors() throws {
    let file = try load("apply.json", as: ApplyVectors.self)
    #expect(!file.cases.isEmpty)
    for vector in file.cases {
        let run = { try SyncApply.run(local: vector.local.map(\.record), incoming: vector.incoming.map(\.row), device: vector.device, lastClock: vector.last_hlc, now: date(vector.now_ms), lastPush: vector.last_push) }
        if let failure = vector.expect.error {
            let key = SyncKey(failure.table, failure.id)
            let expected: SyncApplyError = failure.kind == "push_first" ? .pushFirst(key) : .missingReference(key)
            #expect(throws: expected, "\(vector.name)") { try run() }
            continue
        }
        let result = try run()
        #expect(result.lastClock == vector.expect.last_hlc, "\(vector.name), last_hlc")
        let expected = (vector.expect.records ?? []).map(\.record).sorted { $0.key < $1.key }
        let actual = result.records.values.sorted { $0.key < $1.key }
        #expect(actual.map(\.key) == expected.map(\.key), "\(vector.name), rows")
        for (got, want) in zip(actual, expected) { #expect(got == want, "\(vector.name), \(want.key)") }
    }
}
