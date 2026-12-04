import Foundation
import LekonAccount

/// The Realtime "you have changes" poke (docs/design/sync.md §1 and §10, phase 6). The device subscribes, with its own access token, to Postgres
/// changes of its own account's row in `sync_heads`, which `sync_push` and the purge update. Each change is a poke: the app pulls soon after.
/// Correctness never depends on it: the app still pulls on a timer, on wake and after local changes, so a lost poke only delays a pull.
///
/// Isolation is the server's: Realtime checks every change against the subscriber's RLS (`own_head`: a user reads only their own `sync_heads`
/// row), so a subscription can never see another account's row, whatever filter it asks for. The filter only spares the server work.
/// supabase/tests/database/01_isolation.test.sql and the live tests prove both.
///
/// The protocol is Phoenix channels over a WebSocket (`/realtime/v1/websocket`): `phx_join` with the subscription and the access token, a
/// `heartbeat` every 25 seconds, `access_token` when the session refreshes, and `postgres_changes` messages. Any error, close or silence closes
/// the socket and connects again after a backoff (1 s doubling to 60 s, with jitter), with a fresh token.
public actor RealtimePoke {
    public struct Options: Sendable {
        public var heartbeat: TimeInterval = 25
        /// No message (a heartbeat reply included) for this long: the connection is dead.
        public var silence: TimeInterval = 60
        public var maximumBackoff: TimeInterval = 60
        public init() {}
    }

    /// The connection, as the app shows it and to pick the polling interval. `subscribed` comes once Realtime confirms the Postgres subscription;
    /// changes made before it are not delivered, so the app pulls once on every `subscribed`.
    public enum State: Equatable, Sendable { case connecting, subscribed, disconnected }

    /// One change of a `sync_heads` row: whose (always this account's, by RLS) and the account's sequence after it.
    public struct Change: Equatable, Sendable {
        public var account: String?
        public var lastSeq: Int64?
        public init(account: String?, lastSeq: Int64?) { self.account = account; self.lastSeq = lastSeq }
    }

    let configuration: AccountConfiguration
    let userId: String
    let token: @Sendable () async throws -> String
    let transport: RealtimeTransport
    let options: Options
    let filter: String
    let sleep: @Sendable (TimeInterval) async throws -> Void
    let random: @Sendable () -> Double
    private let onPoke: @Sendable (Change) -> Void
    private let onState: @Sendable (State) -> Void
    private var loop: Task<Void, Never>?
    private var socket: RealtimeSocket?
    private var ref = 0
    private var failures = 0

    /// `token` returns a valid access token (`AccountSession.validSession`); when it throws `sessionEnded` or `notSignedIn`, the poke stops.
    /// `onPoke` gets the changed row's account and its `last_seq`, when the message has them. `filter` is for the isolation tests only (empty: every row the server lets this user see).
    public init(configuration: AccountConfiguration, userId: String, token: @escaping @Sendable () async throws -> String,
                transport: RealtimeTransport = URLSessionRealtimeTransport(), options: Options = Options(),
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000)) },
                random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
                filter: String? = nil,
                onState: @escaping @Sendable (State) -> Void = { _ in }, onPoke: @escaping @Sendable (Change) -> Void) {
        self.configuration = configuration
        self.userId = userId.lowercased()
        self.token = token
        self.transport = transport
        self.options = options
        self.sleep = sleep
        self.random = random
        self.filter = filter ?? "user_id=eq.\(userId.lowercased())"
        self.onState = onState
        self.onPoke = onPoke
    }

    /// The socket address: the project's host over `wss` (`ws` only for the local stack over plain HTTP, which only a debug build accepts).
    public static func socketURL(_ configuration: AccountConfiguration) -> URL {
        var components = URLComponents(url: configuration.projectURL.appendingPathComponent("realtime/v1/websocket"), resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        components.queryItems = [URLQueryItem(name: "apikey", value: configuration.publishableKey), URLQueryItem(name: "vsn", value: "1.0.0")]
        return components.url!
    }

    public func start() {
        guard loop == nil else { return }
        loop = Task { await self.run() }
    }

    public func stop() async {
        let running = loop
        loop = nil
        running?.cancel()
        socket?.close()
        socket = nil
        await running?.value
    }

    public var isRunning: Bool { loop != nil }

    private func run() async {
        failures = 0
        while !Task.isCancelled {
            onState(.connecting)
            do {
                try await connectOnce()
            } catch is CancellationError {
                break
            } catch AccountError.sessionEnded, AccountError.notSignedIn, AccountError.notConfigured {
                break
            } catch {
                // Closed, refused or silent: connect again after the backoff.
            }
            socket?.close()
            socket = nil
            onState(.disconnected)
            guard !Task.isCancelled else { break }
            failures += 1
            let delay = min(options.maximumBackoff, pow(2, Double(min(failures - 1, 6)))) * (0.75 + 0.5 * random())
            do { try await sleep(delay) } catch { break }
        }
        onState(.disconnected)
    }

    private enum Failure: Error { case closed, refused(String), silent }

    /// One connection: join, then read messages and send heartbeats until something fails.
    private func connectOnce() async throws {
        let first = try await token()
        let socket = transport.connect(Self.socketURL(configuration))
        self.socket = socket
        let topic = "realtime:lekon-sync"
        let joinRef = nextRef()
        try await socket.send(Self.encode(topic: topic, event: "phx_join", ref: joinRef, joinRef: joinRef, payload: [
            "config": [
                "broadcast": ["ack": false, "self": false],
                "presence": ["key": "", "enabled": false],
                "postgres_changes": [["event": "UPDATE", "schema": "public", "table": "sync_heads"].merging(filter.isEmpty ? [:] : ["filter": filter]) { $1 }],
                "private": false,
            ],
            "access_token": first,
        ]))
        let lastHeard = Clock()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while true {
                    let text = try await socket.receive()
                    lastHeard.touch()
                    try await self.handle(text, joinRef: joinRef)
                }
            }
            group.addTask {
                var current = first
                while true {
                    try await self.sleep(self.options.heartbeat)
                    try Task.checkCancellation()
                    if lastHeard.since > self.options.silence { throw Failure.silent }
                    try await socket.send(Self.encode(topic: "phoenix", event: "heartbeat", ref: await self.nextRef(), joinRef: nil, payload: [:]))
                    // The session refreshes about hourly; the channel keeps its subscription only with a valid token.
                    let fresh = try await self.token()
                    if fresh != current {
                        current = fresh
                        try await socket.send(Self.encode(topic: topic, event: "access_token", ref: await self.nextRef(), joinRef: joinRef, payload: ["access_token": fresh]))
                    }
                }
            }
            do {
                try await group.next()
            } catch {
                // Closing the socket ends the reader's wait; the heartbeat's sleep ends with the cancellation.
                socket.close()
                group.cancelAll()
                throw error
            }
        }
    }

    private func handle(_ text: String, joinRef: String) throws {
        guard let message = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any], let event = message["event"] as? String else { return }
        let payload = message["payload"] as? [String: Any] ?? [:]
        switch event {
        case "phx_reply":
            guard message["ref"] as? String == joinRef else { return }
            guard payload["status"] as? String == "ok" else {
                throw Failure.refused(((payload["response"] as? [String: Any])?["reason"] as? String) ?? "join refused")
            }
            // Joined; the Postgres subscription is ready only when the `system` message below says so.
        case "postgres_changes":
            let record = (payload["data"] as? [String: Any])?["record"] as? [String: Any]
            onPoke(Change(account: (record?["user_id"] as? String)?.lowercased(), lastSeq: (record?["last_seq"] as? NSNumber)?.int64Value))
        case "system":
            if payload["status"] as? String == "error" { throw Failure.refused(payload["message"] as? String ?? "system error") }
            if payload["status"] as? String == "ok", payload["extension"] as? String == "postgres_changes" {
                failures = 0
                onState(.subscribed)
            }
        case "phx_close", "phx_error":
            throw Failure.closed
        default:
            break
        }
    }

    private func nextRef() -> String {
        ref += 1
        return String(ref)
    }

    static func encode(topic: String, event: String, ref: String, joinRef: String?, payload: [String: Any]) -> String {
        var message: [String: Any] = ["topic": topic, "event": event, "payload": payload, "ref": ref]
        if let joinRef { message["join_ref"] = joinRef }
        return String(decoding: (try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    }

    /// When the last message came, shared by the reader and the heartbeat.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var last = Date()
        func touch() { lock.withLock { last = Date() } }
        var since: TimeInterval { lock.withLock { Date().timeIntervalSince(last) } }
    }
}

/// A WebSocket as the poke uses it. `URLSessionRealtimeTransport` is the real one; tests script it.
public protocol RealtimeSocket: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    func close()
}

public protocol RealtimeTransport: Sendable {
    func connect(_ url: URL) -> RealtimeSocket
}

public struct URLSessionRealtimeTransport: RealtimeTransport {
    let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }

    public func connect(_ url: URL) -> RealtimeSocket {
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = 1 << 20
        task.resume()
        return Socket(task: task)
    }

    struct Socket: RealtimeSocket {
        let task: URLSessionWebSocketTask
        func send(_ text: String) async throws { try await task.send(.string(text)) }
        func receive() async throws -> String {
            switch try await task.receive() {
            case .string(let text): return text
            case .data(let data): return String(decoding: data, as: UTF8.self)
            @unknown default: return ""
            }
        }
        func close() { task.cancel(with: .normalClosure, reason: nil) }
    }
}
