import Foundation
import GRDB
import Testing
@_spi(Sync) @testable import LekonCore
@testable import LekonSync
@testable import LekonSyncEngine

/// A database made by a build before sync (schema v4), with every kind of row and one id typed by hand, then opened by this build:
/// migrations v5 to v7 run and stamp nothing, as for a user upgrading.
private func upgradedV4Database() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-v4-\(UUID().uuidString)/db.sqlite")
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let queue = try DatabaseQueue(path: url.path)
    try LekonStore.migrator().migrate(queue, upTo: "v4")
    try queue.write { db in
        try db.execute(sql: """
            INSERT INTO projects(id, title) VALUES ('6f1b6a7e-0000-4000-8000-0000000000a1', 'Garden');
            INSERT INTO contexts(id, label) VALUES ('6F1B6A7E-0000-4000-8000-0000000000C1', 'phone');
            INSERT INTO tasks(id, title, status, project, source, created_at, updated_at) VALUES
              ('6f1b6a7e-0000-4000-8000-0000000000b1', 'Buy seeds', 'next_action', '6f1b6a7e-0000-4000-8000-0000000000a1', 'mac_app', 1700000000, 1700000000),
              ('T1', 'Typed by hand', 'inbox', NULL, 'mac_app', 1700000001, 1700000001);
            INSERT INTO task_contexts(task_id, context_id) VALUES ('6f1b6a7e-0000-4000-8000-0000000000b1', '6F1B6A7E-0000-4000-8000-0000000000C1');
            INSERT INTO commitments(task_id, local_day, time_zone, committed_at) VALUES ('T1', '2023-11-14', 'Asia/Seoul', 1700000002);
            """)
    }
    return url
}

@Suite struct FirstSignInTests {
    @Test func anUpgradedV4DatabaseStampsEveryGroupAndSyncsWhole() async throws {
        let world = World()
        let service = MemoryService(clock: { world.peek() })
        let mac = try Mac("mac", world: world, service: service, url: try upgradedV4Database(), account: nil)
        #expect(try mac.replica.pendingCount() == 0, "the migrations stamp nothing")
        // An edit after the upgrade stamps only its own group.
        let seeds = try #require(try mac.store.list(TaskQuery(limit: 10)).items.first { $0.title == "Buy seeds" })
        _ = try mac.store.update(seeds.id, with: TaskPatch(title: "Buy tomato seeds"))
        #expect(try mac.replica.localSummary() == SyncReplica.LocalSummary(accountId: nil, rows: 4))

        let backup = try #require(try mac.replica.adopt(account: "acct-1", as: .merge))
        #expect(FileManager.default.fileExists(atPath: backup.path) && backup.lastPathComponent.hasPrefix("Lekon-before-sync-"))
        #expect((try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as? Int) == 0o600)
        #expect(try mac.replica.accountId() == "acct-1")
        // Every id is a lowercase UUID now, references included, and every row goes whole.
        let pending = try mac.replica.pendingChanges()
        #expect(pending.allSatisfy { row in row.id.split(separator: "|").allSatisfy { $0 == $0.lowercased() } })
        #expect(Set(pending.map(\.table)) == ["projects", "contexts", "tasks", "task_contexts", "commitments"])
        for row in pending { try SyncValidation.checkLocal(row) }
        #expect(await mac.sync().status.phase == .upToDate)

        let air = try Mac("air", world: world, service: service, account: nil)
        try air.replica.adopt(account: "acct-1", as: .merge)
        #expect(await air.sync().status.phase == .upToDate)
        #expect(try air.titles() == ["Buy tomato seeds", "Typed by hand"])
        let typed = try #require(try air.store.list(TaskQuery(limit: 10)).items.first { $0.title == "Typed by hand" })
        #expect(try air.store.show(typed.id).commitments.count == 1)
        #expect(try air.store.show(seeds.id).task.tags.count == 1)
    }

    @Test func aClockThatRanAheadIsStampedAfreshAtFirstSignIn() async throws {
        let world = World()
        let service = MemoryService(clock: { world.peek() })
        let mac = try Mac("mac", world: world, service: service, skew: 2 * 24 * 60 * 60, account: nil)
        _ = try mac.store.capture(Capture(title: "Written while the clock was two days ahead"))
        mac.setSkew(0)
        _ = try mac.store.capture(Capture(title: "Written after it was put right"))
        try mac.replica.adopt(account: "acct-1", as: .merge)
        let lastClock = try mac.store.syncRead { try String.fetchOne($0, sql: "SELECT last_hlc FROM sync_state") }
        let clock = try #require(lastClock)
        let (millis, _) = try #require(HLC.parse(clock))
        #expect(Double(millis) / 1000 < world.peek().timeIntervalSince1970 + SyncValidation.maximumSkew)
        #expect(await mac.sync().status.phase == .upToDate)
        #expect(await service.liveRows.count == 2)
    }

    @Test func usingTheAccountsDataReplacesThisMacAfterABackup() async throws {
        let world = World()
        let service = MemoryService(clock: { world.peek() })
        let first = try Mac("first", world: world, service: service, account: "acct-1")
        _ = try first.store.capture(Capture(title: "In the account"))
        await first.sync()
        let mac = try Mac("mac", world: world, service: service, account: nil)
        _ = try mac.store.capture(Capture(title: "Only on this Mac"))
        _ = try mac.store.saveContext(label: "desk")
        let backup = try #require(try mac.replica.adopt(account: "acct-1", as: .replace))
        #expect(try mac.titles().isEmpty && mac.replica.pendingCount() == 0)
        #expect(await mac.sync().status.phase == .upToDate)
        #expect(try mac.titles() == ["In the account"])
        let serverRows = await service.liveRows
        #expect(serverRows.count == 1, "nothing from this Mac went up")
        let old = try DatabaseQueue(path: backup.path)
        let backedUp: [String] = try await old.read { db in try String.fetchAll(db, sql: "SELECT title FROM tasks") }
        #expect(backedUp == ["Only on this Mac"])
    }

    @Test func aFileOfAnotherAccountMergesOnlyWhenAsked() async throws {
        let world = World()
        let service = MemoryService(clock: { world.peek() })
        let mac = try Mac("mac", world: world, service: service, account: "acct-old")
        _ = try mac.store.capture(Capture(title: "From the old account"))
        // Synced with the old account: every clock clean.
        try mac.store.syncWrite { try $0.execute(sql: "UPDATE sync_clocks SET dirty = 0") }
        #expect(try mac.replica.pendingCount() == 0)
        try mac.replica.adopt(account: "acct-new", as: .merge)
        #expect(try mac.replica.pendingCount() == 1)
        #expect(await mac.sync().status.phase == .upToDate)
        #expect(await service.liveRows.count == 1)
    }

    @Test func restampingLeavesCleanClocksAndTombstonesInPlace() throws {
        let world = World()
        let service = MemoryService(clock: { world.peek() })
        let mac = try Mac("mac", world: world, service: service, skew: 3600)
        let gone = try mac.store.apply(CommandPlan(steps: [.capture(title: "Undone", notes: nil)]))
        try mac.store.undo(gone.undo)
        let kept = try mac.store.capture(Capture(title: "Kept"))
        mac.setSkew(0)
        #expect(try mac.replica.restampClocksAhead() > 0)
        let records = try mac.replica.records()
        let bound = (world.peek().timeIntervalSince1970 + SyncValidation.maximumSkew) * 1000
        for record in records { for clock in record.row.clocks.values { #expect(Double(HLC.parse(clock)!.0) <= bound) } }
        #expect(records.first { $0.key.id == kept.id }?.row.isLive == true)
        #expect(records.filter { $0.key.table == "tasks" && !$0.row.isLive }.count == 1, "the undone task stays deleted")
    }
}
