import Foundation
import Testing
@testable import LekonAccount
@testable import LekonSyncEngine

private let configuration = AccountConfiguration(projectURL: URL(string: "https://abc.supabase.co")!, publishableKey: "sb_publishable_test")
private let user = "6F1B6A7E-0000-4000-8000-000000000001"

/// A socket the test feeds: messages it receives come from `deliver`, what it sends is recorded.
private final class ScriptedSocket: RealtimeSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var inbox: [String] = []
    private var waiter: CheckedContinuation<String, Error>?
    private var closed = false
    private(set) var sent: [[String: Any]] = []

    func send(_ text: String) async throws {
        let message = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        try lock.withLock {
            if closed { throw URLError(.networkConnectionLost) }
            sent.append(message)
        }
    }

    func receive() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                if closed { continuation.resume(throwing: URLError(.networkConnectionLost)) } else if !inbox.isEmpty { continuation.resume(returning: inbox.removeFirst()) } else { waiter = continuation }
            }
        }
    }

    func deliver(_ object: [String: Any]) {
        let text = String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        lock.withLock {
            if let waiter { self.waiter = nil; waiter.resume(returning: text) } else { inbox.append(text) }
        }
    }

    func close() {
        lock.withLock {
            closed = true
            waiter?.resume(throwing: URLError(.networkConnectionLost))
            waiter = nil
        }
    }

    var messages: [[String: Any]] { lock.withLock { sent } }
    var isClosed: Bool { lock.withLock { closed } }
}

private final class ScriptedTransport: RealtimeTransport, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var sockets: [ScriptedSocket] = []
    private(set) var urls: [URL] = []
    func connect(_ url: URL) -> RealtimeSocket {
        let socket = ScriptedSocket()
        lock.withLock { sockets.append(socket); urls.append(url) }
        return socket
    }
    var all: [ScriptedSocket] { lock.withLock { sockets } }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var changes: [RealtimePoke.Change] = []
    private var states: [RealtimePoke.State] = []
    private var tokens = 0
    func poke(_ change: RealtimePoke.Change) { lock.withLock { changes.append(change) } }
    func state(_ state: RealtimePoke.State) { lock.withLock { states.append(state) } }
    func nextToken() -> String { lock.withLock { tokens += 1; return "token-\(tokens)" } }
    var pokes: [RealtimePoke.Change] { lock.withLock { changes } }
    var stateLog: [RealtimePoke.State] { lock.withLock { states } }
}

private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

private func joinReply(_ socket: ScriptedSocket) -> [String: Any] {
    let join = socket.messages.first { $0["event"] as? String == "phx_join" }!
    return ["event": "phx_reply", "topic": join["topic"]!, "ref": join["ref"]!, "payload": ["status": "ok", "response": [:]]]
}

private func subscribed() -> [String: Any] { ["event": "system", "topic": "realtime:lekon-sync", "ref": NSNull(),
                                          "payload": ["status": "ok", "extension": "postgres_changes", "message": "Subscribed to PostgreSQL"]] }

private func change(_ seq: Int64, account: String = user.lowercased()) -> [String: Any] {
    ["event": "postgres_changes", "topic": "realtime:lekon-sync", "ref": NSNull(),
     "payload": ["data": ["type": "UPDATE", "table": "sync_heads", "record": ["user_id": account, "last_seq": seq]], "ids": [1]]]
}

@Suite struct RealtimePokeTests {
    @Test func theSocketGoesToTheProjectOverTLSWithThePublishableKey() {
        let url = RealtimePoke.socketURL(configuration)
        #expect(url.absoluteString == "wss://abc.supabase.co/realtime/v1/websocket?apikey=sb_publishable_test&vsn=1.0.0")
        let local = AccountConfiguration(projectURL: URL(string: "http://127.0.0.1:54421")!, publishableKey: "k")
        #expect(RealtimePoke.socketURL(local).absoluteString == "ws://127.0.0.1:54421/realtime/v1/websocket?apikey=k&vsn=1.0.0")
    }

    @Test func joinsItsOwnRowWithItsTokenAndPokesOnEachChange() async throws {
        let transport = ScriptedTransport(), recorder = Recorder()
        let poke = RealtimePoke(configuration: configuration, userId: user, token: { recorder.nextToken() }, transport: transport,
                                sleep: { _ in try await Task.sleep(nanoseconds: 60_000_000_000) },
                                onState: { recorder.state($0) }, onPoke: { recorder.poke($0) })
        await poke.start()
        #expect(await eventually { transport.all.first?.messages.isEmpty == false })
        let socket = try #require(transport.all.first)
        let join = try #require(socket.messages.first)
        #expect(join["event"] as? String == "phx_join")
        let payload = try #require(join["payload"] as? [String: Any])
        #expect(payload["access_token"] as? String == "token-1")
        let changes = try #require((payload["config"] as? [String: Any])?["postgres_changes"] as? [[String: String]])
        #expect(changes == [["event": "UPDATE", "schema": "public", "table": "sync_heads", "filter": "user_id=eq.\(user.lowercased())"]])

        socket.deliver(joinReply(socket))
        #expect(!recorder.stateLog.contains(.subscribed), "joining alone is not yet subscribed")
        socket.deliver(subscribed())
        #expect(await eventually { recorder.stateLog.last == .subscribed })
        socket.deliver(change(7))
        socket.deliver(["event": "presence_state", "topic": "realtime:lekon-sync", "payload": [:]])
        socket.deliver(change(8))
        #expect(await eventually { recorder.pokes.count == 2 })
        #expect(recorder.pokes == [.init(account: user.lowercased(), lastSeq: 7), .init(account: user.lowercased(), lastSeq: 8)])
        await poke.stop()
        #expect(socket.isClosed)
        #expect(recorder.stateLog.last == .disconnected)
    }

    @Test func aClosedOrRefusedChannelConnectsAgainWithAFreshTokenAfterABackoff() async throws {
        let transport = ScriptedTransport(), recorder = Recorder()
        let delays = Recorder()
        let poke = RealtimePoke(configuration: configuration, userId: user, token: { recorder.nextToken() }, transport: transport,
                                sleep: { seconds in
                                    // Backoffs return at once; heartbeats wait.
                                    if seconds < 25 { delays.state(.connecting); return }
                                    try await Task.sleep(nanoseconds: 60_000_000_000)
                                }, random: { 0.5 },
                                onState: { recorder.state($0) }, onPoke: { recorder.poke($0) })
        await poke.start()
        #expect(await eventually { transport.all.first?.messages.isEmpty == false })
        transport.all[0].deliver(["event": "phx_close", "topic": "realtime:lekon-sync", "ref": NSNull(), "payload": [:]])
        #expect(await eventually { transport.all.count == 2 && transport.all[1].messages.isEmpty == false })
        #expect(transport.all[0].isClosed)
        #expect((transport.all[1].messages[0]["payload"] as? [String: Any])?["access_token"] as? String == "token-2")
        let second = transport.all[1]
        second.deliver(["event": "phx_reply", "topic": "realtime:lekon-sync", "ref": second.messages[0]["ref"]!,
                        "payload": ["status": "error", "response": ["reason": "Unauthorized"]]])
        #expect(await eventually { transport.all.count == 3 })
        #expect(delays.stateLog.count == 2)
        await poke.stop()
    }

    @Test func anEndedSessionStopsThePoke() async throws {
        let transport = ScriptedTransport(), recorder = Recorder()
        let poke = RealtimePoke(configuration: configuration, userId: user, token: { throw AccountError.sessionEnded }, transport: transport,
                                sleep: { _ in }, onState: { recorder.state($0) }, onPoke: { recorder.poke($0) })
        await poke.start()
        #expect(await eventually { recorder.stateLog.last == .disconnected })
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(transport.all.isEmpty)
        #expect(recorder.stateLog.filter { $0 == .connecting }.count == 1)
    }

    @Test func heartbeatsAndANewTokenGoOutOnTheChannel() async throws {
        let transport = ScriptedTransport(), recorder = Recorder()
        let ticks = Recorder()
        let poke = RealtimePoke(configuration: configuration, userId: user, token: { recorder.nextToken() }, transport: transport,
                                sleep: { seconds in
                                    // The first heartbeat goes at once; later ones wait.
                                    ticks.state(.connecting)
                                    if ticks.stateLog.count > 1 { try await Task.sleep(nanoseconds: 60_000_000_000) }
                                }, onState: { recorder.state($0) }, onPoke: { recorder.poke($0) })
        await poke.start()
        #expect(await eventually { transport.all.first?.messages.isEmpty == false })
        let socket = transport.all[0]
        socket.deliver(joinReply(socket))
        #expect(await eventually { socket.messages.contains { $0["event"] as? String == "access_token" } })
        let heartbeat = try #require(socket.messages.first { $0["event"] as? String == "heartbeat" })
        #expect(heartbeat["topic"] as? String == "phoenix")
        let update = try #require(socket.messages.first { $0["event"] as? String == "access_token" })
        #expect((update["payload"] as? [String: Any])?["access_token"] as? String == "token-2")
        #expect(update["topic"] as? String == "realtime:lekon-sync")
        await poke.stop()
    }
}
