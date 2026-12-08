import Foundation
import Testing
@testable import LekonAccount
@testable import LekonSyncEngine

/// Realtime pokes against the local Supabase stack (phase 6), when LEKON_SUPABASE_URL and LEKON_SUPABASE_ANON_KEY name it; skipped otherwise.
/// Proves the isolation the design promises (§8): an account's devices are poked by its own changes only, and a subscription that asks for
/// another account's row, or for every row, still gets only its own.
private let stack: AccountConfiguration? = {
    guard let configuration = AccountConfiguration.resolve(info: [:], environment: ProcessInfo.processInfo.environment, debugBuild: true),
          configuration.isLoopback else { return nil }
    return configuration
}()

private final class Pokes: @unchecked Sendable {
    private let lock = NSLock()
    private var changes: [RealtimePoke.Change] = []
    private var state: RealtimePoke.State = .disconnected
    func poke(_ change: RealtimePoke.Change) { lock.withLock { changes.append(change) } }
    func set(_ new: RealtimePoke.State) { lock.withLock { state = new } }
    var received: [RealtimePoke.Change] { lock.withLock { changes } }
    /// The sequences heard for `account`'s row.
    func seqs(of account: AccountUser) -> [Int64?] { received.filter { $0.account == account.id }.map(\.lastSeq) }
    /// Changes of any row but `account`'s.
    func others(than account: AccountUser) -> [RealtimePoke.Change] { received.filter { $0.account != account.id } }
    var subscribed: Bool { lock.withLock { state == .subscribed } }
}

private struct Account {
    let session: AccountSession
    let user: AccountUser
    let service: SupabaseSyncService

    static func signUp(_ configuration: AccountConfiguration) async throws -> Account {
        let session = AccountSession(configuration: configuration, store: MemorySessionStore())
        let user = try #require(await session.signUp(email: "phase6-\(UUID().uuidString.lowercased())@example.com", password: localStackPassword, captchaToken: nil, noticeAccepted: true).user)
        return Account(session: session, user: user, service: SupabaseSyncService(configuration: configuration, session: session))
    }

    func listen(_ configuration: AccountConfiguration, filter: String? = nil) -> (RealtimePoke, Pokes) {
        let pokes = Pokes()
        let session = session
        let poke = RealtimePoke(configuration: configuration, userId: user.id, token: { try await session.validSession().accessToken }, filter: filter,
                                onState: { pokes.set($0) }, onPoke: { pokes.poke($0) })
        return (poke, pokes)
    }

    func pushProject() async throws -> PushAnswer {
        let clock = String(format: "%013lld-0000-aaaaaaaa-0000-4000-8000-00000000000a", Int64(Date().timeIntervalSince1970 * 1000) - 60_000)
        let row: [String: Any] = ["table": "projects", "id": UUID().uuidString.lowercased(), "fields": ["title": "realtime", "archived": false],
                                  "clocks": ["title": clock, "archived": clock]]
        return try await service.push(try JSONSerialization.data(withJSONObject: [row]))
    }
}

/// What a channel that never subscribes most likely means on the local stack: supabase/tests/check_stack.sh says for sure.
private let notSubscribedHint = "if no channel subscribes, run supabase/tests/check_stack.sh: a stack whose database was reset by a newer Supabase CLI than the one that started Realtime refuses every subscription (Postgres 42P10); `supabase stop && supabase start` fixes it (supabase/README.md)"

private func waitUntil(_ seconds: TimeInterval, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return condition()
}

@Suite(.enabled(if: stack != nil), .serialized) struct LocalStackRealtimeTests {
    @Test func anAccountIsPokedByItsOwnChangesOnly() async throws {
        let configuration = try #require(stack)
        let a = try await Account.signUp(configuration), b = try await Account.signUp(configuration)
        let (pokeA, pokesA) = a.listen(configuration)
        let (pokeB, pokesB) = b.listen(configuration)
        // A asks for B's row by name, and for every row: RLS on sync_heads still shows A only its own.
        let (spyNamed, pokesNamed) = a.listen(configuration, filter: "user_id=eq.\(b.user.id)")
        let (spyAll, pokesAll) = a.listen(configuration, filter: "")
        // Someone with only the app's publishable key, signed in as nobody: hears nothing at all, not even that some account changed.
        let anonPokes = Pokes(), anonNamedPokes = Pokes()
        let anonKey = configuration.publishableKey
        let anon = RealtimePoke(configuration: configuration, userId: a.user.id, token: { anonKey }, filter: "",
                                onState: { anonPokes.set($0) }, onPoke: { anonPokes.poke($0) })
        let anonNamed = RealtimePoke(configuration: configuration, userId: b.user.id, token: { anonKey },
                                     onState: { anonNamedPokes.set($0) }, onPoke: { anonNamedPokes.poke($0) })
        let all = [pokeA, pokeB, spyNamed, spyAll, anon, anonNamed]
        for poke in all { await poke.start() }
        defer { Task { for poke in all { await poke.stop() } } }
        #expect(await waitUntil(20) { [pokesA, pokesB, pokesNamed, pokesAll, anonPokes, anonNamedPokes].allSatisfy(\.subscribed) }, "every channel subscribes; \(notSubscribedHint)")

        // Every channel hears only rows of the account it signed in as, whatever filter it asked for. (Each may also hear its own sign-up's
        // insert, which Realtime can deliver late.)
        let pushedB = try await b.pushProject()
        #expect(await waitUntil(10) { pokesB.seqs(of: b.user).contains(pushedB.lastSeq) }, "B's push pokes B with its last_seq")
        try await Task.sleep(nanoseconds: 2_000_000_000)
        #expect(!pokesA.seqs(of: a.user).contains(pushedB.lastSeq) && pokesA.others(than: a.user).isEmpty, "A's own subscription hears nothing of B's push")
        #expect(pokesNamed.received.isEmpty, "a subscription that names B's row hears nothing at all")
        #expect(pokesAll.others(than: a.user).isEmpty, "an unfiltered subscription hears nothing of B's push")

        let pushedA = try await a.pushProject()
        #expect(await waitUntil(10) { pokesA.seqs(of: a.user).contains(pushedA.lastSeq) }, "A's push pokes A")
        #expect(await waitUntil(10) { pokesAll.seqs(of: a.user).contains(pushedA.lastSeq) }, "the unfiltered subscription hears A's own row")
        try await Task.sleep(nanoseconds: 2_000_000_000)
        #expect(pokesB.others(than: b.user).isEmpty, "B hears nothing of A's push")
        #expect(pokesNamed.received.isEmpty, "the subscription naming B's row still hears nothing")
        #expect(pokesA.others(than: a.user).isEmpty && pokesAll.others(than: a.user).isEmpty, "A never hears B's row")
        #expect(anonPokes.received.isEmpty && anonNamedPokes.received.isEmpty,
                "an anonymous subscriber hears nothing of either push: \(anonPokes.received) \(anonNamedPokes.received)")

        // Realtime does not check RLS for deletes, so the server publishes no delete of sync_heads at all: deleting B's account (which deletes
        // its row) reaches no other subscriber, not even as a bare key. Needs the delete-account function served (supabase/tests/run.sh does).
        try await b.session.deleteAccount(password: localStackPassword, captchaToken: nil)
        try await Task.sleep(nanoseconds: 3_000_000_000)
        #expect(pokesA.others(than: a.user).isEmpty && pokesAll.others(than: a.user).isEmpty && pokesNamed.received.isEmpty,
                "nobody hears of B's deletion: \(pokesAll.received)")
    }

    /// Another Mac of a deleted account learns it at its next call: its still-valid token is answered not_signed_in, the refresh is refused,
    /// and its session ends (it shows signed out and keeps its tasks).
    @Test func anotherMacOfADeletedAccountIsSignedOutAtItsNextCall() async throws {
        let configuration = try #require(stack)
        let a = try await Account.signUp(configuration)
        let other = AccountSession(configuration: configuration, store: MemorySessionStore())
        try await other.signIn(email: a.user.email, password: localStackPassword, captchaToken: nil)
        let service = SupabaseSyncService(configuration: configuration, session: other)
        _ = try await service.pull(after: 0, maxRows: 10)
        try await a.session.deleteAccount(password: localStackPassword, captchaToken: nil)
        #expect(try await a.session.state() == .signedOut)
        await #expect(throws: SyncTransportError.sessionEnded) { _ = try await service.pull(after: 0, maxRows: 10) }
        #expect(try await other.state() == .signedOut)
    }

    @Test func aRefreshedTokenKeepsTheSubscription() async throws {
        let configuration = try #require(stack)
        let a = try await Account.signUp(configuration)
        let pokes = Pokes()
        let session = a.session
        // A short heartbeat, and a token that changes on every call, so the channel takes a new access token while it runs.
        var options = RealtimePoke.Options()
        options.heartbeat = 1
        let poke = RealtimePoke(configuration: configuration, userId: a.user.id,
                                token: { try await session.validSession(rejecting: try await session.validSession().accessToken).accessToken },
                                options: options, onState: { pokes.set($0) }, onPoke: { pokes.poke($0) })
        await poke.start()
        defer { Task { await poke.stop() } }
        #expect(await waitUntil(20) { pokes.subscribed }, "the channel subscribes; \(notSubscribedHint)")
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let pushed = try await a.pushProject()
        #expect(await waitUntil(10) { pokes.seqs(of: a.user).contains(pushed.lastSeq) }, "pokes still arrive after the token changed")
        #expect(pokes.subscribed)
    }
}
