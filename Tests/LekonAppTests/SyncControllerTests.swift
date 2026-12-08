import Foundation
import Combine
import AppKit
import SwiftUI
import Testing
@testable import LekonAccount
@_spi(Sync) import LekonCore
import LekonSync
import LekonSyncEngine
@testable import LekonApp

private let remote = AccountConfiguration(projectURL: URL(string: "https://example.supabase.co")!, publishableKey: "sb_publishable_test")
private let me = AccountUser(id: "6f1b6a7e-0000-4000-8000-000000000001", email: "me@example.com")
private let stored = AuthSession(accessToken: "access-0", refreshToken: "refresh-0", expiresAt: Date(timeIntervalSince1970: 4_000_000_000), user: me)

/// The sync server in memory, enough for the controller: pushes merge, pulls page, and a devices table.
private actor Server: SyncService {
    var rows: [SyncKey: (row: SyncRow, seq: Int64)] = [:]
    var seq: Int64 = 0
    var devicesTable: [String: DeviceRecord] = [:]
    var offline = false
    var pushError: SyncTransportError?
    var pushCalls = 0
    var pullCalls = 0
    var deviceCalls = 0
    var pullDelay: UInt64 = 0
    var pushDelay: UInt64 = 0
    var deleteDelay: UInt64 = 0
    var deleteCalls = 0
    var calls: Int { pushCalls + pullCalls + deviceCalls }
    var refuseNotEntitled = false

    func set(_ change: @Sendable (isolated Server) -> Void) { change(self) }

    func push(_ body: Data) async throws -> PushAnswer {
        pushCalls += 1
        if pushDelay > 0 { try? await Task.sleep(nanoseconds: pushDelay) }
        if let pushError { throw pushError }
        if refuseNotEntitled { throw SyncRefusal(code: "not_entitled", status: 403, serverTime: Date()) }
        if offline { throw SyncTransportError.offline("offline") }
        for change in try JSONDecoder().decode([SyncRow].self, from: body) {
            let merged = SyncMerge.merge(rows[change.key]?.row, change)
            guard merged != rows[change.key]?.row else { continue }
            seq += 1
            rows[change.key] = (merged, seq)
        }
        return PushAnswer(accepted: 1, lastSeq: seq, serverTime: Date())
    }
    func pull(after cursor: Int64, maxRows: Int) async throws -> PullAnswer {
        pullCalls += 1
        if pullDelay > 0 { try? await Task.sleep(nanoseconds: pullDelay) }
        if offline { throw SyncTransportError.offline("offline") }
        let newer = rows.values.filter { $0.seq > cursor }.sorted { $0.seq < $1.seq }.map { PulledRow(row: $0.row, serverSeq: $0.seq) }
        let page = Array(newer.prefix(maxRows))
        return PullAnswer(rows: page, hasMore: newer.count > maxRows, cursor: page.last?.serverSeq ?? cursor, lastSeq: seq, serverTime: Date())
    }
    func devices() async throws -> [DeviceRecord] {
        deviceCalls += 1
        if offline { throw SyncTransportError.offline("offline") }
        return devicesTable.values.sorted { $0.id < $1.id }
    }
    func save(device: DeviceRecord) async throws { deviceCalls += 1; devicesTable[device.id] = device }
    func setSuggestions(device id: String, on: Bool) async throws { devicesTable[id]?.suggestionsOn = on }
    func deleteDevice(_ id: String) async throws {
        deleteCalls += 1
        if deleteDelay > 0 { try? await Task.sleep(nanoseconds: deleteDelay) }
        devicesTable[id] = nil
    }
    func entitlement() async throws -> Entitlement? { nil }
}

private func tempStore(_ titles: [String] = []) throws -> LekonStore {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-sync-app-\(UUID().uuidString)/db.sqlite")
    let store = try LekonStore.open(databaseURL: url)
    for title in titles { _ = try store.capture(Capture(title: title)) }
    return store
}

/// The Realtime poke as the test drives it: whether it runs, and the callbacks the controller gave it.
private final class FakePoke: PokeSource, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var starts = 0
    var onState: (@Sendable (RealtimePoke.State) -> Void)?
    var onPoke: (@Sendable (RealtimePoke.Change) -> Void)?
    func start() async { lock.withLock { running = true; starts += 1 } }
    func stop() async { lock.withLock { running = false } }
    var isRunning: Bool { lock.withLock { running } }
    var startCount: Int { lock.withLock { starts } }

    var factory: SyncController.PokeFactory {
        { _, _, _, onState, onPoke in
            self.onState = onState
            self.onPoke = onPoke
            return self
        }
    }
}

@MainActor
private func controller(_ store: LekonStore, server: Server, poke: FakePoke? = nil) -> SyncController {
    let defaults = UserDefaults(suiteName: "lekon-sync-tests-\(UUID().uuidString)")!
    let session = AccountSession(configuration: remote, store: MemorySessionStore(stored))
    return SyncController(configuration: remote, session: session, replica: { SyncReplica(store: store) }, service: { _, _, _ in server }, poke: poke?.factory,
                          pollInterval: 3600, pokeJitter: 0...0, defaults: defaults)
}

@MainActor
private func eventually(_ seconds: TimeInterval = 5, _ condition: () async throws -> Bool) async rethrows -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if try await condition() { return true }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    return try await condition()
}

@MainActor
@Suite struct SyncControllerTests {
    @Test func anEmptyMacJoinsWithoutAskingAndSyncs() async throws {
        let server = Server(), store = try tempStore()
        let sync = controller(store, server: server)
        await sync.signedIn(me)
        #expect(sync.setup == .none && sync.isRunning)
        #expect(try SyncReplica(store: store).accountId() == me.id)
        _ = try store.capture(Capture(title: "First"))
        #expect(await sync.syncNowAndWait()?.phase == .upToDate)
        #expect(await server.rows.count == 1)
        await sync.signingOut()
        #expect(!sync.isRunning)
    }

    @Test func aMacWithTasksJoinsAnEmptyAccountWithoutAsking() async throws {
        let server = Server(), store = try tempStore(["Mine"])
        let sync = controller(store, server: server)
        await sync.signedIn(me)
        #expect(sync.setup == .none && sync.isRunning)
        #expect(sync.backup?.lastPathComponent.hasPrefix("Lekon-before-sync-") == true)
        #expect(await sync.syncNowAndWait()?.phase == .upToDate)
        #expect(await server.rows.count == 1)
        await sync.signingOut()
    }

    @Test func bothSidesWithTasksAskOnceThenMerge() async throws {
        let server = Server()
        let firstSync = controller(try tempStore(["From the other Mac"]), server: server)
        await firstSync.signedIn(me)
        _ = await firstSync.syncNowAndWait()
        await firstSync.signingOut()

        let store = try tempStore(["On this Mac"])
        let sync = controller(store, server: server)
        await sync.signedIn(me)
        #expect(sync.setup == .askMerge && !sync.isRunning)
        #expect(try SyncReplica(store: store).accountId() == nil, "nothing changes before the answer")
        await sync.join(.merge)
        #expect(sync.isRunning)
        _ = await sync.syncNowAndWait()
        #expect(try store.list().items.map(\.title).sorted() == ["From the other Mac", "On this Mac"])
        await sync.signingOut()
    }

    @Test func aFileOfAnotherAccountNeverMergesSilently() async throws {
        let server = Server(), store = try tempStore(["Old account's task"])
        try store.syncWrite { try $0.execute(sql: "UPDATE sync_state SET account_id = 'someone-else' WHERE id = 1") }
        let sync = controller(store, server: server)
        await sync.signedIn(me)
        #expect(sync.setup == .otherAccount && !sync.isRunning)
        sync.askToAdd()
        #expect(sync.setup == .confirmAdd)
        await sync.join(.merge)
        #expect(try SyncReplica(store: store).accountId() == me.id)
        _ = await sync.syncNowAndWait()
        #expect(await server.rows.count == 1)
        await sync.signingOut()
    }

    @Test func anOfflineCheckChangesNothingAndCanBeRetried() async throws {
        let server = Server(), store = try tempStore(["Mine"])
        await server.set { $0.offline = true }
        let sync = controller(store, server: server)
        await sync.signedIn(me)
        guard case .failed(let message) = sync.setup else { Issue.record("\(sync.setup)"); return }
        #expect(message.contains("could not reach the sync server"))
        #expect(try SyncReplica(store: store).accountId() == nil)
        await server.set { $0.offline = false }
        await sync.retrySetup()
        #expect(sync.isRunning)
        await sync.signingOut()
    }

    @Test func suggestionsStayOnOneMac() async throws {
        let server = Server(), macStore = try tempStore()
        let mac = controller(macStore, server: server), air = controller(try tempStore(), server: server)
        var macOn = true, airOn = false
        mac.suggestionsOn = { macOn }
        mac.turnOffSuggestions = { macOn = false }
        air.suggestionsOn = { airOn }
        await mac.signedIn(me)
        await air.signedIn(me)
        _ = await mac.syncNowAndWait()
        _ = await air.syncNowAndWait()
        // The air asks before turning Suggestions on: the Mac mini has them.
        let holder = await air.suggestionsHolder()
        #expect(holder?.id == (try SyncReplica(store: macStore).deviceId()))
        airOn = true
        await air.claimSuggestions()
        #expect(await server.devicesTable.values.filter(\.suggestionsOn).count == 1)
        // The other Mac obeys at its next check.
        _ = await mac.syncNowAndWait()
        #expect(!macOn)
        #expect(mac.suggestionsNote?.hasPrefix("Suggestions moved to") == true)
        await mac.signingOut()
        await air.signingOut()
        #expect(await server.devicesTable.isEmpty, "signing out takes each Mac out of the devices")
    }

    /// The engine says the session ended (or the server refuses a fresh token) while the Keychain still holds the session: sync must neither
    /// restart at once nor sign out, and must call the server at most a couple of times a second.
    @Test func aRefusedSessionNeverHammersTheServer() async throws {
        for error in [SyncTransportError.sessionEnded, .tokenRefused] {
            let server = Server(), store = try tempStore(["Pending"])
            try store.syncWrite { try $0.execute(sql: "UPDATE sync_state SET account_id = ? WHERE id = 1", arguments: [me.id]) }
            await server.set { $0.pushError = error }
            let session = AccountSession(configuration: remote, store: MemorySessionStore(stored))
            let sync = SyncController(configuration: remote, session: session, replica: { SyncReplica(store: store) }, service: { _, _, _ in server }, pollInterval: 3600,
                                      defaults: UserDefaults(suiteName: "lekon-sync-tests-\(UUID().uuidString)")!)
            let account = AccountModel(session: session, replica: { SyncReplica(store: store) }, sync: sync)
            await account.load()
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let calls = await server.pushCalls
            #expect(calls <= 2, "\(error): \(calls) push calls in a second")
            #expect(account.state == .signedIn(me))
            // Still signed in, so Settings never says "Signed out" while it waits.
            if case .waiting(_, .serverError) = sync.status?.phase {} else { Issue.record("\(error): \(String(describing: sync.status?.phase))") }
            await sync.signingOut()
        }
    }

    /// A lapsed account's local edits do not start passes: its pushes are refused anyway, and pulls keep their schedule.
    @Test func aLapsedAccountDoesNotSyncAfterEveryEdit() async throws {
        let server = Server(), store = try tempStore()
        try store.syncWrite { try $0.execute(sql: "UPDATE sync_state SET account_id = ? WHERE id = 1", arguments: [me.id]) }
        _ = try store.capture(Capture(title: "Before"))
        await server.set { $0.refuseNotEntitled = true }
        let sync = controller(store, server: server)
        await sync.signedIn(me)
        #expect(await eventually { sync.status?.phase == .notEntitled(betaEnded: true) })
        let calls = await server.pushCalls
        _ = try store.capture(Capture(title: "After"))
        try await Task.sleep(nanoseconds: 3_000_000_000)
        #expect(await server.pushCalls == calls, "no pass after a local edit while lapsed")
        await sync.signingOut()
    }

    @Test func aPokeFromAnotherDevicePullsSoonAndOwnChangesAreIgnored() async throws {
        let server = Server(), store = try tempStore(), poke = FakePoke()
        let sync = controller(store, server: server, poke: poke)
        await sync.signedIn(me)
        #expect(await eventually { poke.isRunning && poke.startCount == 1 })
        #expect(await eventually { sync.status?.phase == .upToDate })

        // Another Mac of the account pushes a task; the server pokes this one.
        let other = try tempStore(["From the other Mac"])
        let otherReplica = SyncReplica(store: other)
        try otherReplica.adopt(account: me.id, as: .merge)
        let body = try SyncBatches.calls(otherReplica.outgoing().map { SyncBatches.Item(row: $0.row, activeContext: $0.isActiveContext) }, limits: .server)[0].body
        let answer = try await server.push(body)
        let pullsBefore = await server.pullCalls
        poke.onPoke?(RealtimePoke.Change(account: me.id, lastSeq: answer.lastSeq))
        #expect(try await eventually { try store.list(TaskQuery(limit: 10)).items.map(\.title) == ["From the other Mac"] })
        #expect(await server.pullCalls > pullsBefore)

        // A poke for a change this Mac already has (its own push, or one it pulled) starts nothing.
        try await Task.sleep(nanoseconds: 300_000_000)
        let pulls = await server.pullCalls
        poke.onPoke?(RealtimePoke.Change(account: me.id, lastSeq: answer.lastSeq))
        poke.onPoke?(RealtimePoke.Change(account: "someone-else", lastSeq: 999))
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(await server.pullCalls == pulls)

        // Every (re)subscription catches up once.
        poke.onState?(.subscribed)
        #expect(await eventually { await server.pullCalls > pulls })
        #expect(sync.realtimeSubscribed)
        poke.onState?(.disconnected)
        #expect(await eventually { !sync.realtimeSubscribed })

        await sync.signingOut()
        #expect(!poke.isRunning)
    }

    @Test func aLapsedAccountStopsThePoke() async throws {
        let server = Server(), store = try tempStore(), poke = FakePoke()
        try store.syncWrite { try $0.execute(sql: "UPDATE sync_state SET account_id = ? WHERE id = 1", arguments: [me.id]) }
        _ = try store.capture(Capture(title: "Before"))
        await server.set { $0.refuseNotEntitled = true }
        let sync = controller(store, server: server, poke: poke)
        await sync.signedIn(me)
        #expect(await eventually { sync.status?.phase == .notEntitled(betaEnded: true) })
        #expect(await eventually { !poke.isRunning })
        await server.set { $0.refuseNotEntitled = false }
        sync.syncNow()
        #expect(await eventually { poke.isRunning })
        await sync.signingOut()
    }

    @Test func aStopRightAfterAStartLeavesThePokeStopped() async throws {
        for _ in 0..<20 {
            let server = Server(), store = try tempStore(), poke = FakePoke()
            try store.syncWrite { try $0.execute(sql: "UPDATE sync_state SET account_id = ? WHERE id = 1", arguments: [me.id]) }
            let sync = controller(store, server: server, poke: poke)
            await sync.signedIn(me)
            await sync.signingOut()
            try await Task.sleep(nanoseconds: 50_000_000)
            #expect(!poke.isRunning, "the poke started after the sign-out stopped it")
        }
    }

    /// The engine says the session ended, but the Keychain still holds one: Settings shows waiting, never "Signed out", whether the loop or
    /// Sync Now ran the pass.
    @Test func whenTheEngineAndTheKeychainDisagreeItShowsWaitingNeverSignedOut() async throws {
        let server = Server(), store = try tempStore(["Pending"])
        try store.syncWrite { try $0.execute(sql: "UPDATE sync_state SET account_id = ? WHERE id = 1", arguments: [me.id]) }
        await server.set { $0.pushError = .sessionEnded }
        let sync = controller(store, server: server)
        var phases: [SyncStatus.Phase] = []
        let watch = sync.$status.sink { if let phase = $0?.phase { phases.append(phase) } }
        defer { watch.cancel() }
        await sync.signedIn(me)
        #expect(await eventually { if case .waiting(_, .serverError) = sync.status?.phase { true } else { false } })
        let now = await sync.syncNowAndWait()
        if case .waiting(_, .serverError(let message))? = now?.phase {
            #expect(message == "The sync server did not accept this Mac's sign-in.")
        } else {
            Issue.record("Sync Now returned \(String(describing: now?.phase))")
        }
        #expect(sync.isRunning, "the loop keeps going while the Keychain holds a session")
        #expect(!phases.contains(.signedOut), "published: \(phases)")
        await sync.signingOut()
    }

    @Test func everyStateHasPlainWords() {
        let phases: [SyncStatus.Phase] = [.starting, .syncing, .upToDate, .offline, .serverAsleep, .waiting(until: Date(), reason: .busy),
                                          .waiting(until: Date(), reason: .rateLimited), .waiting(until: Date(), reason: .localChanges),
                                          .waiting(until: Date(), reason: .serverError("The server failed.")),
                                          .notEntitled(betaEnded: true), .notEntitled(betaEnded: false), .databaseFull, .clockSkew(offset: 720), .stuck("Stuck."), .signedOut]
        for phase in phases {
            let display = SyncStatusDisplay.make(SyncStatus(phase: phase))
            #expect(!display.headline.isEmpty)
            #expect(!(display.headline + (display.detail ?? "")).contains("GTD"))
        }
        #expect(SyncStatusDisplay.make(SyncStatus(phase: .notEntitled(betaEnded: true))).detail == SyncText.betaEnded)
        #expect(SyncStatusDisplay.make(SyncStatus(phase: .clockSkew(offset: 720))).detail?.contains("12 minutes ahead") == true)
        let held = (0..<7).map { HeldChange(key: SyncKey("tasks", "\($0)"), title: "Task \($0)", reason: "Why") }
        let display = SyncStatusDisplay.make(SyncStatus(phase: .upToDate, pending: 7, held: held))
        #expect(display.held.count == 5 && display.moreHeld == 2 && display.tone == .warning)
        #expect(display.pending == "7 changes on this Mac wait to sync.")
    }
}

/// Settings → Account's sync switch (sync.md, "Turning sync off"), driven through the account model as the toggle and `defaults write` drive it.
@MainActor
private func switchedAccount(_ store: LekonStore, server: Server, poke: FakePoke? = nil, http: StubHTTP? = nil) -> (AccountModel, SyncController) {
    let defaults = UserDefaults(suiteName: "lekon-sync-switch-\(UUID().uuidString)")!
    let session = http.map { AccountSession(configuration: remote, store: MemorySessionStore(stored), http: $0.session) }
        ?? AccountSession(configuration: remote, store: MemorySessionStore(stored))
    let sync = SyncController(configuration: remote, session: session, replica: { SyncReplica(store: store) }, service: { _, _, _ in server }, poke: poke?.factory,
                              pollInterval: 3600, pokeJitter: 0...0, defaults: defaults)
    return (AccountModel(session: session, replica: { SyncReplica(store: store) }, sync: sync), sync)
}

@MainActor
@Suite struct SyncSwitchTests {
    @Test func syncIsOnUnlessTurnedOff() {
        let defaults = UserDefaults(suiteName: "lekon-sync-switch-\(UUID().uuidString)")!
        #expect(defaults.syncEnabled)
        defaults.set(false, forKey: UserDefaults.syncEnabledKey)
        #expect(!defaults.syncEnabled)
    }

    @Test func offStopsSyncKeepsTheSessionAndOnSendsWhatChangedMeanwhile() async throws {
        let server = Server(), store = try tempStore(), poke = FakePoke()
        let (account, sync) = switchedAccount(store, server: server, poke: poke)
        await account.load()
        #expect(await eventually { sync.isRunning && poke.isRunning })
        _ = try store.capture(Capture(title: "Before"))
        #expect(await sync.syncNowAndWait()?.phase == .upToDate)

        await account.setSyncEnabled(false)
        #expect(!account.syncEnabled && !sync.defaults.syncEnabled)
        #expect(!sync.isRunning && !poke.isRunning && sync.status == nil)
        #expect(account.state == .signedIn(me), "turning sync off never signs out")
        #expect(try SyncReplica(store: store).accountId() == me.id, "the file stays with its account")

        let callsWhileOff = await server.calls
        _ = try store.capture(Capture(title: "While off"))
        sync.syncNow()
        await sync.claimSuggestions()
        #expect(await sync.syncNowAndWait() == nil)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await server.calls == callsWhileOff, "nothing is sent while sync is off")
        #expect(try SyncReplica(store: store).pendingCount() > 0, "the change waits on this Mac")

        await account.setSyncEnabled(true)
        #expect(await eventually { sync.isRunning && poke.isRunning })
        #expect(await eventually { await server.rows.values.contains { $0.row.fields["title"] == .text("While off") } })
        #expect(await eventually { (try? SyncReplica(store: store).pendingCount()) == 0 })
        await sync.signingOut()
    }

    @Test func turnedOffAtLaunchNothingStartsUntilItIsOn() async throws {
        let server = Server(), store = try tempStore(["On this Mac"])
        let (account, sync) = switchedAccount(store, server: server)
        sync.defaults.syncEnabled = false
        await account.load()
        #expect(account.state == .signedIn(me) && !account.syncEnabled)
        #expect(!sync.isRunning && sync.setup == .none)
        #expect(try SyncReplica(store: store).accountId() == nil, "first sign-in waits for sync to be on")
        #expect(await server.calls == 0)

        await account.setSyncEnabled(true)
        #expect(sync.isRunning)
        #expect(try SyncReplica(store: store).accountId() == me.id)
        await sync.signingOut()
    }

    @Test func signingOutWithSyncOffSinceLaunchStillRemovesThisMacsDevice() async throws {
        let server = Server(), store = try tempStore()
        let first = controller(store, server: server)
        await first.signedIn(me)
        _ = await first.syncNowAndWait()
        await first.stop()
        #expect(await server.devicesTable.count == 1)

        let (account, sync) = switchedAccount(store, server: server)
        sync.defaults.syncEnabled = false
        await account.load()
        await sync.signingOut()
        #expect(await server.devicesTable.isEmpty)
    }

    @Test func aChangeFromAnotherProcessIsFollowed() async throws {
        let server = Server(), store = try tempStore()
        let (account, sync) = switchedAccount(store, server: server)
        await account.load()
        #expect(sync.isRunning)
        // What `defaults write <domain> syncEnabled -bool false` does: the key changes under the app, which only observes it.
        sync.defaults.set(false, forKey: UserDefaults.syncEnabledKey)
        #expect(await eventually { !account.syncEnabled && !sync.isRunning })
        sync.defaults.removeObject(forKey: UserDefaults.syncEnabledKey)
        #expect(await eventually { account.syncEnabled && sync.isRunning })
        await sync.signingOut()
    }

    @Test func offDuringFirstSignInsQuestionAsksAgainWhenOn() async throws {
        let server = Server()
        let other = controller(try tempStore(["From the other Mac"]), server: server)
        await other.signedIn(me)
        _ = await other.syncNowAndWait()
        await other.signingOut()

        let store = try tempStore(["On this Mac"])
        let (account, sync) = switchedAccount(store, server: server)
        await account.load()
        #expect(sync.setup == .askMerge)
        await account.setSyncEnabled(false)
        #expect(sync.setup == .none && !sync.isRunning)
        #expect(try SyncReplica(store: store).accountId() == nil)
        await account.setSyncEnabled(true)
        #expect(sync.setup == .askMerge, "the question comes back; nothing was decided for the user")
        await sync.signingOut()
    }

    @Test func offAndOnWhileTheAccountIsCheckedJoinsOnce() async throws {
        let server = Server(), store = try tempStore(["On this Mac"])
        await server.set { $0.pullDelay = 300_000_000 }
        let (account, sync) = switchedAccount(store, server: server)
        let loading = Task { await account.load() }
        #expect(await eventually { sync.setup == .checking })
        await account.setSyncEnabled(false)
        await account.setSyncEnabled(true)
        await loading.value
        #expect(await eventually { sync.isRunning && sync.setup == .none })
        await server.set { $0.pullDelay = 0 }
        _ = await sync.syncNowAndWait()
        let device = try SyncReplica(store: store).deviceId()
        #expect(await server.devicesTable.keys.sorted() == [device].compactMap { $0 }, "one adoption, one device")
        let folder = try #require(sync.backup).deletingLastPathComponent()
        let backups = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("Lekon-before-sync-") }
        #expect(backups.count == 1)
        await sync.signingOut()
    }

    @Test func aPassRunningWhenSyncTurnsOffSendsNothingMadeAfter() async throws {
        let server = Server(), store = try tempStore()
        let (account, sync) = switchedAccount(store, server: server)
        await account.load()
        _ = await sync.syncNowAndWait()
        await server.set { $0.pushDelay = 800_000_000 }
        let before = await server.pushCalls
        _ = try store.capture(Capture(title: "On the wire"))
        sync.syncNow()
        #expect(await eventually { await server.pushCalls > before })
        let pausing = Task { await account.setSyncEnabled(false) }
        #expect(await eventually { !account.syncEnabled })
        _ = try store.capture(Capture(title: "Made after off"))
        await pausing.value
        #expect(!sync.isRunning)
        let titles = await server.rows.values.compactMap { row -> String? in if case .text(let title)? = row.row.fields["title"] { title } else { nil } }
        #expect(titles.contains("On the wire"), "a request already sent finishes and counts")
        #expect(!titles.contains("Made after off"), "a change made after sync was off stays on this Mac")
        let calls = await server.calls
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await server.calls == calls, "the pass makes no more calls")
    }

    @Test func turningSyncOnDuringSignOutStartsNothing() async throws {
        let server = Server(), store = try tempStore()
        let (account, sync) = switchedAccount(store, server: server)
        await account.load()
        _ = await sync.syncNowAndWait()
        await account.setSyncEnabled(false)
        await server.set { $0.deleteDelay = 800_000_000 }
        let signingOut = Task { await sync.signingOut() }
        #expect(await eventually { await server.deleteCalls > 0 })
        await account.setSyncEnabled(true)
        await signingOut.value
        #expect(!sync.isRunning, "sign-out leaves the loop stopped")
        await sync.stop()
    }

    @Test func turningSyncOnDuringTheWholeSignOutStartsNothing() async throws {
        let server = Server(), store = try tempStore()
        let http = StubHTTP { _ in (204, Data()) }
        let (account, sync) = switchedAccount(store, server: server, http: http)
        await account.load()
        _ = await sync.syncNowAndWait()
        await account.setSyncEnabled(false)
        await server.set { $0.deleteDelay = 800_000_000 }
        let signingOut = Task { await account.signOut(.keep) }
        #expect(await eventually { await server.deleteCalls > 0 })
        await account.setSyncEnabled(true)
        #expect(!sync.isRunning)
        await signingOut.value
        #expect(account.state == .signedOut && !sync.isRunning)
        #expect(try SyncReplica(store: store).accountId() == nil, "the copy is detached, as Keep a Copy does")
        await sync.stop()
    }

    /// The real service over a stub, gated as the controller gates it.
    private func gatedSupabase(_ http: StubHTTP) -> (GatedSyncService, SyncGate, UserDefaults) {
        let session = AccountSession(configuration: remote, store: MemorySessionStore(stored), http: http.session)
        let defaults = UserDefaults(suiteName: "lekon-sync-gate-\(UUID().uuidString)")!
        let gate = SyncGate(defaults: defaults)
        let inner = SupabaseSyncService(configuration: remote, session: session, http: http.session, admit: gate.admitting(gate.epoch))
        return (GatedSyncService(inner: inner, gate: gate, epoch: gate.epoch), gate, defaults)
    }

    @Test func aRefusedTokenAfterOffIsNeitherRefreshedNorTriedAgain() async throws {
        let http = StubHTTP { request in
            if request.url.path.hasSuffix("/token") { return AuthReply.session() }
            if request.headers["Authorization"] == "Bearer access-0" {
                Thread.sleep(forTimeInterval: 0.3)
                return (401, Data("{}".utf8))
            }
            return (200, Data("{\"accepted\":0,\"last_seq\":0}".utf8))
        }
        let (service, gate, defaults) = gatedSupabase(http)
        let pushing = Task { try? await service.push(Data("[]".utf8)) }
        #expect(await eventually { http.requests.count == 1 })
        defaults.syncEnabled = false
        gate.close()
        _ = await pushing.value
        #expect(http.requests.count == 1, "no refresh and no second push after sync went off")
    }

    @Test func aDeviceMissingAfterOffIsNotAdded() async throws {
        let http = StubHTTP { request in
            if request.method == "PATCH" { Thread.sleep(forTimeInterval: 0.3); return (200, Data("[]".utf8)) }
            return (201, Data())
        }
        let (service, gate, defaults) = gatedSupabase(http)
        let saving = Task { try? await service.save(device: DeviceRecord(id: UUID().uuidString, name: "Mac", suggestionsOn: false, lastSeenAt: nil)) }
        #expect(await eventually { http.requests.contains { $0.method == "PATCH" } })
        defaults.syncEnabled = false
        gate.close()
        await saving.value
        #expect(http.requests.count == 1, "the PATCH's answer is not followed by a POST after sync went off")
    }

    @Test func aFailedDeletionDuringFirstSignInsCheckChecksAgain() async throws {
        let server = Server(), store = try tempStore(["Not joined yet"])
        let http = StubHTTP { _ in AuthReply.error(400, code: "invalid_credentials") }
        let (account, sync) = switchedAccount(store, server: server, http: http)
        await server.set { $0.pullDelay = 500_000_000 }
        let loading = Task { await account.load() }
        #expect(await eventually { sync.setup == .checking })
        #expect(!(await account.deleteAccount(password: "wrong password 1", captchaToken: "t")))
        #expect(account.error != nil, "the deletion's failure is shown")
        await loading.value
        #expect(account.state == .signedIn(me))
        #expect(await eventually { sync.setup == .askMerge || sync.isRunning }, "first sign-in carries on: \(sync.setup)")
        await sync.signingOut()
    }

    @Test func aQuickOffAndOnEndsRunning() async throws {
        let server = Server(), store = try tempStore()
        let (account, sync) = switchedAccount(store, server: server)
        await account.load()
        async let off: Void = account.setSyncEnabled(false)
        async let on: Void = account.setSyncEnabled(true)
        _ = await (off, on)
        #expect(account.syncEnabled == sync.defaults.syncEnabled)
        #expect(sync.isRunning == sync.defaults.syncEnabled)
        await sync.signingOut()
    }
}
