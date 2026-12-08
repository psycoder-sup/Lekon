import Foundation
import LekonAccount
import LekonSync

/// A refusal from `sync_push` or `sync_pull` (supabase/README.md, "The protocol in brief"). The server returns it as a body
/// `{"error": {"code": ..., ...}}` with an HTTP status, so it arrives as an answer, not a failure of the call. `index`, `table` and `id` name the
/// change at fault when one change caused it.
public struct SyncRefusal: Error, Equatable, Sendable {
    public var code: String
    public var status: Int
    public var index: Int?
    public var table: String?
    public var id: String?
    public var field: String?
    public var group: String?
    public var reason: String?
    public var limit: Int?
    /// Seconds to wait, for `busy` and `rate_limited`.
    public var retryAfter: Double?
    public var serverTime: Date?
    /// `duplicate_label`: the contexts that would share a label.
    public var rows: [SyncKey] = []

    public init(code: String, status: Int, index: Int? = nil, table: String? = nil, id: String? = nil, field: String? = nil, group: String? = nil,
                reason: String? = nil, limit: Int? = nil, retryAfter: Double? = nil, serverTime: Date? = nil, rows: [SyncKey] = []) {
        self.code = code; self.status = status; self.index = index; self.table = table; self.id = id; self.field = field; self.group = group
        self.reason = reason; self.limit = limit; self.retryAfter = retryAfter; self.serverTime = serverTime; self.rows = rows
    }

    /// Every code the server sends, so the loop can react to each one; an unknown code is handled as a server error.
    public enum Code: String, Sendable {
        case notSignedIn = "not_signed_in", notEntitled = "not_entitled", invalidInput = "invalid_input", fieldTooLong = "field_too_long"
        case clockSkew = "clock_skew", duplicateLabel = "duplicate_label", tooLarge = "too_large", tooManyChanges = "too_many_changes"
        case tooManyContexts = "too_many_contexts", rateLimited = "rate_limited", busy, databaseFull = "database_full"
    }
    public var known: Code? { Code(rawValue: code) }
}

/// A call that got no answer from the sync server.
public enum SyncTransportError: Error, Equatable, Sendable {
    /// No network, or the server could not be reached.
    case offline(String)
    /// The hosted project is paused after a week without use (sync.md §6): "Sync server is asleep".
    case asleep
    /// The session ended (its refresh token was refused, and `AccountSession` removed it); the account is signed out on this Mac.
    case sessionEnded
    /// The server refused the access token although a fresh one was just obtained. The session is kept: a server or clock problem, retried
    /// with backoff. Only a refused refresh token ends a session (sync.md §3, phase 4 item 2).
    case tokenRefused
    case notSignedIn
    /// Any other answer Lekon cannot use: a 5xx, a gateway error, a body it cannot read.
    case server(status: Int, message: String)
}

public struct PushAnswer: Equatable, Sendable {
    public var accepted: Int
    public var lastSeq: Int64
    public var serverTime: Date
    public init(accepted: Int, lastSeq: Int64, serverTime: Date) { self.accepted = accepted; self.lastSeq = lastSeq; self.serverTime = serverTime }
}

public struct PullAnswer: Equatable, Sendable {
    public var rows: [PulledRow]
    public var hasMore: Bool
    public var cursor: Int64
    public var lastSeq: Int64
    public var serverTime: Date
    /// The cursor is older than the tombstone purge, or past the account's last change: pull again from 0.
    public var resyncRequired: Bool
    public init(rows: [PulledRow], hasMore: Bool, cursor: Int64, lastSeq: Int64, serverTime: Date, resyncRequired: Bool = false) {
        self.rows = rows; self.hasMore = hasMore; self.cursor = cursor; self.lastSeq = lastSeq; self.serverTime = serverTime; self.resyncRequired = resyncRequired
    }
}

/// One row of the account's `devices` table (sync.md §5, "Suggestions on one Mac"): not part of the sync protocol, read and written directly.
public struct DeviceRecord: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var suggestionsOn: Bool
    /// Epoch seconds.
    public var lastSeenAt: Double?
    public init(id: String, name: String, suggestionsOn: Bool, lastSeenAt: Double?) {
        self.id = id; self.name = name; self.suggestionsOn = suggestionsOn; self.lastSeenAt = lastSeenAt
    }
    enum CodingKeys: String, CodingKey { case id, name, suggestionsOn = "suggestions_on", lastSeenAt = "last_seen_at" }
}

/// The account's plan, read only to explain a `not_entitled` refusal (sync.md §9): the server enforces it either way.
public struct Entitlement: Codable, Equatable, Sendable {
    public var plan: String
    public var source: String
    enum CodingKeys: String, CodingKey { case plan, source }
    public init(plan: String, source: String) { self.plan = plan; self.source = source }
}

/// The sync server as the loop sees it. `SupabaseSyncService` is the real one; tests answer in memory.
public protocol SyncService: Sendable {
    /// Sends one call's changes. `body` is the JSON array of wire rows exactly as it goes out, so its size is the size the server counts.
    /// Throws `SyncRefusal` for a refusal and `SyncTransportError` when there is no usable answer.
    func push(_ body: Data) async throws -> PushAnswer
    func pull(after cursor: Int64, maxRows: Int) async throws -> PullAnswer
    func devices() async throws -> [DeviceRecord]
    /// Updates this device's row, or adds it when the account does not have it yet.
    func save(device: DeviceRecord) async throws
    func setSuggestions(device id: String, on: Bool) async throws
    func deleteDevice(_ id: String) async throws
    func entitlement() async throws -> Entitlement?
}

/// `sync_push`, `sync_pull` and the `devices` and `entitlements` tables over PostgREST, with the signed-in user's access token.
/// The same plain HTTP the iPhone and Windows apps will make.
public struct SupabaseSyncService: SyncService {
    let configuration: AccountConfiguration
    let session: AccountSession
    let http: URLSession
    /// Asked before every HTTP attempt, a token refresh and a second try included; throwing ends the call there. The app's sync switch closes it.
    let admit: @Sendable () throws -> Void

    public init(configuration: AccountConfiguration, session: AccountSession, http: URLSession = .shared, admit: @escaping @Sendable () throws -> Void = {}) {
        self.configuration = configuration; self.session = session; self.http = http; self.admit = admit
    }

    public func push(_ body: Data) async throws -> PushAnswer {
        let object = try await call("rpc/sync_push", body: body)
        return PushAnswer(accepted: object["accepted"] as? Int ?? 0, lastSeq: Self.int64(object["last_seq"]) ?? 0, serverTime: Self.time(object) ?? Date())
    }

    public func pull(after cursor: Int64, maxRows: Int) async throws -> PullAnswer {
        let data = try await send("rpc/sync_pull", body: try JSONSerialization.data(withJSONObject: ["after_seq": cursor, "max_rows": maxRows]))
        struct Wire: Decodable {
            var rows: [PulledRow]?
            var has_more: Bool?
            var cursor: Int64?
            var last_seq: Int64?
            var server_time_ms: Double?
            var resync_required: Bool?
        }
        guard let wire = try? JSONDecoder().decode(Wire.self, from: data), let time = wire.server_time_ms else {
            throw SyncTransportError.server(status: 200, message: "The sync server sent a pull Lekon could not read.")
        }
        return PullAnswer(rows: wire.rows ?? [], hasMore: wire.has_more ?? false, cursor: wire.cursor ?? cursor, lastSeq: wire.last_seq ?? 0,
                          serverTime: Date(timeIntervalSince1970: time / 1000), resyncRequired: wire.resync_required ?? false)
    }

    public func devices() async throws -> [DeviceRecord] {
        let data = try await send("devices", query: [URLQueryItem(name: "select", value: "id,name,suggestions_on,last_seen_at")], method: "GET", body: nil)
        guard let rows = try? JSONDecoder().decode([DeviceRecord].self, from: data) else { throw SyncTransportError.server(status: 200, message: "The sync server sent a device list Lekon could not read.") }
        return rows
    }

    public func save(device: DeviceRecord) async throws {
        // An upsert would set `id` on conflict, which the API roles may not update, so this updates first and adds the row only when it is missing.
        var patch: [String: Any] = ["name": device.name, "suggestions_on": device.suggestionsOn, "updated_at": ISO8601DateFormatter().string(from: Date())]
        patch["last_seen_at"] = device.lastSeenAt ?? NSNull()
        let updated = try await send("devices", query: [URLQueryItem(name: "id", value: "eq.\(device.id)")], method: "PATCH",
                                     body: try JSONSerialization.data(withJSONObject: patch), prefer: "return=representation")
        if let rows = try? JSONSerialization.jsonObject(with: updated) as? [Any], !rows.isEmpty { return }
        _ = try await send("devices", method: "POST", body: try JSONEncoder().encode(device), prefer: "return=minimal")
    }

    public func setSuggestions(device id: String, on: Bool) async throws {
        _ = try await send("devices", query: [URLQueryItem(name: "id", value: "eq.\(id)")], method: "PATCH",
                           body: try JSONSerialization.data(withJSONObject: ["suggestions_on": on]), prefer: "return=minimal")
    }

    public func deleteDevice(_ id: String) async throws {
        _ = try await send("devices", query: [URLQueryItem(name: "id", value: "eq.\(id)")], method: "DELETE", body: nil, prefer: "return=minimal")
    }

    public func entitlement() async throws -> Entitlement? {
        let data = try await send("entitlements", query: [URLQueryItem(name: "select", value: "plan,source")], method: "GET", body: nil)
        return (try? JSONDecoder().decode([Entitlement].self, from: data))?.first
    }

    // MARK: HTTP

    private func call(_ path: String, body: Data) async throws -> [String: Any] {
        let data = try await send(path, body: body)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SyncTransportError.server(status: 200, message: "The sync server sent an answer Lekon could not read.")
        }
        return object
    }

    /// One request with the current access token. A 401 although this Mac's clock says the token is good refreshes the session once and tries again.
    private func send(_ path: String, query: [URLQueryItem] = [], method: String = "POST", body: Data?, prefer: String? = nil) async throws -> Data {
        var rejected: String?
        for _ in 0..<2 {
            try admit()
            let token: String
            do { token = try await session.validSession(rejecting: rejected).accessToken } catch let error as AccountError {
                switch error {
                case .sessionEnded: throw SyncTransportError.sessionEnded
                case .notSignedIn, .notConfigured: throw SyncTransportError.notSignedIn
                case .network(let detail): throw SyncTransportError.offline(detail)
                case .rateLimited: throw SyncRefusal(code: SyncRefusal.Code.rateLimited.rawValue, status: 429, retryAfter: 60)
                default: throw SyncTransportError.server(status: 0, message: error.message)
                }
            }
            var components = URLComponents(url: configuration.projectURL.appendingPathComponent("rest/v1/\(path)"), resolvingAgainstBaseURL: false)!
            if !query.isEmpty { components.queryItems = query }
            var request = URLRequest(url: components.url!, timeoutInterval: 30)
            request.httpMethod = method
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(configuration.publishableKey, forHTTPHeaderField: "apikey")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let prefer { request.setValue(prefer, forHTTPHeaderField: "Prefer") }
            request.httpBody = body
            request.httpShouldHandleCookies = false
            try admit()
            let data: Data, response: URLResponse
            do { (data, response) = try await http.data(for: request) } catch let error as URLError {
                throw SyncTransportError.offline(error.localizedDescription)
            }
            guard let status = (response as? HTTPURLResponse)?.statusCode else { throw SyncTransportError.offline("no HTTP response") }
            if let refusal = Self.refusal(status: status, body: data) {
                // PostgREST's own 401 for an expired or refused JWT, or sync_pull's and sync_push's `not_signed_in`.
                if refusal.status == 401 || refusal.known == .notSignedIn {
                    if rejected == nil { rejected = token; continue }
                    throw SyncTransportError.tokenRefused
                }
                throw refusal
            }
            if (200..<300).contains(status) { return data }
            // Supabase answers 540 for a project paused after a week without use.
            if status == 540 { throw SyncTransportError.asleep }
            if status == 401 {
                if rejected == nil { rejected = token; continue }
                throw SyncTransportError.tokenRefused
            }
            let message = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["message"] as? String ?? ""
            throw SyncTransportError.server(status: status, message: message)
        }
        throw SyncTransportError.tokenRefused
    }

    /// A `{"error": {"code": ...}}` body; PostgREST's own errors (`{"code": "PGRST…"}`) are not refusals, except its 401 for the token.
    static func refusal(status: Int, body: Data) -> SyncRefusal? {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        guard let error = object?["error"] as? [String: Any], let code = error["code"] as? String else {
            if status == 401 { return SyncRefusal(code: SyncRefusal.Code.notSignedIn.rawValue, status: 401) }
            return nil
        }
        let rows = (error["rows"] as? [[String: Any]] ?? []).compactMap { row -> SyncKey? in
            guard let table = row["table"] as? String, let id = row["id"] as? String else { return nil }
            return SyncKey(table, id)
        }
        return SyncRefusal(code: code, status: status, index: error["index"] as? Int, table: error["table"] as? String, id: error["id"] as? String,
                           field: error["field"] as? String, group: error["group"] as? String, reason: error["reason"] as? String,
                           limit: error["limit"] as? Int, retryAfter: (error["retry_after"] as? NSNumber)?.doubleValue,
                           serverTime: time(error), rows: rows)
    }

    static func time(_ object: [String: Any]) -> Date? {
        (object["server_time_ms"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
    }

    static func int64(_ value: Any?) -> Int64? { (value as? NSNumber)?.int64Value }
}
