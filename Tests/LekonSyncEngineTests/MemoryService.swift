import Foundation
@_spi(Sync) import LekonCore
import LekonSync
@testable import LekonSyncEngine

/// The server in memory, answering as `sync_push` and `sync_pull` do (supabase/README.md): one per-account sequence, refusals returned with the
/// change at fault, the input rules and field limits, clock skew against the server's own clock, the label check, the per-call limits, the
/// entitlement and the push block. `script` answers the next calls first, for the states a test wants to see.
actor MemoryService: SyncService {
    var rows: [SyncKey: (row: SyncRow, seq: Int64)] = [:]
    var seq: Int64 = 0
    var purgedSeq: Int64 = 0
    var entitled = true
    var source = "beta"
    var full = false
    var offline = false
    var asleep = false
    var maxBytes = 4_194_304
    var devicesTable: [String: DeviceRecord] = [:]
    /// Answers for the next push calls, before any real work.
    var pushScript: [SyncRefusal] = []
    var pullScript: [SyncRefusal] = []
    /// Rows `sync_pull` sends ahead of the real ones, once (a server bug, for the stuck-apply tests); `alwaysBad` sends them on every pull.
    var injected: [PulledRow] = []
    var alwaysBad = false
    var resyncOnce = false
    /// Thrown by every push, for transport failures.
    var pushError: SyncTransportError?
    private(set) var pushes: [[SyncRow]] = []
    private(set) var pushBodies: [Int] = []
    private(set) var pulls: [Int64] = []
    let clock: @Sendable () -> Date

    init(clock: @escaping @Sendable () -> Date) { self.clock = clock }

    func set(_ change: @Sendable (isolated MemoryService) -> Void) { change(self) }

    func push(_ body: Data) async throws -> PushAnswer {
        try reachable()
        let now = clock()
        if let pushError { throw pushError }
        if !pushScript.isEmpty { var refusal = pushScript.removeFirst(); refusal.serverTime = now; throw refusal }
        if body.count > maxBytes { throw SyncRefusal(code: "too_large", status: 413, serverTime: now) }
        let changes = try JSONDecoder().decode([SyncRow].self, from: body)
        func isActiveContext(_ row: SyncRow) -> Bool { row.table == "contexts" && row.fields["archived"] == .bool(false) && !row.isTombstoned }
        if changes.filter({ !isActiveContext($0) }).count > 500 || changes.filter(isActiveContext).count > 1000 {
            throw SyncRefusal(code: "too_many_changes", status: 413, limit: 500, serverTime: now)
        }
        guard entitled else { throw SyncRefusal(code: "not_entitled", status: 403, serverTime: now) }
        pushes.append(changes)
        pushBodies.append(body.count)
        let limits = ["title": 1000, "notes": 20000, "waiting_on": 500, "label": 100]
        for (index, change) in changes.enumerated() {
            do { try SyncValidation.check(change, now: now) } catch let error as SyncInputError {
                if error.reason.contains("ahead") { throw SyncRefusal(code: "clock_skew", status: 409, index: index, table: change.table, id: change.id, serverTime: now) }
                throw SyncRefusal(code: "invalid_input", status: 400, index: index, table: change.table, id: change.id, reason: error.reason, serverTime: now)
            }
            for (field, limit) in limits {
                if let text = change.fields[field]?.text, text.unicodeScalars.count > limit {
                    throw SyncRefusal(code: "field_too_long", status: 400, index: index, table: change.table, id: change.id, field: field, limit: limit, serverTime: now)
                }
            }
        }
        var next = rows
        var changed: [SyncKey] = []
        for (index, change) in changes.enumerated() {
            let merged = SyncMerge.merge(next[change.key]?.row, change)
            guard merged != next[change.key]?.row else { continue }
            if full, next[change.key] == nil { throw SyncRefusal(code: "database_full", status: 507, index: index, table: change.table, id: change.id, serverTime: now) }
            next[change.key] = (merged, 0)
            changed.removeAll { $0 == change.key }
            changed.append(change.key)
        }
        let active = next.values.map(\.row).filter { $0.table == "contexts" && $0.isLive && $0.fields["archived"] != .bool(true) }
        if active.count > 1000 { throw SyncRefusal(code: "too_many_contexts", status: 409, limit: 1000, serverTime: now) }
        if Set(active.map { SyncLabel.fold($0.text("label") ?? "") }).count != active.count { throw SyncRefusal(code: "duplicate_label", status: 409, serverTime: now) }
        for key in changed {
            seq += 1
            next[key]!.seq = seq
        }
        rows = next
        return PushAnswer(accepted: changed.count, lastSeq: seq, serverTime: now)
    }

    func pull(after cursor: Int64, maxRows: Int) async throws -> PullAnswer {
        try reachable()
        let now = clock()
        pulls.append(cursor)
        if !pullScript.isEmpty { var refusal = pullScript.removeFirst(); refusal.serverTime = now; throw refusal }
        if resyncOnce, cursor > 0 {
            resyncOnce = false
            return PullAnswer(rows: [], hasMore: false, cursor: 0, lastSeq: seq, serverTime: now, resyncRequired: true)
        }
        if cursor > 0, cursor < purgedSeq { return PullAnswer(rows: [], hasMore: false, cursor: 0, lastSeq: seq, serverTime: now, resyncRequired: true) }
        var newer = rows.values.filter { $0.seq > cursor }.sorted { $0.seq < $1.seq }.map { PulledRow(row: $0.row, serverSeq: $0.seq) }
        if !injected.isEmpty {
            newer = injected.map { PulledRow(row: $0.row, serverSeq: max(cursor + 1, $0.serverSeq)) } + newer
            if !alwaysBad { injected = [] }
        }
        let page = Array(newer.prefix(maxRows))
        return PullAnswer(rows: page, hasMore: newer.count > maxRows, cursor: page.last?.serverSeq ?? cursor, lastSeq: seq, serverTime: now)
    }

    func devices() async throws -> [DeviceRecord] { try reachable(); return devicesTable.values.sorted { $0.id < $1.id } }
    func save(device: DeviceRecord) async throws { try reachable(); devicesTable[device.id] = device }
    func setSuggestions(device id: String, on: Bool) async throws { try reachable(); devicesTable[id]?.suggestionsOn = on }
    func deleteDevice(_ id: String) async throws { try reachable(); devicesTable[id] = nil }
    func entitlement() async throws -> Entitlement? { Entitlement(plan: entitled ? "beta" : "none", source: source) }

    private func reachable() throws {
        if offline { throw SyncTransportError.offline("The Internet connection appears to be offline.") }
        if asleep { throw SyncTransportError.asleep }
    }

    var liveRows: [SyncRow] { rows.values.map(\.row).filter(\.isLive).sorted { $0.key < $1.key } }
}

/// One wall clock for the test; each device may be off it by a fixed skew.
final class World: @unchecked Sendable {
    private let lock = NSLock()
    private var current = ISO8601DateFormatter().date(from: "2026-11-30T03:00:00Z")!
    func tick() -> Date { lock.withLock { current = current.addingTimeInterval(1); return current } }
    func peek() -> Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

final class Sleeps: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [TimeInterval] = []
    func record(_ value: TimeInterval) { lock.withLock { values.append(value) } }
    var all: [TimeInterval] { lock.withLock { values } }
}

/// One Mac: its own file, clock and engine.
final class Mac: @unchecked Sendable {
    let store: LekonStore
    let replica: SyncReplica
    let engine: SyncEngine
    let sleeps = Sleeps()
    let world: World
    var skew: TimeInterval

    init(_ name: String, world: World, service: MemoryService, skew: TimeInterval = 0, url: URL? = nil, account: String? = "acct-1") throws {
        self.world = world
        self.skew = skew
        let url = url ?? FileManager.default.temporaryDirectory.appendingPathComponent("lekon-engine-\(UUID().uuidString)/db.sqlite")
        let box = SkewBox(world: world)
        box.skew = skew
        store = try LekonStore.open(databaseURL: url, origin: name, now: { box.now() }, timeZone: TimeZone(identifier: "Asia/Seoul")!)
        replica = SyncReplica(store: store)
        let sleeps = sleeps
        engine = SyncEngine(replica: replica, service: service, now: { box.now() }, sleep: { sleeps.record($0) }, random: { 0.5 })
        self.box = box
        if let account { try store.syncWrite { try $0.execute(sql: "UPDATE sync_state SET account_id = ? WHERE id = 1", arguments: [account]) } }
    }
    private let box: SkewBox
    func setSkew(_ value: TimeInterval) { box.skew = value }

    @discardableResult func sync(manual: Bool = false) async -> SyncEngine.Report { await engine.sync(manual: manual) }

    func titles(_ status: TaskStatus? = nil) throws -> [String] {
        try store.list(TaskQuery(status: status, limit: 500)).items.map(\.title).sorted()
    }
}

final class SkewBox: @unchecked Sendable {
    let world: World
    var skew: TimeInterval = 0
    init(world: World) { self.world = world }
    func now() -> Date { world.tick().addingTimeInterval(skew) }
}
