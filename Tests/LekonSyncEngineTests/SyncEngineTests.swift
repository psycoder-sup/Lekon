import Foundation
import GRDB
import Testing
@_spi(Sync) @testable import LekonCore
@testable import LekonSync
@testable import LekonSyncEngine

private func setup(skews: [TimeInterval] = [0, 0]) throws -> (World, MemoryService, [Mac]) {
    let world = World()
    let service = MemoryService(clock: { world.peek() })
    let macs = try skews.enumerated().map { try Mac("mac\($0.offset)", world: world, service: service, skew: $0.element) }
    return (world, service, macs)
}

private func clarify(_ store: LekonStore, _ title: String, project: ProjectSelection? = nil, tags: [String] = []) throws -> LekonTask {
    try store.clarify(try store.capture(Capture(title: title)).id, as: Clarification(disposition: .nextAction, project: project, tags: tags, duplicates: .allow))
}

@Suite struct SyncEngineTests {
    @Test func aCaptureACompletionAndAnUndoReachTheOtherMac() async throws {
        let (_, _, macs) = try setup()
        let (mac, air) = (macs[0], macs[1])
        let task = try mac.store.capture(Capture(title: "Call the bank"))
        #expect(await mac.sync().status.phase == .upToDate)
        let pulled = await air.sync()
        #expect(pulled.changed > 0 && pulled.status.phase == .upToDate)
        #expect(try air.titles(.inbox) == ["Call the bank"])

        _ = try air.store.clarify(task.id, as: Clarification(disposition: .nextAction, duplicates: .allow))
        _ = try air.store.complete(task.id)
        await air.sync()
        await mac.sync()
        #expect(try mac.store.show(task.id).task.status == .done)

        let receipt = try mac.store.apply(CommandPlan(steps: [.capture(title: "Buy milk", notes: nil)]))
        await mac.sync(); await air.sync()
        #expect(try air.titles().contains("Buy milk"))
        try mac.store.undo(receipt.undo)
        await mac.sync(); await air.sync()
        #expect(try !air.titles().contains("Buy milk"))
        #expect(try mac.replica.pendingCount() == 0 && air.replica.pendingCount() == 0)
    }

    @Test func busyIsRetriedWithJitterInsideThePass() async throws {
        let (_, service, macs) = try setup()
        _ = try macs[0].store.capture(Capture(title: "Pay rent"))
        await service.set { $0.pushScript = [SyncRefusal(code: "busy", status: 429, retryAfter: 1), SyncRefusal(code: "busy", status: 429, retryAfter: 1)] }
        let report = await macs[0].sync()
        #expect(report.status.phase == .upToDate)
        #expect(macs[0].sleeps.all == [2, 2], "retry_after 1 s stretched by jitter (random 0.5 → ×2)")
        #expect(await service.liveRows.count == 1)
    }

    @Test func busyEveryTimeWaitsAndSkipsThePull() async throws {
        let (_, service, macs) = try setup()
        _ = try macs[0].store.capture(Capture(title: "Pay rent"))
        await service.set { $0.pushScript = Array(repeating: SyncRefusal(code: "busy", status: 429, retryAfter: 1), count: 4) }
        let report = await macs[0].sync()
        guard case .waiting(_, .busy) = report.status.phase else { Issue.record("\(report.status.phase)"); return }
        #expect((report.retryAfter ?? 0) >= 1)
        #expect(await service.pulls.isEmpty, "no pull is applied before this Mac's changes are up")
        #expect(report.status.pending == 1)
    }

    @Test func rateLimitedWaitsItsRetryAfter() async throws {
        let (_, service, macs) = try setup()
        _ = try macs[0].store.capture(Capture(title: "Pay rent"))
        await service.set { $0.pushScript = [SyncRefusal(code: "rate_limited", status: 429, retryAfter: 40)] }
        let report = await macs[0].sync()
        guard case .waiting(_, .rateLimited) = report.status.phase else { Issue.record("\(report.status.phase)"); return }
        #expect((report.retryAfter ?? 0) >= 40)
    }

    @Test func aBigPushSplitsByBytesAndCounts() async throws {
        let (_, service, macs) = try setup()
        let notes = String(repeating: "n", count: 19_000)
        for index in 0..<300 { _ = try macs[0].store.capture(Capture(title: "Task \(index)", notes: notes)) }
        #expect(await macs[0].sync().status.phase == .upToDate)
        let bodies = await service.pushBodies
        #expect(bodies.count == 2 && bodies.allSatisfy { $0 <= 4_194_304 }, "300 rows of about 19 KB split by bytes: \(bodies)")
        for index in 0..<1_100 { _ = try macs[0].store.capture(Capture(title: "Short \(index)")) }
        #expect(await macs[0].sync().status.phase == .upToDate)
        let counts = await service.pushes.dropFirst(2).map(\.count)
        #expect(counts == [500, 500, 100])
        #expect(await service.liveRows.count == 1_400)
    }

    @Test func aSmallerGatewayLimitSplitsFurther() async throws {
        let (_, service, macs) = try setup()
        for index in 0..<40 { _ = try macs[0].store.capture(Capture(title: "Task \(index)", notes: String(repeating: "x", count: 2_000))) }
        await service.set { $0.maxBytes = 30_000 }
        #expect(await macs[0].sync().status.phase == .upToDate)
        #expect(await service.liveRows.count == 40)
    }

    @Test func activeContextsTravelTogetherAfterArchivedOnes() async throws {
        let (_, service, macs) = try setup()
        let store = macs[0].store
        var archived: [String] = []
        for index in 0..<30 { let context = try store.saveContext(label: "old \(index)"); archived.append(context.id) }
        for id in archived { try store.archiveContext(id) }
        for index in 0..<20 { _ = try store.saveContext(label: "ctx \(index)") }
        for index in 0..<600 { _ = try store.capture(Capture(title: "T\(index)")) }
        #expect(await macs[0].sync().status.phase == .upToDate)
        let pushes = await service.pushes
        let withActive = pushes.filter { $0.contains { $0.table == "contexts" && $0.fields["archived"] == .bool(false) } }
        #expect(withActive.count == 1)
        let first = try #require(pushes.first)
        let lastArchived = try #require(first.lastIndex { $0.table == "contexts" && $0.fields["archived"] == .bool(true) })
        let firstActive = try #require(first.firstIndex { $0.table == "contexts" && $0.fields["archived"] == .bool(false) })
        #expect(lastArchived < firstActive)
    }

    @Test func aRefusedRowIsHeldBackWithItsDependentsAndTheRestIsSent() async throws {
        let (_, service, macs) = try setup()
        let store = macs[0].store
        let phone = try store.saveContext(label: "phone")
        let long = try clarify(store, String(repeating: "a", count: 1_200), tags: [phone.id])
        _ = try store.commitToday(long.id)
        let fine = try clarify(store, "Water the plants", tags: [phone.id])
        let report = await macs[0].sync()
        #expect(report.status.phase == .upToDate)
        let held = Set(report.status.held.map(\.key))
        #expect(held.contains(SyncKey("tasks", long.id)))
        #expect(held.contains(SyncKey("task_contexts", "\(long.id)|\(phone.id)")))
        #expect(held.contains { $0.table == "commitments" })
        #expect(report.status.held.first { $0.key.table == "tasks" }?.reason.contains("longer than sync allows (1000 characters)") == true)
        let server = await service.liveRows
        #expect(server.contains { $0.id == fine.id } && !server.contains { $0.id == long.id })
        // Shortening the title releases it and its dependents.
        _ = try store.update(long.id, with: TaskPatch(title: "A shorter title"))
        let again = await macs[0].sync()
        #expect(again.status.held.isEmpty && again.status.pending == 0)
        #expect(await service.liveRows.contains { $0.id == long.id })
    }

    @Test func aLocalRowThatBreaksTheRulesIsHeldAndShown() async throws {
        let (_, service, macs) = try setup()
        let store = macs[0].store
        // Hand-made test data: an id that is not a UUID.
        try store.syncWrite { try $0.execute(sql: "INSERT INTO projects(id, title) VALUES ('hand-made', 'Typed by hand')") }
        _ = try store.capture(Capture(title: "Good"))
        let report = await macs[0].sync()
        #expect(report.status.phase == .upToDate)
        let held = try #require(report.status.held.first)
        #expect(report.status.held.count == 1 && held.key == SyncKey("projects", "hand-made"))
        #expect(held.title == "Project “Typed by hand”" && held.reason.hasPrefix("Lekon cannot send it"))
        #expect(await service.liveRows.map(\.table) == ["tasks"])
    }

    @Test func notEntitledStopsPushesAndKeepsPulling() async throws {
        let (_, service, macs) = try setup()
        _ = try macs[1].store.capture(Capture(title: "From the other Mac"))
        await macs[1].sync()
        await service.set { $0.entitled = false }
        _ = try macs[0].store.capture(Capture(title: "Local only"))
        let report = await macs[0].sync()
        #expect(report.status.phase == .notEntitled(betaEnded: true))
        #expect(try macs[0].titles() == ["From the other Mac", "Local only"])
        #expect(report.status.pending == 1)
        #expect(await macs[0].engine.isLapsed)
        await service.set { $0.entitled = true }
        #expect(await macs[0].sync(manual: true).status.phase == .upToDate)
        #expect(await service.liveRows.count == 2)
    }

    @Test func aFullDatabaseStopsNewDataAndKeepsPulling() async throws {
        let (_, service, macs) = try setup()
        _ = try macs[1].store.capture(Capture(title: "Before the block"))
        await macs[1].sync()
        await service.set { $0.full = true }
        _ = try macs[0].store.capture(Capture(title: "After the block"))
        let report = await macs[0].sync()
        #expect(report.status.phase == .databaseFull)
        #expect(try macs[0].titles().contains("Before the block"))
        #expect(report.status.pending == 1)
    }

    @Test func aMacClockAheadIsRefusedAsASoftStateThenRecovers() async throws {
        let (_, service, macs) = try setup(skews: [600, 0])
        _ = try macs[0].store.capture(Capture(title: "Stamped ahead"))
        let report = await macs[0].sync()
        guard case .clockSkew(let offset) = report.status.phase else { Issue.record("\(report.status.phase)"); return }
        #expect((offset ?? 0) > 500)
        #expect(report.retryAfter != nil)
        #expect(SyncText.clockWrong(offset: offset).contains("10 minutes ahead"))
        // The clock is put right; the clock stamped while it was wrong is stamped afresh, and the change goes up.
        macs[0].setSkew(0)
        #expect(await macs[0].sync().status.phase == .upToDate)
        #expect(await service.liveRows.count == 1)
    }

    @Test func aMacClockBehindStillAppliesWhatTheServerAccepted() async throws {
        let (_, _, macs) = try setup(skews: [0, -900])
        _ = try macs[0].store.capture(Capture(title: "From the right clock"))
        await macs[0].sync()
        let report = await macs[1].sync()
        #expect(report.status.phase == .upToDate)
        #expect(try macs[1].titles() == ["From the right clock"])
        #expect((report.status.clockOffset ?? 0) < -800)
    }

    @Test func resyncRequiredPullsFromTheStart() async throws {
        let (_, service, macs) = try setup()
        _ = try macs[0].store.capture(Capture(title: "One"))
        await macs[0].sync(); await macs[1].sync()
        _ = try macs[0].store.capture(Capture(title: "Two"))
        await macs[0].sync()
        await service.set { $0.resyncOnce = true }
        #expect(await macs[1].sync().status.phase == .upToDate)
        #expect(await service.pulls.suffix(2) == [1, 0])
        #expect(try macs[1].titles() == ["One", "Two"])
    }

    @Test func anApplyThatKeepsFailingRetriesFromZeroThenStaysVisible() async throws {
        let (_, service, macs) = try setup()
        _ = try macs[0].store.capture(Capture(title: "One"))
        await macs[0].sync()
        // A tag link to a task and context nobody has: the apply stops with nothing changed.
        let orphan = SyncRow(table: "task_contexts", id: "\(UUID().uuidString.lowercased())|\(UUID().uuidString.lowercased())", fields: ["present": .bool(true)], clocks: ["present": HLC.format(millis: 1_700_000_000_000, counter: 0, device: UUID().uuidString.lowercased())])
        await service.set { $0.injected = [PulledRow(row: orphan, serverSeq: 1)] }
        // Once: the fresh pull from 0 no longer carries it, and the apply goes through.
        #expect(await macs[1].sync().status.phase == .upToDate)
        #expect(try macs[1].titles() == ["One"])
        #expect(await service.pulls.suffix(2) == [0, 0])

        await service.set { $0.injected = [PulledRow(row: orphan, serverSeq: 1)]; $0.alwaysBad = true }
        let stuck = await macs[1].sync()
        guard case .stuck(let message) = stuck.status.phase else { Issue.record("\(stuck.status.phase)"); return }
        #expect(message.contains("Sync Now"))
        let calls = await service.pulls.count
        #expect(await macs[1].sync().status.phase == stuck.status.phase, "a lasting error is not retried silently")
        #expect(await service.pulls.count == calls)
        await service.set { $0.alwaysBad = false; $0.injected = [] }
        #expect(await macs[1].sync(manual: true).status.phase == .upToDate)
    }

    @Test func offlineAndAsleepWaitWithBackoff() async throws {
        let (_, service, macs) = try setup()
        _ = try macs[0].store.capture(Capture(title: "Waiting"))
        await service.set { $0.offline = true }
        let first = await macs[0].sync(), second = await macs[0].sync()
        #expect(first.status.phase == .offline && second.status.phase == .offline)
        #expect((second.retryAfter ?? 0) > (first.retryAfter ?? 0))
        await service.set { $0.offline = false; $0.asleep = true }
        #expect(await macs[0].sync().status.phase == .serverAsleep)
        await service.set { $0.asleep = false }
        #expect(await macs[0].sync().status.phase == .upToDate)
    }

    @Test func tooManyContextsHoldsTheActiveContextsAndExplains() async throws {
        let (_, service, macs) = try setup()
        _ = try macs[0].store.saveContext(label: "phone")
        _ = try macs[0].store.capture(Capture(title: "Still sent"))
        await service.set { $0.pushScript = [SyncRefusal(code: "too_many_contexts", status: 409, limit: 1000)] }
        let report = await macs[0].sync()
        #expect(report.status.held.map(\.reason) == [SyncText.tooManyContexts])
        #expect(await service.liveRows.map(\.table) == ["tasks"])
    }

    @Test func duplicateLabelsDeduplicateAndPushAgainInOnePass() async throws {
        let (_, service, macs) = try setup()
        let first = try macs[0].store.saveContext(label: "phone")
        await macs[0].sync()
        let second = try macs[1].store.saveContext(label: "Phone")
        let report = await macs[1].sync()
        #expect(report.status.phase == .upToDate)
        await macs[0].sync()
        let keep = min(first.id, second.id)
        #expect(try macs[0].store.contexts().map(\.id) == [keep])
        #expect(try macs[1].store.contexts().map(\.id) == [keep])
        let active = await service.liveRows.filter { $0.table == "contexts" && $0.fields["archived"] == .bool(false) }
        #expect(active.map(\.id) == [keep])
    }

    @Test func localWritesDuringAPassSyncOnTheNext() async throws {
        let (_, service, macs) = try setup()
        _ = try macs[0].store.capture(Capture(title: "Before"))
        async let pass = macs[0].sync()
        _ = try macs[0].store.capture(Capture(title: "During"))
        _ = await pass
        await macs[0].sync()
        #expect(await service.liveRows.count == 2)
    }

    @Test func batchesKeepEveryRowsKeysAndExactBytes() throws {
        let rows = (0..<5).map { SyncBatches.Item(row: SyncRow(table: "projects", id: UUID().uuidString.lowercased(), fields: ["title": .text("P\($0)"), "archived": .bool(false)], clocks: ["title": "c"]), activeContext: false) }
        let calls = try SyncBatches.calls(rows, limits: .init(bytes: 300, changes: 2, activeContexts: 10))
        #expect(calls.count == 3)
        for call in calls {
            let array = try #require(try JSONSerialization.jsonObject(with: call.body) as? [[String: Any]])
            #expect(array.allSatisfy { Set($0.keys) == ["table", "id", "fields", "clocks", "deleted"] })
            #expect(call.body.count <= 300)
        }
    }
}

@Suite struct SyncEngineReviewTests {
    /// A's clock ran ahead while it edited the title; B meanwhile edited the notes. After A's clock is put right and its push is refused for
    /// clock skew, the restamp must give a fresh clock only to the title: B's newer notes still win, on the server and on B.
    @Test func aRestampNeverLetsStaleFieldsBeatAnotherMacsNewerEdit() async throws {
        let (world, service, macs) = try setup()
        let (a, b) = (macs[0], macs[1])
        let task = try clarify(a.store, "Plan the trip")
        await a.sync(); await b.sync()
        a.setSkew(600)
        _ = try a.store.update(task.id, with: TaskPatch(title: "A's title"))
        world.advance(30)
        _ = try b.store.update(task.id, with: { var patch = TaskPatch(); patch.notes = .set("B's notes"); return patch }())
        #expect(await b.sync().status.phase == .upToDate)
        a.setSkew(0)
        #expect(await a.sync().status.phase == .upToDate)
        await b.sync()
        let server = try #require(await service.liveRows.first { $0.id == task.id })
        #expect(server.text("title") == "A's title" && server.text("notes") == "B's notes")
        #expect(try b.store.show(task.id).task.notes == "B's notes")
        #expect(try a.store.show(task.id).task.notes == "B's notes")
    }

    @Test func aRateLimitedPullWaitsItsRetryAfter() async throws {
        let (_, service, macs) = try setup()
        await service.set { $0.pullScript = [SyncRefusal(code: "rate_limited", status: 429, retryAfter: 60)] }
        let report = await macs[0].sync()
        guard case .waiting(_, .rateLimited) = report.status.phase else { Issue.record("\(report.status.phase)"); return }
        #expect((report.retryAfter ?? 0) >= 60)
    }

    @Test func aServerThatRefusesAFreshTokenWaitsAndKeepsTheSession() async throws {
        let (_, service, macs) = try setup()
        _ = try macs[0].store.capture(Capture(title: "Waits"))
        await service.set { $0.pushError = SyncTransportError.tokenRefused }
        let report = await macs[0].sync()
        guard case .waiting = report.status.phase else { Issue.record("\(report.status.phase)"); return }
        #expect((report.retryAfter ?? 0) >= 60)
    }

    /// Sync never holds SQLite's write lock for long: with 5,000 tasks, a capture made while a pull is applied waits only for the rows
    /// that change, not for the merge that reads the whole store; and a pass with nothing pulled takes no write lock for the apply at all.
    @Test func anApplyKeptBusyByLocalWritesRetriesSoonWithoutGrowingTheBackoff() async throws {
        let (_, _, macs) = try setup()
        _ = try macs[0].store.capture(Capture(title: "From the other Mac"))
        await macs[0].sync()
        let mac = macs[1]
        await mac.engine.overrideApply { _, _ in throw SyncReplica.ApplyBusy() }
        var delays: [TimeInterval] = []
        for _ in 0..<6 {
            _ = try mac.store.capture(Capture(title: "Typed meanwhile"))
            let report = await mac.sync()
            guard case .waiting(_, .localChanges) = report.status.phase else { Issue.record("\(report.status.phase)"); return }
            delays.append(report.retryAfter ?? 0)
        }
        #expect(delays.allSatisfy { $0 == 7.5 }, "a short fixed retry with jitter, never the 15-minute backoff: \(delays)")
        #expect(try mac.replica.pendingCount() == 0, "the pushes still went up")
        await mac.engine.overrideApply(nil)
        #expect(await mac.sync().status.phase == .upToDate)
        #expect(try mac.titles().contains("From the other Mac"))
    }

    @Test func applyingAPullNeverHoldsUpALocalWrite() async throws {
        let (_, _, macs) = try setup()
        let (a, b) = (macs[0], macs[1])
        try b.store.syncWrite { db in
            for index in 0..<5_000 {
                try db.execute(sql: "INSERT INTO tasks(id, title, status, source, created_at, updated_at) VALUES (?, ?, 'inbox', 'mac_app', 1796300000, 1796300000)",
                               arguments: [UUID().uuidString.lowercased(), "Task \(index)"])
            }
        }
        let fromA = try a.store.capture(Capture(title: "From A"))
        await a.sync()
        let pending = Task.detached { await b.sync() }
        var slowest: TimeInterval = 0
        // Quick captures and MCP writes now and then while the pull is applied (reading 5,000 tasks takes about half a second here).
        for _ in 0..<4 {
            try await Task.sleep(nanoseconds: 250_000_000)
            let start = Date()
            _ = try b.store.capture(Capture(title: "Local write"))
            slowest = max(slowest, Date().timeIntervalSince(start))
        }
        let report = await pending.value
        if report.status.phase != .upToDate { await b.sync() }
        #expect(try b.store.show(fromA.id).task.title == "From A")
        #expect(slowest < 0.25, "a local write waited \(slowest) s behind sync")

        // Nothing pulled: the apply takes no lock and returns at once.
        let start = Date()
        let applied = try b.replica.applyStaged(lastPush: .accepted)
        #expect(applied.changed == 0 && Date().timeIntervalSince(start) < 0.05)
    }
}
