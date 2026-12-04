import Foundation
import GRDB
import LekonCore
import LekonSync

/// What sync is doing, for Settings → Account (docs/design/sync.md §10, phase 5).
public struct SyncStatus: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Signed in and set up; no pass has finished since launch.
        case starting
        case syncing
        case upToDate
        /// No network, or the server could not be reached. Changes wait on this Mac.
        case offline
        /// The hosted project is paused (sync.md §6).
        case serverAsleep
        /// Busy, rate limited, or a server error; the next try is at `until`.
        case waiting(until: Date, reason: Wait)
        /// The account may not write: pushes stop, pulls keep working (owner's decision B2). `betaEnded` picks the wording of sync.md §9.
        case notEntitled(betaEnded: Bool)
        /// The server is past its 450 MB block (sync.md §7) and takes no change that adds data. Pulls keep working.
        case databaseFull
        /// This Mac's clock is more than five minutes off the server's: its changes wait until the clock is right. `offset` is how far ahead (+)
        /// or behind (−) it is, in seconds, when known.
        case clockSkew(offset: TimeInterval?)
        /// Applying the account's changes failed, and failed again after fetching them all afresh. Lasting until Sync Now; never retried silently.
        case stuck(String)
        /// The session ended on the server; the account is signed out on this Mac.
        case signedOut
    }
    /// `localChanges`: this Mac's own writes kept landing while a pull was applied (`SyncReplica.ApplyBusy`); a short retry, never a growing backoff.
    public enum Wait: Equatable, Sendable { case busy, rateLimited, localChanges, serverError(String) }

    public var phase: Phase
    public var lastSynced: Date?
    /// Rows changed on this Mac that the account does not have yet.
    public var pending: Int
    /// Changes sync keeps on this Mac, and why.
    public var held: [HeldChange]
    /// How far this Mac's clock is from the server's, in seconds (positive: ahead), from the last answer.
    public var clockOffset: TimeInterval?

    public init(phase: Phase = .starting, lastSynced: Date? = nil, pending: Int = 0, held: [HeldChange] = [], clockOffset: TimeInterval? = nil) {
        self.phase = phase; self.lastSynced = lastSynced; self.pending = pending; self.held = held; self.clockOffset = clockOffset
    }
}

/// A change sync keeps on this Mac instead of sending it, with a sentence the user can act on.
public struct HeldChange: Equatable, Sendable, Identifiable {
    public var key: SyncKey
    public var title: String
    public var reason: String
    public var id: String { key.description }
    public init(key: SyncKey, title: String, reason: String) { self.key = key; self.title = title; self.reason = reason }
}

/// Fixed sentences of the sync states (sync.md §3, §6, §7, §9). Public-facing.
public enum SyncText {
    public static let tooManyContexts = "Sync can keep at most 1,000 active contexts. Archive the contexts you no longer use, and sync carries on."
    public static let betaEnded = "Sync is paused: the sync beta has ended. Your tasks on this Mac keep working, and your account's data stays readable."
    public static let subscriptionEnded = "Sync is paused: your subscription has ended. Your tasks on this Mac keep working, and your account's data stays readable."
    public static let databaseFull = "The sync server is full, so it takes no new data for now. Your changes wait on this Mac, and changes from your other devices still arrive."
    public static let asleep = "Sync server is asleep. Your tasks keep working on this Mac, and sync carries on when the server is back."
    public static let offline = "Offline. Your changes wait on this Mac and sync when the network is back."
    public static func clockWrong(offset: TimeInterval?) -> String {
        let base = "This Mac's clock is wrong"
        guard let offset, abs(offset) >= 60 else { return base + ". Set the date and time automatically in System Settings, and sync carries on." }
        let minutes = Int((abs(offset) / 60).rounded())
        return base + ": it is \(minutes) minute\(minutes == 1 ? "" : "s") \(offset > 0 ? "ahead of" : "behind") the sync server. Set the date and time automatically in System Settings, and sync carries on."
    }
}

/// One device's sync loop body (docs/design/sync.md §1 and §10, phase 5): push every unpushed change, then pull the account's changes, staged
/// until the last page, and apply them in one transaction. Runs off the main actor, one pass at a time. Local writes never wait for it beyond
/// SQLite's own short transactions: it reads and writes the store only through `SyncReplica`.
///
/// - Pushes are split by encoded bytes (4 MB) and counts (500 changes besides active contexts, all dirty active contexts in one call), archived and
///   deleted contexts first. A refusal that names one change holds back just that row, and the rows that need it, and sends the rest.
/// - `busy` (another call of the account) is retried at once a few times after its `retry_after` plus random jitter, because an account's devices
///   tend to sync at the same moment. `rate_limited` waits its `retry_after`.
/// - A push that failed for a passing reason (busy, offline) skips the pull, because applying before pushing can cost a reference (`SyncApply`, rule 2).
///   A push refused for good (not entitled, database full, clock skew) still pulls (owner's decision B2).
/// - An apply that fails clears the staged pull and pulls the whole account again; if that fails too, the state is a lasting error.
public actor SyncEngine {
    public struct Options: Sendable {
        public var pullPage = 500
        /// Tries for a call refused as `busy` before the pass gives up and waits.
        public var busyAttempts = 4
        /// Push rounds in one pass (one round per held row found, and one more for changes made meanwhile).
        public var pushRounds = 40
        public init() {}
    }

    /// What a pass did.
    public struct Report: Equatable, Sendable {
        public var status: SyncStatus
        /// Rows the pull changed here, so the windows reload when it is not zero.
        public var changed: Int
        /// When to try again, sooner or later than the normal schedule; nil for the normal schedule.
        public var retryAfter: TimeInterval?
    }

    let replica: SyncReplica
    let service: SyncService
    let options: Options
    let now: @Sendable () -> Date
    let sleep: @Sendable (TimeInterval) async throws -> Void
    let random: @Sendable () -> Double
    private var status = SyncStatus()
    private var holds: [SyncKey: (clocks: [String: String], reason: String)] = [:]
    private var limits = SyncBatches.Limits.server
    private var stuckMessage: String?
    private var failures = 0
    private var lastPurge: Date?
    private var betaEnded: Bool?
    /// Tests replace the apply to make it busy; nil applies through the replica.
    var applyOverride: (@Sendable (LastPush, Date?) throws -> SyncReplica.Applied)?

    func overrideApply(_ apply: (@Sendable (LastPush, Date?) throws -> SyncReplica.Applied)?) { applyOverride = apply }

    public init(replica: SyncReplica, service: SyncService, options: Options = Options(), now: @escaping @Sendable () -> Date = { Date() },
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000)) },
                random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }) {
        self.replica = replica; self.service = service; self.options = options; self.now = now; self.sleep = sleep; self.random = random
    }

    public var currentStatus: SyncStatus { status }

    /// Whether the last pass found the account lapsed. A lapsed device stops polling (sync.md §9) and syncs only when the user asks.
    public var isLapsed: Bool { if case .notEntitled = status.phase { true } else { false } }

    private enum Stop: Error {
        case wait(TimeInterval, SyncStatus.Wait)
        case stuck(String)
    }

    private var inFlight: Task<Report, Never>?

    /// One pass. `manual` is Sync Now: it also retries after a lasting apply error. Passes never overlap: a call made while one runs waits for it,
    /// then runs its own.
    public func sync(manual: Bool = false) async -> Report {
        // A finished pass is cleared by whichever waiter sees it first, so no waiter spins on it.
        while let running = inFlight {
            _ = await running.value
            if inFlight == running { inFlight = nil }
        }
        let task = Task { await self.pass(manual: manual) }
        inFlight = task
        let report = await task.value
        if inFlight == task { inFlight = nil }
        return report
    }

    private func pass(manual: Bool) async -> Report {
        if let stuckMessage, !manual { return finish(.stuck(stuckMessage), changed: 0) }
        if manual { stuckMessage = nil }
        status.phase = .syncing
        var skewed = false
        do {
            var lastPush = try await pushAll()
            var changed = 0
            if lastPush == .refusedClockSkew { skewed = true }
            let pulled = try await pullAndApply(lastPush: lastPush)
            changed += pulled.changed
            skewed = skewed || pulled.skewed
            // The apply settled the duplicate labels; their outcome goes up now.
            if lastPush == .refusedConflict {
                lastPush = try await pushAll()
                if lastPush == .refusedConflict { throw Stop.wait(30, .serverError("Two contexts on your devices share a label, and the sync server refused them again.")) }
            }
            if lastPurge.map({ now().timeIntervalSince($0) > 24 * 60 * 60 }) ?? true {
                _ = try? replica.purgeTombstones()
                lastPurge = now()
            }
            failures = 0
            // A smaller limit a refusal forced lasts for the pass; the next one starts from the server's own again.
            limits = .server
            let phase: SyncStatus.Phase
            switch lastPush {
            case .refusedNotEntitled: phase = .notEntitled(betaEnded: await isBetaEnded())
            case .refusedDatabaseFull: phase = .databaseFull
            case .refusedClockSkew: phase = .clockSkew(offset: status.clockOffset)
            default: phase = skewed ? .clockSkew(offset: status.clockOffset) : .upToDate
            }
            if phase == .upToDate || lastPush != .accepted { status.lastSynced = now() }
            return finish(phase, changed: changed, retryAfter: skewed || lastPush == .refusedClockSkew ? backoff() : nil)
        } catch Stop.wait(let after, let reason) {
            return finish(.waiting(until: now().addingTimeInterval(after), reason: reason), changed: 0, retryAfter: after)
        } catch Stop.stuck(let message) {
            stuckMessage = message
            return finish(.stuck(message), changed: 0)
        } catch let error as SyncTransportError {
            switch error {
            case .offline: return finish(.offline, changed: 0, retryAfter: backoff())
            case .asleep: return finish(.serverAsleep, changed: 0, retryAfter: max(backoff(), 15 * 60))
            case .sessionEnded, .notSignedIn: return finish(.signedOut, changed: 0)
            case .tokenRefused:
                let after = max(backoff(), 60)
                return finish(.waiting(until: now().addingTimeInterval(after), reason: .serverError("The sync server did not accept this Mac's sign-in.")), changed: 0, retryAfter: after)
            case .server(let code, let message):
                let after = backoff()
                return finish(.waiting(until: now().addingTimeInterval(after), reason: .serverError(message.isEmpty ? "The sync server answered with an error (\(code))." : message)), changed: 0, retryAfter: after)
            }
        } catch is SyncReplica.ApplyBusy {
            // The pushes went up; only the apply waits, because local writes kept coming (an agent or quick capture busy on this Mac). That is
            // no failure of the server, so it does not grow the backoff: under continuous local edits the pull would otherwise wait up to 15 min.
            let after = 5 * (1 + random())
            return finish(.waiting(until: now().addingTimeInterval(after), reason: .localChanges), changed: 0, retryAfter: after)
        } catch let refusal as SyncRefusal where refusal.known == .rateLimited || refusal.known == .busy {
            // From the pull (or a refresh the auth server rate limited): wait what the server asked, plus jitter, like a push.
            let after = refusal.known == .busy ? (refusal.retryAfter ?? 1) * (1 + 4 * random()) + 5 : (refusal.retryAfter ?? 60) + random() * 5
            return finish(.waiting(until: now().addingTimeInterval(after), reason: refusal.known == .busy ? .busy : .rateLimited), changed: 0, retryAfter: after)
        } catch let refusal as SyncRefusal {
            let after = backoff()
            return finish(.waiting(until: now().addingTimeInterval(after), reason: .serverError("The sync server refused the call (\(refusal.code)).")), changed: 0, retryAfter: after)
        } catch {
            // The store itself failed (for example another process held its write lock for longer than SQLite waits): try again later.
            let after = backoff()
            return finish(.waiting(until: now().addingTimeInterval(after), reason: .serverError(error.localizedDescription)), changed: 0, retryAfter: after)
        }
    }

    private func finish(_ phase: SyncStatus.Phase, changed: Int, retryAfter: TimeInterval? = nil) -> Report {
        status.phase = phase
        status.pending = (try? replica.pendingCount()) ?? status.pending
        return Report(status: status, changed: changed, retryAfter: retryAfter)
    }

    /// Exponential backoff with jitter for passing failures: 15 s, 30 s, 1 min … up to 15 min.
    private func backoff() -> TimeInterval {
        failures += 1
        let base = min(15 * 60, 15 * pow(2, Double(min(failures - 1, 10))))
        return base * (0.75 + 0.5 * random())
    }

    private func note(_ serverTime: Date?) {
        guard let serverTime else { return }
        let offset = now().timeIntervalSince(serverTime)
        status.clockOffset = abs(offset) > SyncValidation.maximumSkew ? offset : nil
    }

    private func isBetaEnded() async -> Bool {
        if let betaEnded { return betaEnded }
        let ended = ((try? await service.entitlement())??.source ?? "beta") == "beta"
        betaEnded = ended
        return ended
    }

    // MARK: Push

    private func pushAll() async throws -> LastPush {
        var restamped = false
        for _ in 0..<options.pushRounds {
            let outgoing = try replica.outgoing()
            let send = try plan(outgoing)
            if send.isEmpty { return .accepted }
            let calls = try SyncBatches.calls(send.map { SyncBatches.Item(row: $0.row, activeContext: $0.isActiveContext) }, limits: limits)
            var restart = false
            for call in calls {
                do {
                    let answer = try await retryingBusy { try await self.service.push(call.body) }
                    note(answer.serverTime)
                    try replica.acknowledge(call.rows)
                } catch let refusal as SyncRefusal {
                    note(refusal.serverTime)
                    let row = refusal.index.flatMap { call.rows.indices.contains($0) ? call.rows[$0] : nil }
                    switch refusal.known {
                    case .invalidInput?, .fieldTooLong?:
                        guard let row else { throw Stop.wait(backoff(), .serverError("The sync server refused a change: \(refusal.reason ?? refusal.code).")) }
                        hold(row, reason: Self.reason(refusal))
                    case .clockSkew?:
                        // This Mac's clock agrees with the server's, so the clock that runs ahead was stamped while it did not: stamp afresh, once.
                        if !restamped, abs(now().timeIntervalSince(refusal.serverTime ?? now())) <= SyncValidation.maximumSkew, try replica.restampClocksAhead() > 0 {
                            restamped = true
                        } else {
                            if status.clockOffset == nil, let server = refusal.serverTime { status.clockOffset = now().timeIntervalSince(server) }
                            return .refusedClockSkew
                        }
                    case .duplicateLabel?: return .refusedConflict
                    case .notEntitled?: return .refusedNotEntitled
                    case .databaseFull?: return .refusedDatabaseFull
                    case .tooManyContexts?:
                        for active in send where active.isActiveContext { hold(active.row, reason: SyncText.tooManyContexts) }
                    case .tooManyChanges?, .tooLarge?:
                        // The batches already keep to the server's limits; a smaller gateway limit, or a different count, splits further.
                        if call.rows.count == 1 {
                            hold(call.rows[0], reason: "It is too large for the sync server to take.")
                        } else if refusal.known == .tooLarge {
                            limits.bytes = max(1, call.body.count / 2)
                        } else {
                            limits.changes = max(1, min(limits.changes, call.rows.count) / 2)
                        }
                    case .rateLimited?: throw Stop.wait((refusal.retryAfter ?? 60) + random() * 5, .rateLimited)
                    case .busy?: throw Stop.wait((refusal.retryAfter ?? 1) * (1 + 4 * random()) + 5, .busy)
                    case .notSignedIn?: throw SyncTransportError.tokenRefused
                    case nil: throw Stop.wait(backoff(), .serverError("The sync server refused the call (\(refusal.code))."))
                    }
                    restart = true
                }
                if restart { break }
            }
        }
        return .accepted
    }

    /// The rows to send now: everything unpushed except the rows held back (and dropped from the holds once their row changed), the rows that
    /// break the input rules, and the rows that need a held row the server has never seen. Fills `status.held`.
    private func plan(_ outgoing: [SyncReplica.Outgoing]) throws -> [SyncReplica.Outgoing] {
        let byKey = Dictionary(outgoing.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        holds = holds.filter { key, hold in byKey[key].map { $0.row.clocks == hold.clocks } ?? false }
        var reasons: [SyncKey: String] = holds.mapValues(\.reason)
        for item in outgoing { if let problem = item.problem { reasons[item.key] = "Lekon cannot send it: \(problem.reason)." } }
        let active = outgoing.filter { $0.isActiveContext && reasons[$0.key] == nil }
        if active.count > limits.activeContexts { for item in active { reasons[item.key] = SyncText.tooManyContexts } }
        // A held row the server has never seen cannot be referred to: other devices would refuse the pull that brings the reference.
        var missing = Set(reasons.keys.filter { byKey[$0]?.isKnownToServer != true })
        var changed = true
        while changed {
            changed = false
            for item in outgoing where reasons[item.key] == nil && item.row.isLive {
                guard let parent = Self.references(item.row).first(where: missing.contains) else { continue }
                let name = (try? replica.describe(parent)) ?? nil
                reasons[item.key] = "It needs \(name.map { $0.prefix(1).lowercased() + $0.dropFirst() } ?? "a change") that is held back too."
                if !item.isKnownToServer { missing.insert(item.key) }
                changed = true
            }
        }
        status.held = try outgoing.filter { reasons[$0.key] != nil }.map { item in
            HeldChange(key: item.key, title: try replica.describe(item.key) ?? item.key.description, reason: reasons[item.key]!)
        }
        return outgoing.filter { reasons[$0.key] == nil }
    }

    private func hold(_ row: SyncRow, reason: String) {
        holds[row.key] = (row.clocks, reason)
    }

    /// The rows a live wire row points to.
    static func references(_ row: SyncRow) -> [SyncKey] {
        let parts = row.key.parts
        switch row.table {
        case "tasks": return [row.text("project_id").map { SyncKey("projects", $0) }, row.text("merged_into").map { SyncKey("tasks", $0) }].compactMap { $0 }
        case "task_contexts": return parts.count == 2 ? [SyncKey("tasks", parts[0]), SyncKey("contexts", parts[1])] : []
        case "commitments": return parts.isEmpty ? [] : [SyncKey("tasks", parts[0])]
        default: return []
        }
    }

    static func reason(_ refusal: SyncRefusal) -> String {
        if refusal.known == .fieldTooLong {
            let field = (refusal.field ?? "text").replacingOccurrences(of: "_", with: " ")
            return "Its \(field) is longer than sync allows\(refusal.limit.map { " (\($0) characters)" } ?? ""). Shorten it, and sync sends it."
        }
        return "The sync server refused it: \(refusal.reason ?? refusal.code)."
    }

    /// Calls the server, and when it answers `busy` waits its `retry_after` stretched by random jitter and calls again, a few times.
    private func retryingBusy<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do { return try await body() } catch let refusal as SyncRefusal where refusal.known == .busy && attempt < options.busyAttempts {
                attempt += 1
                try await sleep((refusal.retryAfter ?? 1) * (1 + 2 * random()))
            }
        }
    }

    // MARK: Pull

    private func pullAndApply(lastPush: LastPush) async throws -> (changed: Int, skewed: Bool) {
        var recovering = false
        var resynced = false
        while true {
            var serverTime: Date?
            do {
                var cursor = try replica.pullCursor()
                while true {
                    let after = cursor, page = options.pullPage
                    let answer = try await retryingBusy { try await self.service.pull(after: after, maxRows: page) }
                    note(answer.serverTime)
                    serverTime = answer.serverTime
                    if answer.resyncRequired {
                        guard !resynced else { throw Stop.stuck("The sync server asked for a full sync twice in a row.") }
                        resynced = true
                        try replica.resetPull()
                        cursor = 0
                        continue
                    }
                    do { try replica.stage(answer.rows, clockBound: answer.serverTime) } catch let error as SyncInputError where error.reason.contains("ahead") {
                        // Only possible when the server's own time moved back; it passes, so wait rather than call it broken.
                        return (0, true)
                    }
                    cursor = answer.rows.last?.serverSeq ?? answer.cursor
                    if !answer.hasMore { break }
                }
                let applied = try applyOverride?(lastPush, serverTime) ?? replica.applyStaged(lastPush: lastPush, clockBound: serverTime)
                return (applied.changed, false)
            } catch SyncApplyError.pushFirst {
                // Only after a clock-skew refusal: the staged pull waits until this Mac's changes can go up first.
                return (0, true)
            } catch let error where Self.isApplyFailure(error) {
                guard !recovering else {
                    throw Stop.stuck("Lekon could not apply the changes from your account, even after fetching them all again (\(error.localizedDescription)). Your tasks on this Mac are unchanged and keep working. Choose Sync Now to try again.")
                }
                recovering = true
                try replica.resetPull()
            }
        }
    }

    /// The pulled data, or applying it, is at fault, not the network or a lock: worth one fresh pull from 0.
    static func isApplyFailure(_ error: Error) -> Bool {
        switch error {
        case is SyncApplyError, is SyncInputError, is DecodingError: return true
        case let error as DatabaseError: return ![.SQLITE_BUSY, .SQLITE_LOCKED, .SQLITE_FULL, .SQLITE_IOERR].contains(error.resultCode)
        default: return error is LekonError
        }
    }
}
