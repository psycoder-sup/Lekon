import Foundation
import AppKit
import SystemConfiguration
import LekonAccount
import LekonCore
import LekonSync
import LekonSyncEngine

/// The sync loop in the app (docs/design/sync.md, phases 5 and 6). Starts once an account is signed in and the file belongs to it, after first
/// sign-in has asked what it must (§5); stops at sign-out. Each pass runs in `SyncEngine`, off the main actor. Passes run at launch, on a Realtime
/// poke (another device of the account pushed), on a timer as the fallback (every `realtimePollInterval` while the poke is subscribed, every
/// `pollInterval` while it is not), shortly after a local change from any process (the MCP helper included), on wake, and on Sync Now. A lapsed
/// account stops the poke and polling and syncs only when asked (§9); a lasting apply error waits for Sync Now. Nothing here runs while the build
/// is unconfigured, nobody is signed in, or sync is turned off in Settings (`UserDefaults.syncEnabled`).
@MainActor
final class SyncController: ObservableObject {
    /// First sign-in's questions (§5), shown in Settings → Account.
    enum Setup: Equatable {
        case none
        /// Checking the account before anything changes.
        case checking
        /// Both this Mac and the account have tasks: merge (default) or use the account's.
        case askMerge
        /// The file belongs to another account: use this account's data, add these tasks to it (confirmed separately), or cancel.
        case otherAccount
        case confirmAdd
        /// Backing up and joining the account.
        case working
        /// The account could not be checked; try again.
        case failed(String)
    }

    @Published private(set) var status: SyncStatus?
    @Published private(set) var setup: Setup = .none
    /// A sentence about Suggestions moving to or from this Mac (§5).
    @Published var suggestionsNote: String?
    /// The first sign-in backup, once written.
    @Published private(set) var backup: URL?

    private let configuration: AccountConfiguration?
    private let session: AccountSession
    private let replica: @MainActor () throws -> SyncReplica
    /// The third argument is asked before every HTTP attempt (`SupabaseSyncService.admit`), so a closed gate also stops refreshes and second tries.
    private let makeService: (AccountConfiguration, AccountSession, @escaping @Sendable () throws -> Void) -> SyncService
    private let pollInterval: TimeInterval
    private let realtimePollInterval: TimeInterval
    private let makePoke: PokeFactory?
    /// Random delay before a poked pass, in seconds. An account's devices are poked by the same change at the same moment, and the server answers
    /// `busy` to an account's concurrent calls, so each device waits a different moment.
    private let pokeJitter: ClosedRange<TimeInterval>
    private var pokeSource: PokeSource?
    private(set) var realtimeSubscribed = false
    private var pokeDelay: Task<Void, Never>?
    /// The poke's start, so a stop waits for it: otherwise a stop right after a start could run first and leave the poke running.
    private var pokeStart: Task<Void, Never>?
    /// Counts poke sources; callbacks of an older one (stopped, or replaced after a sign-in) are dropped.
    private var pokeGeneration = 0
    private var engine: SyncEngine?
    private var service: GatedSyncService?
    private var user: AccountUser?
    private var loop: Task<Void, Never>?
    private var watcher: Task<Void, Never>?
    private var wake: CheckedContinuation<Void, Never>?
    /// A poke that came while a pass ran: the loop goes round again at once.
    private var pendingPoke = false
    private var manualRequested = false
    private var notBefore: Date?
    private var lastPending = 0
    private var lastDeviceCheck: Date?
    /// Closed when sync is turned off or the account goes: the old service's calls fail at once, and a first sign-in that started before drops
    /// its answer instead of acting on it, since a newer one may already run (sync turned off and on again while the account was being checked).
    private let gate: SyncGate
    /// Sign-out or deletion is running: nothing may start a loop against the account until it is done.
    private var tearingDown = false
    /// First sign-in's adoption while it runs, so a newer first sign-in waits for it rather than adopting the file a second time.
    private var adopting: Task<URL?, Error>?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    let defaults: UserDefaults

    /// Called after a pull changed the store, so the windows reload.
    var didChangeStore: (@MainActor () -> Void)?
    /// Called when the session ended on the server, so Settings shows signed out.
    var didEndSession: (@MainActor () async -> Void)?
    /// This Mac's Suggestions switch: whether it is on, and how to turn it off when another Mac took it over.
    var suggestionsOn: @MainActor () -> Bool = { false }
    var turnOffSuggestions: @MainActor () -> Void = {}

    static let claimKey = "syncSuggestionsClaimPending"
    /// A device not seen for this long does not keep Suggestions to itself (§5).
    static let deviceHorizon: TimeInterval = 30 * 24 * 60 * 60

    /// Starts the Realtime poke for a signed-in account: `onState` and `onPoke` may be called from any thread.
    typealias PokeFactory = (AccountConfiguration, AccountSession, AccountUser,
                             _ onState: @escaping @Sendable (RealtimePoke.State) -> Void,
                             _ onPoke: @escaping @Sendable (RealtimePoke.Change) -> Void) -> PokeSource

    init(configuration: AccountConfiguration?, session: AccountSession, replica: @escaping @MainActor () throws -> SyncReplica,
         service: @escaping (AccountConfiguration, AccountSession, @escaping @Sendable () throws -> Void) -> SyncService = {
             SupabaseSyncService(configuration: $0, session: $1, admit: $2)
         },
         poke: PokeFactory? = nil,
         pollInterval: TimeInterval = SyncController.defaultPollInterval, realtimePollInterval: TimeInterval = SyncController.defaultRealtimePollInterval,
         pokeJitter: ClosedRange<TimeInterval> = 0.5...3, defaults: UserDefaults = InstanceScope.current.defaults) {
        self.configuration = configuration
        self.session = session
        self.replica = replica
        self.makeService = service
        self.makePoke = poke
        self.pollInterval = pollInterval
        self.realtimePollInterval = max(pollInterval, realtimePollInterval)
        self.pokeJitter = pokeJitter
        self.defaults = defaults
        self.gate = SyncGate(defaults: defaults)
    }

    /// The real poke: Realtime on the account's own `sync_heads` row, with the session's token.
    static let realtimePoke: PokeFactory = { configuration, session, user, onState, onPoke in
        RealtimePoke(configuration: configuration, userId: user.id, token: { try await session.validSession().accessToken }, onState: onState, onPoke: onPoke)
    }

    /// The fallback while Realtime is not subscribed: five minutes. A debug build may set `LEKON_SYNC_POLL_SECONDS` (at least 5) for development
    /// against the local stack, which sets both intervals.
    static var defaultPollInterval: TimeInterval { debugPollInterval ?? 5 * 60 }

    /// The fallback while Realtime pokes arrive: fifteen minutes (sync.md §6).
    static var defaultRealtimePollInterval: TimeInterval { debugPollInterval ?? 15 * 60 }

    private static var debugPollInterval: TimeInterval? {
        #if DEBUG
        if let text = ProcessInfo.processInfo.environment["LEKON_SYNC_POLL_SECONDS"], let seconds = TimeInterval(text), seconds >= 5 { return seconds }
        #endif
        return nil
    }

    var isRunning: Bool { loop != nil }

    /// Shows a state without running anything: for the offscreen screenshots and view tests only.
    func preview(status: SyncStatus?, setup: Setup = .none, note: String? = nil) {
        self.status = status
        self.setup = setup
        suggestionsNote = note
    }

    // MARK: Sign-in and first sign-in

    /// Signed in (at launch with a stored session, or just now): start syncing if the file belongs to this account, or ask first sign-in's question.
    /// Nothing changes on this Mac before the user answers, and nothing is sent before the account is checked.
    func signedIn(_ user: AccountUser) async {
        guard let configuration, defaults.syncEnabled, !tearingDown else { return }
        if self.user == user, isRunning || setup != .none { return }
        self.user = user
        let generation = gate.epoch
        let service = GatedSyncService(inner: makeService(configuration, session, gate.admitting(generation)), gate: gate, epoch: generation)
        self.service = service
        if let adopting { _ = await adopting.result }
        guard generation == gate.epoch else { return }
        let summary: SyncReplica.LocalSummary
        do { summary = try replica().localSummary() } catch {
            setup = .failed("Lekon could not read the tasks on this Mac: \(error.localizedDescription)")
            return
        }
        if summary.accountId == user.id { return start() }
        if summary.accountId != nil { setup = .otherAccount; return }
        guard summary.hasData else { return await join(.merge) }
        setup = .checking
        do {
            let peek = try await service.pull(after: 0, maxRows: 1)
            guard generation == gate.epoch else { return }
            if peek.rows.isEmpty { await join(.merge) } else { setup = .askMerge }
        } catch {
            guard generation == gate.epoch else { return }
            setup = .failed(Self.describe(error))
        }
    }

    /// Try the account check again after it failed.
    func retrySetup() async {
        guard let user else { return }
        setup = .none
        self.user = nil
        await signedIn(user)
    }

    /// First sign-in's answer: back up, join the account (merge or replace), then sync.
    func join(_ adoption: SyncReplica.Adoption) async {
        guard let user else { return }
        let generation = gate.epoch
        setup = .working
        do {
            let replica = try replica()
            let account = user.id
            let adopt = Task.detached { try replica.adopt(account: account, as: adoption) }
            adopting = adopt
            defer { if adopting == adopt { adopting = nil } }
            backup = try await adopt.value
            // Joined, but sync was turned off meanwhile: the next first sign-in finds the file in the account and starts the loop.
            guard generation == gate.epoch else { return }
            setup = .none
            if adoption == .replace { didChangeStore?() }
            start()
        } catch {
            guard generation == gate.epoch else { return }
            setup = .failed("Lekon could not set up sync on this Mac: \(error.localizedDescription) Nothing was changed.")
        }
    }

    func askToAdd() { setup = .confirmAdd }

    // MARK: The loop

    private func start() {
        guard loop == nil, defaults.syncEnabled, !tearingDown, let current = service, let replica = try? replica() else { return }
        // A stop closed the gate of the service made at sign-in; this loop's calls belong to the epoch it starts in.
        guard let configuration else { return }
        let epoch = gate.epoch
        let service = current.epoch == epoch ? current
            : GatedSyncService(inner: makeService(configuration, session, gate.admitting(epoch)), gate: gate, epoch: epoch)
        self.service = service
        setup = .none
        let engine = SyncEngine(replica: replica, service: service)
        self.engine = engine
        status = SyncStatus()
        lastPending = (try? replica.pendingCount()) ?? 0
        loop = Task { [weak self] in await self?.run(engine) }
        watchLocalChanges(replica)
        observeSystem()
        startPoke()
    }

    // MARK: Realtime poke (phase 6)

    private func startPoke() {
        guard pokeSource == nil, loop != nil, let configuration, let user, let makePoke else { return }
        pokeGeneration += 1
        let generation = pokeGeneration
        let source = makePoke(configuration, session, user, { [weak self] state in
            Task { @MainActor in
                guard let self, self.pokeGeneration == generation else { return }
                self.pokeState(state)
            }
        }, { [weak self] change in
            Task { @MainActor in
                guard let self, self.pokeGeneration == generation else { return }
                self.poked(change)
            }
        })
        pokeSource = source
        let previous = pokeStart
        pokeStart = Task {
            await previous?.value
            await source.start()
        }
    }

    private func stopPoke() async {
        pokeDelay?.cancel()
        pokeDelay = nil
        realtimeSubscribed = false
        guard let source = pokeSource else { return }
        pokeSource = nil
        pokeGeneration += 1
        // A start still in flight finishes first, so this stop is the last word.
        await pokeStart?.value
        await source.stop()
    }

    private func pokeState(_ state: RealtimePoke.State) {
        guard pokeSource != nil else { return }
        let was = realtimeSubscribed
        realtimeSubscribed = state == .subscribed
        // Changes made before the subscription are not delivered: catch up once on every (re)subscription.
        if realtimeSubscribed, !was { schedulePokedPass() }
    }

    /// Another device of this account pushed (or this one did: its own change is ignored once this Mac's cursor has passed it).
    private func poked(_ change: RealtimePoke.Change) {
        guard pokeSource != nil else { return }
        if let account = change.account, account != user?.id { return }
        if let seq = change.lastSeq, let cursor = try? replica().pullCursor(), seq <= cursor { return }
        schedulePokedPass()
    }

    private func schedulePokedPass() {
        guard pokeDelay == nil else { return }
        let delay = TimeInterval.random(in: pokeJitter)
        pokeDelay = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled, let self else { return }
            self.pokeDelay = nil
            self.poke()
        }
    }

    private func run(_ engine: SyncEngine) async {
        var first = true
        while !Task.isCancelled {
            let manual = manualRequested
            manualRequested = false
            let report = await engine.sync(manual: manual || first)
            first = false
            guard !Task.isCancelled else { return }
            let settled = await settle(report)
            status = settled.status
            lastPending = report.status.pending
            if report.changed > 0 { didChangeStore?() }
            if report.status.phase == .signedOut {
                // The engine says the session is over. Trust it only when the stored session agrees; otherwise this Mac is still signed in (for
                // example a sign-in replaced the session mid-pass): `settle` shows waiting, and the loop retries in a minute, never at once.
                if !settled.sessionOver {
                    notBefore = Date().addingTimeInterval(Self.disagreementRetry)
                    await waitForNextPass(delay: Self.disagreementRetry)
                    continue
                }
                // Not `stop()`, which waits for this very task.
                loop = nil
                watcher?.cancel()
                watcher = nil
                await stopPoke()
                self.engine = nil
                user = nil
                await didEndSession?()
                return
            }
            await checkDevices()
            let lapsed = await engine.isLapsed
            // A lapsed device stops Realtime (§9); it comes back with the next pass that is not refused.
            if lapsed { await stopPoke() } else { startPoke() }
            let stuck: Bool = if case .stuck = report.status.phase { true } else { false }
            let fallback = realtimeSubscribed ? realtimePollInterval : pollInterval
            let delay: TimeInterval? = stuck ? nil : (report.retryAfter ?? fallback)
            // A lapsed account's pushes are refused anyway: local edits do not start a pass, and pulls keep their schedule (§9).
            notBefore = lapsed ? Date().addingTimeInterval(delay ?? pollInterval) : report.retryAfter.map { Date().addingTimeInterval($0) }
            await waitForNextPass(delay: delay)
        }
    }

    /// Sleeps until `delay` passes (forever when nil), a local change, wake, or Sync Now.
    private func waitForNextPass(delay: TimeInterval?) async {
        let timer = delay.map { seconds in Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.poke(force: true)
        } }
        // No await between this check and the continuation: `stop()`, on the main actor too, either sees `wake` or finds the task cancelled.
        if !Task.isCancelled && !pendingPoke && !manualRequested { await withCheckedContinuation { wake = $0 } }
        pendingPoke = false
        timer?.cancel()
    }

    /// Wakes the loop. A poke from a local change or wake respects the backoff; Sync Now and the timer do not.
    private func poke(force: Bool = false) {
        if !force, let notBefore, Date() < notBefore { return }
        guard let wake else { pendingPoke = true; return }
        wake.resume()
        self.wake = nil
    }

    func syncNow() {
        manualRequested = true
        notBefore = nil
        if loop == nil, user != nil, setup == .none { start() }
        poke(force: true)
    }

    /// How long the loop waits when the engine says the session is over but the Keychain still holds one.
    static let disagreementRetry: TimeInterval = 60

    /// The status to show for a pass. The engine may say the session is over while the Keychain still holds one (a sign-in replaced it
    /// mid-pass): this Mac is still signed in, so it shows waiting, never "Signed out", not even for a moment. `sessionOver` is true only when
    /// the stored session is really gone.
    private func settle(_ report: SyncEngine.Report) async -> (status: SyncStatus, sessionOver: Bool) {
        var shown = report.status
        guard shown.phase == .signedOut else { return (shown, false) }
        if case .signedIn? = try? await session.state() {
            shown.phase = .waiting(until: Date().addingTimeInterval(Self.disagreementRetry),
                                   reason: .serverError("The sync server did not accept this Mac's sign-in."))
            return (shown, false)
        }
        return (shown, true)
    }

    /// One pass now, and its status, for the e2e bridge: waits until the pass has run.
    func syncNowAndWait() async -> SyncStatus? {
        guard let engine else { return status }
        manualRequested = false
        let epoch = gate.epoch
        let report = await engine.sync(manual: true)
        // Sync was turned off or the account went meanwhile: the pass's last word is not this Mac's state any more.
        guard epoch == gate.epoch else { return status }
        let settled = await settle(report)
        status = settled.status
        if report.changed > 0 { didChangeStore?() }
        // The loop ends a session that is really over (and tells Settings); wake it now rather than at its next timer.
        if settled.sessionOver { poke(force: true); return status }
        await checkDevices(force: true)
        return status
    }

    /// Changes from any process (the MCP helper writes the same file) mark rows dirty; a pass follows a couple of seconds later.
    private func watchLocalChanges(_ replica: SyncReplica) {
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled else { return }
                let pending = (try? await Task.detached { try replica.pendingCount() }.value) ?? 0
                if pending > 0, pending != self.lastPending {
                    self.lastPending = pending
                    self.poke()
                }
            }
        }
    }

    private func observeSystem() {
        guard observers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        let token = workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.poke() }
        }
        observers.append((workspace, token))
    }

    /// Stops the loop and waits for a pass that is running, so sign-out never detaches the file under an apply. Closing the gate first ends the
    /// pass's further calls to the server.
    func stop() async {
        gate.close()
        // The close ends a first sign-in's check or join that is running; it drops its answer, so this Mac would show it forever. Cleared, the
        // next `signedIn` checks again, after waiting for an adoption already under way.
        if setup == .checking || setup == .working { setup = .none }
        let running = loop
        loop = nil
        watcher?.cancel()
        watcher = nil
        running?.cancel()
        wake?.resume()
        wake = nil
        for (center, token) in observers { center.removeObserver(token) }
        observers = []
        await stopPoke()
        if let engine { _ = await engine.currentStatus }
        await running?.value
        engine = nil
    }

    /// Sync turned off: stop, and forget the status and any first sign-in question. The session and the file's account stay, so turning sync
    /// on again runs `signedIn` once more: it starts the loop, whose first pass sends what changed here meanwhile.
    func pause() async {
        await stop()
        status = nil
        setup = .none
        lastDeviceCheck = nil
    }

    /// Sign-out: stop, and take this Mac out of the account's devices so it never keeps Suggestions to itself.
    func signingOut() async {
        tearingDown = true
        defer { tearingDown = false }
        await stop()
        // Not the gated service, closed above; and with sync off since launch none was made, but the device row is still there.
        let server = configuration.map { makeService($0, session, {}) }
        if let server, let id = try? replica().deviceId() { try? await server.deleteDevice(id) }
        status = nil
        setup = .none
        user = nil
        service = nil
        backup = nil
    }

    /// The account was deleted on the server, with its devices: stop and forget it, without any call.
    func accountDeleted() async {
        tearingDown = true
        defer { tearingDown = false }
        await stop()
        status = nil
        setup = .none
        user = nil
        service = nil
        backup = nil
        defaults.removeObject(forKey: Self.claimKey)
    }

    // MARK: Suggestions on one Mac (§5)

    /// The other Mac that has Suggestions on and was seen in the last 30 days, if any. Nil when signed out or offline: the check never blocks.
    func suggestionsHolder() async -> DeviceRecord? {
        guard let service, isRunning, let me = try? replica().deviceId(), let devices = try? await service.devices() else { return nil }
        let horizon = Date().timeIntervalSince1970 - Self.deviceHorizon
        return devices.first { $0.id != me && $0.suggestionsOn && ($0.lastSeenAt ?? 0) >= horizon }
    }

    /// Turning Suggestions on here: this Mac claims it, and the next device check switches the others off (now, when online).
    func claimSuggestions() async {
        defaults.set(true, forKey: Self.claimKey)
        await checkDevices(force: true)
    }

    /// Turning Suggestions off here.
    func releaseSuggestions() async {
        defaults.removeObject(forKey: Self.claimKey)
        await checkDevices(force: true)
    }

    /// Hourly, and after Suggestions changes here: register this Mac, obey a move of Suggestions to another Mac, or push this Mac's claim.
    private func checkDevices(force: Bool = false) async {
        guard defaults.syncEnabled, let service, let replica = try? replica(), let me = try? replica.deviceId() else { return }
        if !force, let last = lastDeviceCheck, Date().timeIntervalSince(last) < 60 * 60 { return }
        guard let devices = try? await service.devices() else { return }
        lastDeviceCheck = Date()
        let claiming = defaults.bool(forKey: Self.claimKey)
        var on = suggestionsOn()
        let mine = devices.first { $0.id == me }
        if on, !claiming, mine?.suggestionsOn == false, let holder = devices.first(where: { $0.id != me && $0.suggestionsOn }) {
            // Another Mac moved Suggestions to itself.
            turnOffSuggestions()
            on = false
            suggestionsNote = "Suggestions moved to \(holder.name). Turn them on here to move them back."
        }
        if claiming, on {
            for other in devices where other.id != me && other.suggestionsOn { try? await service.setSuggestions(device: other.id, on: false) }
        }
        let record = DeviceRecord(id: me, name: Self.deviceName(), suggestionsOn: on, lastSeenAt: Date().timeIntervalSince1970)
        if (try? await service.save(device: record)) != nil, claiming { defaults.removeObject(forKey: Self.claimKey) }
    }

    /// The Mac's name from Sharing settings. Not `Host.current()`, which can block for seconds on name lookups.
    nonisolated static func deviceName() -> String {
        let name = (SCDynamicStoreCopyComputerName(nil, nil) as String?)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return String((name.isEmpty ? "Mac" : name).prefix(100))
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case SyncTransportError.offline: "Lekon could not reach the sync server. Check the network, then try again."
        case SyncTransportError.asleep: SyncText.asleep
        case SyncTransportError.sessionEnded: AccountError.sessionEnded.message
        case let refusal as SyncRefusal: "The sync server refused the check (\(refusal.code)). Try again."
        default: "Lekon could not check your account: \(error.localizedDescription)"
        }
    }
}

/// What the controller needs of the Realtime poke; `RealtimePoke` is the real one, tests use their own.
protocol PokeSource: Sendable {
    func start() async
    func stop() async
}

extension RealtimePoke: PokeSource {}
