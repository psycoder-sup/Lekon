import Foundation
import GRDB
import Testing
@_spi(Sync) @testable import LekonCore
@testable import LekonSync
@testable import LekonAccount
@testable import LekonSyncEngine

/// The engine against the real server: the local Supabase stack (`supabase start` in supabase/, ports 544xx), when LEKON_SUPABASE_URL and
/// LEKON_SUPABASE_ANON_KEY name it. Skipped otherwise, so `swift test` never needs a network. Each test signs up a throwaway `@example.com`
/// account. LEKON_DB_CONTAINER (the stack's database container, as supabase/tests/run.sh names it) turns on the entitlement test.
private let environment = ProcessInfo.processInfo.environment
private let stack: AccountConfiguration? = {
    guard let configuration = AccountConfiguration.resolve(info: [:], environment: environment, debugBuild: true), configuration.isLoopback else { return nil }
    return configuration
}()

/// The password every throwaway account of the local-stack tests uses (this file and LocalStackRealtimeTests). Sign-up checks it against
/// `PasswordRule` before any call, so it has to pass the hosted project's rule; `theLocalStackPasswordPassesThePasswordRule` keeps it so.
let localStackPassword = "Local stack 42!"

/// Runs without the stack, so a change to the password rule fails here first instead of only in the env-gated runs.
@Test func theLocalStackPasswordPassesThePasswordRule() {
    #expect(PasswordRule.accepts(localStackPassword))
}

private struct Live {
    let configuration: AccountConfiguration
    let email: String
    let password = localStackPassword
    let user: AccountUser

    static func signUp() async throws -> Live {
        let configuration = try #require(stack)
        let email = "phase5-\(UUID().uuidString.lowercased())@example.com"
        let session = AccountSession(configuration: configuration, store: MemorySessionStore())
        let user = try #require(await session.signUp(email: email, password: localStackPassword, captchaToken: nil, noticeAccepted: true).user)
        return Live(configuration: configuration, email: email, user: user)
    }

    /// A new Mac signed in to this account, with its own session and an empty file joined to the account.
    func mac(_ name: String, url: URL? = nil, join: SyncReplica.Adoption? = .merge) async throws -> LiveMac {
        let session = AccountSession(configuration: configuration, store: MemorySessionStore())
        try await session.signIn(email: email, password: password, captchaToken: nil)
        let url = url ?? FileManager.default.temporaryDirectory.appendingPathComponent("lekon-live-\(UUID().uuidString)/db.sqlite")
        let store = try LekonStore.open(databaseURL: url, origin: name, timeZone: TimeZone(identifier: "Asia/Seoul")!)
        let replica = SyncReplica(store: store)
        if let join { try replica.adopt(account: user.id, as: join) }
        let service = SupabaseSyncService(configuration: configuration, session: session)
        return LiveMac(store: store, replica: replica, service: service, engine: SyncEngine(replica: replica, service: service))
    }
}

private struct LiveMac {
    let store: LekonStore
    let replica: SyncReplica
    let service: SupabaseSyncService
    let engine: SyncEngine

    @discardableResult func sync() async -> SyncEngine.Report { await engine.sync(manual: true) }

    func titles() throws -> [String] { try store.list(TaskQuery(limit: 500)).items.map(\.title).sorted() }

    /// Every domain row without the local `seq`, as a user would see the store.
    func dump() throws -> [String] {
        try store.syncRead { db in
            var lines: [String] = []
            for (table, order) in [("projects", "id"), ("contexts", "id"), ("tasks", "id"), ("task_contexts", "task_id, context_id"), ("commitments", "task_id, local_day")] {
                for row in try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY \(order)") {
                    lines.append(table + " " + row.columnNames.filter { $0 != "seq" }.map { "\($0)=\(row[$0] as DatabaseValue)" }.joined(separator: " "))
                }
            }
            return lines
        }
    }
}

private func psql(_ sql: String) throws {
    guard let container = environment["LEKON_DB_CONTAINER"] else { return }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["docker", "exec", "-i", container, "psql", "-X", "-q", "-U", "postgres", "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-c", sql]
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0, "psql: \(sql)")
}

@Suite(.enabled(if: stack != nil), .serialized) struct LocalStackSyncTests {
    @Test func aCaptureACompletionAndAnUndoConvergeThroughTheServer() async throws {
        let live = try await Live.signUp()
        let mac = try await live.mac("mac"), air = try await live.mac("air")
        let task = try mac.store.capture(Capture(title: "Call the bank"))
        #expect(await mac.sync().status.phase == .upToDate)
        #expect(await air.sync().status.phase == .upToDate)
        #expect(try air.titles() == ["Call the bank"])
        _ = try air.store.clarify(task.id, as: Clarification(disposition: .nextAction, project: .create("Money"), duplicates: .allow))
        _ = try air.store.complete(task.id)
        await air.sync(); await mac.sync()
        #expect(try mac.store.show(task.id).task.status == .done)
        let receipt = try mac.store.apply(CommandPlan(steps: [.capture(title: "Buy milk", notes: nil)]))
        let before = try mac.dump()
        await mac.sync()
        let after = try mac.dump()
        #expect(before == after, "syncing changes nothing of its own rows: \(Set(before).symmetricDifference(after))")
        await air.sync()
        #expect(try air.titles().contains("Buy milk"))
        try mac.store.undo(receipt.undo)
        await mac.sync(); await air.sync()
        #expect(try !air.titles().contains("Buy milk"))
        #expect(try mac.dump() == air.dump())
    }

    @Test func randomEditsOnThreeMacsConvergeWithTheRealServer() async throws {
        let live = try await Live.signUp()
        let macs = [try await live.mac("a"), try await live.mac("b"), try await live.mac("c")]
        var generator = SystemRandomNumberGenerator()
        let labels = ["phone", "Phone", "home", "desk"], titles = ["Call Kim", "Pay rent", "Plan the trip", "Buy seeds"]
        for _ in 0..<6 {
            for mac in macs {
                for _ in 0..<4 {
                    let store = mac.store
                    let tasks = try store.list(TaskQuery(limit: 500)).items
                    _ = try? {
                        switch Int.random(in: 0..<7, using: &generator) {
                        case 0, 1: _ = try store.capture(Capture(title: titles.randomElement(using: &generator)!))
                        case 2: _ = try store.saveContext(label: labels.randomElement(using: &generator)!)
                        case 3:
                            guard let task = tasks.filter({ $0.status == .inbox }).randomElement(using: &generator) else { return }
                            _ = try store.clarify(task.id, as: Clarification(disposition: .nextAction, project: Bool.random(using: &generator) ? .create("Garden") : nil,
                                                                             tags: try store.contexts().map(\.id).filter { _ in Bool.random(using: &generator) }, duplicates: .allow))
                        case 4: if let task = tasks.filter({ $0.status != .inbox }).randomElement(using: &generator) { _ = try store.complete(task.id) }
                        case 5: if let task = tasks.filter({ $0.status != .inbox }).randomElement(using: &generator) { _ = try store.update(task.id, with: TaskPatch(title: titles.randomElement(using: &generator)! + "!")) }
                        default: if let task = tasks.filter({ $0.status != .inbox }).randomElement(using: &generator) { _ = try store.commitToday(task.id) }
                        }
                    }()
                }
            }
            // Pushes of one account at the same moment: the server answers busy, and the engine retries with jitter.
            async let first = macs[0].sync(), second = macs[1].sync(), third = macs[2].sync()
            _ = await (first, second, third)
        }
        for _ in 0..<3 { for mac in macs { #expect(await mac.sync().status.phase == .upToDate) } }
        let dumps = try macs.map { try $0.dump() }
        #expect(dumps[0] == dumps[1] && dumps[1] == dumps[2])
        for mac in macs { #expect(try mac.replica.pendingCount() == 0) }
    }

    @Test func anUpgradedDatabaseJoinsAndAnotherMacGetsEverything() async throws {
        let live = try await Live.signUp()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-live-v4-\(UUID().uuidString)/db.sqlite")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let queue = try DatabaseQueue(path: url.path)
        try LekonStore.migrator().migrate(queue, upTo: "v4")
        try await queue.write { db in
            try db.execute(sql: """
                INSERT INTO projects(id, title) VALUES ('6f1b6a7e-0000-4000-8000-0000000000a1', 'Garden');
                INSERT INTO tasks(id, title, status, project, source, created_at, updated_at) VALUES
                  ('6f1b6a7e-0000-4000-8000-0000000000b1', 'Buy seeds', 'next_action', '6f1b6a7e-0000-4000-8000-0000000000a1', 'mac_app', 1700000000, 1700000000);
                """)
        }
        try queue.close()
        let mac = try await live.mac("old", url: url)
        #expect(await mac.sync().status.phase == .upToDate)
        let air = try await live.mac("air")
        #expect(await air.sync().status.phase == .upToDate)
        #expect(try air.store.list(TaskQuery(limit: 10)).items.map(\.projectTitle) == ["Garden"])
    }

    @Test func aTitleTooLongIsHeldBackAndTheRestSyncs() async throws {
        let live = try await Live.signUp()
        let mac = try await live.mac("mac")
        let long = try mac.store.capture(Capture(title: String(repeating: "x", count: 1_100)))
        _ = try mac.store.capture(Capture(title: "Short"))
        let report = await mac.sync()
        #expect(report.status.held.map(\.key) == [SyncKey("tasks", long.id)])
        #expect(report.status.held.first?.reason.contains("1000 characters") == true)
        let air = try await live.mac("air")
        await air.sync()
        #expect(try air.titles() == ["Short"])
    }

    @Test func aCursorPastTheAccountResyncsFromZero() async throws {
        let live = try await Live.signUp()
        let mac = try await live.mac("mac")
        _ = try mac.store.capture(Capture(title: "One"))
        await mac.sync()
        try mac.store.syncWrite { try $0.execute(sql: "UPDATE sync_state SET cursor = 999999 WHERE id = 1") }
        #expect(await mac.sync().status.phase == .upToDate)
        #expect(try mac.replica.pullCursor() < 999999)
    }

    @Test func theDevicesTableRegistersAndMovesSuggestions() async throws {
        let live = try await Live.signUp()
        let mac = try await live.mac("mac"), air = try await live.mac("air")
        let macId = try mac.replica.deviceId(), airId = try air.replica.deviceId()
        try await mac.service.save(device: DeviceRecord(id: macId, name: "Mac mini", suggestionsOn: true, lastSeenAt: Date().timeIntervalSince1970))
        try await mac.service.save(device: DeviceRecord(id: macId, name: "Mac mini", suggestionsOn: true, lastSeenAt: Date().timeIntervalSince1970))
        try await air.service.save(device: DeviceRecord(id: airId, name: "MacBook Air", suggestionsOn: false, lastSeenAt: Date().timeIntervalSince1970))
        #expect(try await air.service.devices().count == 2)
        try await air.service.setSuggestions(device: macId, on: false)
        #expect(try await mac.service.devices().first { $0.id == macId }?.suggestionsOn == false)
        try await mac.service.deleteDevice(macId)
        #expect(try await air.service.devices().map(\.id) == [airId])
    }

    @Test(.enabled(if: environment["LEKON_DB_CONTAINER"] != nil)) func aLapsedAccountKeepsPullingAndStopsPushing() async throws {
        let live = try await Live.signUp()
        let mac = try await live.mac("mac"), air = try await live.mac("air")
        _ = try mac.store.capture(Capture(title: "Before the end"))
        await mac.sync()
        try psql("update public.entitlements set plan = 'none' where user_id = '\(live.user.id)'")
        _ = try air.store.capture(Capture(title: "After the end"))
        let report = await air.sync()
        #expect(report.status.phase == .notEntitled(betaEnded: true))
        #expect(try air.titles() == ["After the end", "Before the end"])
        #expect(report.status.pending == 1)
        try psql("update public.entitlements set plan = 'beta' where user_id = '\(live.user.id)'")
        #expect(await air.sync().status.phase == .upToDate)
    }
}
