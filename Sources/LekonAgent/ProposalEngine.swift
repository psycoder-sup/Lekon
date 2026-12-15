import Foundation
import LekonCore

public actor ProposalEngine {
    public struct Configuration: Sendable {
        public var kind: AgentKind = .claudeCode
        /// The model the agent runs with. Nil keeps the manifest backend's default.
        public var model: String?
        public var manifest: AgentManifest
        public var binaryOverride: URL?
        public var workingDirectory: URL
        public var environment: [String: String]
        public var maxWorkers: Int
        public var requestTimeout: Duration
        public var morningTimeout: Duration
        public var commandTimeout: Duration
        public var idleExit: Duration
        public var timeZone: TimeZone
        public var startupBackoff: Duration = .milliseconds(500)
        public var startupFailures = 3
        public var rateLimitBackoff: Duration = .seconds(5)
        public var rateLimitMaxWait: Duration = .seconds(900)
        public var rateLimitRetries = 3

        public init(manifest: AgentManifest = .bundled, binaryOverride: URL? = AgentBinary.environmentOverride, workingDirectory: URL = ProposalEngine.defaultWorkingDirectory, environment: [String: String] = AgentEnvironment.child(from: ProcessInfo.processInfo.environment), timeZone: TimeZone = .autoupdatingCurrent) {
            self.manifest = manifest; self.binaryOverride = binaryOverride; self.workingDirectory = workingDirectory; self.environment = environment; self.timeZone = timeZone
            maxWorkers = manifest.pool.defaultMaxWorkers
            requestTimeout = .seconds(manifest.pool.requestTimeoutSeconds)
            morningTimeout = .seconds(manifest.pool.morningTimeoutSeconds)
            commandTimeout = .seconds(manifest.pool.commandTimeoutSeconds)
            idleExit = .seconds(manifest.pool.idleExitSeconds)
        }
    }
    public struct Timing: Equatable, Sendable {
        public var enqueued: Date
        public var workerSpawned: Date
        public var dispatched: Date
        public var answered: Date
        public var stored: Date
    }
    public enum Event: Sendable {
        case stored(Proposal, Timing)
        case skipped(taskId: String, reason: String)
        case availability(AgentAvailability)
        case rateLimited(until: Date)
    }
    public struct Snapshot: Equatable, Sendable {
        public var queued: Int
        public var inFlight: Int
        public var workers: Int
        public var idleWorkers: Int
        public var barWorker: Bool
    }
    /// Why a one-shot answer (the morning picks or a quick capture plan) did not arrive, for a request that did reach the agent.
    public enum MorningFailure: Error, Equatable {
        case timedOut
        case failed(String)
    }
    public enum SuggestError: Error, Equatable {
        case superseded
        case unavailable(AgentAvailability)
        case rateLimited(until: Date)
    }

    static let stopGrace: Duration = .milliseconds(400)

    public static var defaultWorkingDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Lekon/agent", isDirectory: true)
    }

    private struct WorkerID: Hashable { var value: Int }
    private struct Worker {
        var session: AgentSession
        var retiring = false
    }

    public nonisolated let events: AsyncStream<Event>
    private let emit: AsyncStream<Event>.Continuation
    private let store: LekonStore
    private let configuration: Configuration
    public private(set) var availability: AgentAvailability = .notInstalled
    public private(set) var maxWorkers: Int
    private var launch: AgentLaunch?
    private var claudeLogin: ClaudeCodeLogin?
    private var queue: [String] = []
    private var enqueuedAt: [String: Date] = [:]
    private var inFlight: [String: WorkerID] = [:]
    private var workers: [WorkerID: Worker] = [:]
    private var nextWorker = 0
    private var startupFailures = 0
    private var spawnHeldUntil: Date?
    private var rateLimitAttempts: [String: Int] = [:]
    private var pausedUntil: Date?
    private var timers: [Task<Void, Never>] = []
    private var bar: AgentSession?
    private var barBusy = false
    private var barIdleTimer: Task<Void, Never>?
    private var barGeneration = 0
    private var barRateLimitAttempts = 0
    private var morning: AgentSession?
    private var command: AgentSession?
    private var lifecycle = 0
    private nonisolated let owned = OwnedProcesses()

    public init(store: LekonStore, configuration: Configuration = Configuration()) {
        self.store = store
        self.configuration = configuration
        maxWorkers = Self.clamp(configuration.maxWorkers, configuration.manifest.pool)
        (events, emit) = AsyncStream.makeStream()
    }

    private static func clamp(_ value: Int, _ pool: AgentManifest.Pool) -> Int { min(max(value, pool.minWorkers), pool.maxWorkers) }

    @discardableResult
    public func start(checkClaudeSignIn: Bool = false) async -> AgentAvailability {
        lifecycle += 1
        let generation = lifecycle
        let environment = AgentEnvironment.withoutSecrets(configuration.environment)
        let discovery = Task { [configuration] in
            await AgentBinary.locate(kind: configuration.kind, override: configuration.binaryOverride, manifest: configuration.manifest, environment: environment)
        }
        owned.track(lookup: discovery, generation: generation)
        let found = await withTaskCancellationHandler { await discovery.value } onCancel: { discovery.cancel() }
        owned.untrack(lookup: generation)
        guard generation == lifecycle else { return availability }
        launch = nil
        claudeLogin = nil
        startupFailures = 0
        spawnHeldUntil = nil
        if case .ready(let url, let version) = found, let backend = configuration.manifest.backend(configuration.kind) {
            do {
                let manager = FileManager.default
                try manager.createDirectory(at: configuration.workingDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: configuration.workingDirectory.path)
                let line = try backend.launch(workingDirectory: configuration.workingDirectory, systemPrompt: configuration.manifest.systemPrompt, model: configuration.model, environment: environment)
                launch = AgentLaunch(executable: url, arguments: line.arguments, workingDirectory: configuration.workingDirectory, environment: line.environment, signedOutPatterns: backend.signedOutPatterns, wire: backend.wire)
                if checkClaudeSignIn, configuration.kind == .claudeCode {
                    let login = ClaudeCodeLogin(executable: url, workingDirectory: configuration.workingDirectory, environment: line.environment, version: version)
                    claudeLogin = login
                    return await checkClaudeLogin(login)
                }
            } catch {
                let failure = AgentAvailability.failed("Lekon could not prepare the agent folder: \(error.localizedDescription)")
                setAvailability(failure)
                return failure
            }
        }
        setAvailability(found)
        pump()
        return found
    }

    public var claudeCodeLogin: ClaudeCodeLogin? {
        availability == .notSignedIn ? claudeLogin : nil
    }

    /// Recheck the executable and profile we handed to Terminal, even if PATH has since changed.
    public func recheckClaudeCodeLogin() async -> AgentAvailability {
        guard let login = claudeCodeLogin else { return availability }
        return await checkClaudeLogin(login)
    }

    private func checkClaudeLogin(_ login: ClaudeCodeLogin) async -> AgentAvailability {
        let generation = lifecycle
        let check = Task { await login.availability() }
        owned.track(lookup: check, generation: generation)
        let found = await withTaskCancellationHandler { await check.value } onCancel: { check.cancel() }
        owned.untrack(lookup: generation)
        guard generation == lifecycle else { return availability }
        setAvailability(found)
        pump()
        return found
    }

    public func stop() async {
        lifecycle += 1
        owned.cancelLookups()
        let sessions = workers.values.map(\.session) + [bar, morning, command].compactMap { $0 }
        morning = nil
        command = nil
        barRateLimitAttempts = 0
        timers.forEach { $0.cancel() }
        timers.removeAll()
        barIdleTimer?.cancel()
        barGeneration += 1
        launch = nil
        claudeLogin = nil
        pausedUntil = nil
        spawnHeldUntil = nil
        queue.removeAll()
        rateLimitAttempts.removeAll()
        await withTaskGroup(of: Void.self) { group in
            for session in sessions { group.addTask { await session.terminate(grace: Self.stopGrace) } }
        }
    }

    /// Synchronous last resort for quit: SIGKILL to every process group this engine owns, and to any spawned afterwards.
    public nonisolated func killAllNow() { owned.killAll() }

    public func enqueue(_ taskId: String) {
        guard !queue.contains(taskId), inFlight[taskId] == nil else { return }
        queue.append(taskId)
        if enqueuedAt[taskId] == nil { enqueuedAt[taskId] = Date() }
        pump()
    }

    public func setMaxWorkers(_ value: Int) {
        maxWorkers = Self.clamp(value, configuration.manifest.pool)
        for id in idleWorkers where workers.count - retiringCount > maxWorkers { retire(id) }
        pump()
    }

    public func snapshot() -> Snapshot {
        Snapshot(queued: queue.count, inFlight: inFlight.count, workers: workers.count, idleWorkers: idleWorkers.count, barWorker: bar != nil)
    }

    private var isReady: Bool {
        guard launch != nil, pausedUntil == nil, case .ready = availability else { return false }
        return true
    }
    private var idleWorkers: [WorkerID] {
        let busy = Set(inFlight.values)
        return workers.filter { !busy.contains($0.key) && !$0.value.retiring }.map(\.key).sorted { $0.value < $1.value }
    }
    private var retiringCount: Int { workers.values.filter(\.retiring).count }

    private func setAvailability(_ value: AgentAvailability) {
        guard value != availability else { return }
        availability = value
        emit.yield(.availability(value))
        if !isReady { idleWorkers.forEach { retire($0) } }
    }

    private func after(_ delay: Duration, _ action: @escaping @Sendable (isolated ProposalEngine) -> Void) {
        timers.append(Task { [weak self] in
            try? await Task.sleep(for: delay, tolerance: .milliseconds(10))
            guard !Task.isCancelled, let self else { return }
            await self.perform(action)
        })
    }

    private func perform(_ action: @Sendable (isolated ProposalEngine) -> Void) { action(self) }

    private func pump() {
        guard isReady else { return }
        while let taskId = queue.first, inFlight.count < maxWorkers {
            guard let worker = idleWorkers.first ?? spawnWorker() else { break }
            queue.removeFirst()
            dispatch(taskId, to: worker)
        }
        if workers.isEmpty { spawnWorker() }
    }

    @discardableResult
    private func spawnWorker() -> WorkerID? {
        guard isReady, workers.count < maxWorkers, let launch else { return nil }
        if let spawnHeldUntil, spawnHeldUntil > Date() { return nil }
        let id = WorkerID(value: nextWorker)
        nextWorker += 1
        do {
            let session = try AgentSession.launch(launch) { [weak self] exit in await self?.workerExited(id, exit) }
            owned.add(session)
            workers[id] = Worker(session: session)
            return id
        } catch {
            setAvailability(.notInstalled)
            return nil
        }
    }

    private func retire(_ id: WorkerID) {
        guard var worker = workers[id], !worker.retiring else { return }
        worker.retiring = true
        workers[id] = worker
        Task { await worker.session.terminate() }
    }

    private func workerExited(_ id: WorkerID, _ exit: SessionExit) {
        guard let worker = workers.removeValue(forKey: id) else { return }
        if !worker.retiring, !exit.servedRequest { startupFailed(exit) }
        pump()
    }

    private func startupFailed(_ exit: SessionExit) {
        if exit.signedOut {
            setAvailability(.notSignedIn)
            return
        }
        startupFailures += 1
        guard startupFailures < configuration.startupFailures else {
            setAvailability(.failed(exit.stderrTail.isEmpty ? "The agent exited as soon as it started." : exit.stderrTail))
            return
        }
        let delay = configuration.startupBackoff * (1 << (startupFailures - 1))
        spawnHeldUntil = Date().addingTimeInterval(delay.seconds)
        after(delay) { engine in
            engine.spawnHeldUntil = nil
            engine.pump()
        }
    }

    private func dispatch(_ taskId: String, to id: WorkerID) {
        inFlight[taskId] = id
        guard let session = workers[id]?.session else { return }
        Task { await serve(taskId, on: id, session: session) }
    }

    private func serve(_ taskId: String, on id: WorkerID, session: AgentSession) async {
        let dispatched = Date()
        let task: LekonTask, request: ProposalRequest
        do {
            guard try store.needsProposal(taskId: taskId) else {
                finish(taskId, on: id)
                skip(taskId, "The task already has a proposal or left the inbox.")
                return
            }
            task = try store.show(taskId).task
            request = try ProposalRequest(task: task, store: store, now: dispatched, timeZone: configuration.timeZone)
        } catch {
            finish(taskId, on: id)
            skip(taskId, error.localizedDescription)
            return
        }
        guard task.status == .inbox else {
            finish(taskId, on: id)
            skip(taskId, "The task left the inbox.")
            return
        }
        let result = await session.run(request.message, timeout: configuration.requestTimeout)
        let answered = Date()
        finish(taskId, on: id)
        let model = result.model ?? configuration.model ?? configuration.manifest.backend(configuration.kind)?.model ?? ""
        let timing = Timing(enqueued: enqueuedAt[taskId] ?? dispatched, workerSpawned: session.spawnedAt, dispatched: dispatched, answered: answered, stored: answered)
        switch result.outcome {
        case .answered(let data):
            startupFailures = 0
            save(request.validate(data), for: task, model: model, timing: timing)
        case .timedOut:
            save(.question("The suggestion took too long. What should this item become?"), for: task, model: model, timing: timing)
        case .failed:
            save(.question("The agent stopped before it answered. What should this item become?"), for: task, model: model, timing: timing)
        case .notSignedIn:
            queue.insert(taskId, at: 0)
            setAvailability(.notSignedIn)
        case .rateLimited(let resetsAt):
            rateLimited(task, resetsAt: resetsAt, model: model, timing: timing)
        case .cancelled:
            break
        }
        pump()
    }

    private func finish(_ taskId: String, on id: WorkerID) {
        inFlight[taskId] = nil
        retire(id)
    }

    private func skip(_ taskId: String, _ reason: String) {
        enqueuedAt[taskId] = nil
        rateLimitAttempts[taskId] = nil
        emit.yield(.skipped(taskId: taskId, reason: reason))
    }

    private func rateLimited(_ task: LekonTask, resetsAt: Date?, model: String, timing: Timing) {
        let attempt = rateLimitAttempts[task.id, default: 0] + 1
        guard attempt <= configuration.rateLimitRetries else {
            save(.question("\(configuration.kind.productName)'s usage limit was reached. What should this item become?"), for: task, model: model, timing: timing)
            return
        }
        rateLimitAttempts[task.id] = attempt
        queue.insert(task.id, at: 0)
        pause(until: retryTime(attempt: attempt, resetsAt: resetsAt))
    }

    private func retryTime(attempt: Int, resetsAt: Date?) -> Date {
        let backoff = (configuration.rateLimitBackoff * (1 << (min(attempt, 16) - 1))).seconds
        let wait = min(max(resetsAt?.timeIntervalSinceNow ?? 0, backoff), configuration.rateLimitMaxWait.seconds)
        return Date().addingTimeInterval(wait)
    }

    private func save(_ body: ProposalBody, for task: LekonTask, model: String, timing: Timing) {
        do {
            switch try store.saveProposal(taskId: task.id, body: body, agent: configuration.kind, model: model, expectedTaskUpdatedAt: task.updatedAt) {
            case .saved(let proposal):
                enqueuedAt[task.id] = nil
                rateLimitAttempts[task.id] = nil
                var timing = timing
                timing.stored = Date()
                emit.yield(.stored(proposal, timing))
            case .stale:
                rateLimitAttempts[task.id] = nil
                enqueue(task.id)
            case .notNeeded:
                enqueuedAt[task.id] = nil
                rateLimitAttempts[task.id] = nil
            }
        } catch {
            skip(task.id, error.localizedDescription)
        }
    }

    private func pause(until: Date) {
        pausedUntil = until
        emit.yield(.rateLimited(until: until))
        after(.seconds(max(until.timeIntervalSinceNow, 0))) { engine in
            guard engine.pausedUntil == until else { return }
            engine.pausedUntil = nil
            engine.pump()
        }
    }

    public func prepareBar() {
        guard bar == nil, isReady else { return }
        spawnBar()
    }

    @discardableResult
    private func spawnBar() -> AgentSession? {
        guard let launch, let session = try? AgentSession.launch(launch, onExit: { [weak self] _ in await self?.barExited() }) else { return nil }
        owned.add(session)
        bar = session
        barBusy = false
        barIdleTimer?.cancel()
        barIdleTimer = Task { [weak self, idleExit = configuration.idleExit] in
            try? await Task.sleep(for: idleExit)
            guard !Task.isCancelled else { return }
            await self?.retireIdleBar(session)
        }
        return session
    }

    private func retireIdleBar(_ session: AgentSession) async {
        guard bar === session, !barBusy else { return }
        await release(session)
    }

    private func barExited() async {
        guard let session = bar, case .exited = await session.state, bar === session else { return }
        bar = nil
        barBusy = false
        barIdleTimer?.cancel()
    }

    private func release(_ session: AgentSession) async {
        await session.terminate()
        guard bar === session else { return }
        bar = nil
        barBusy = false
    }

    public func suggest(draft: String) async throws -> ProposalBody {
        barGeneration += 1
        let generation = barGeneration
        if let session = bar, barBusy { await session.cancel() }
        try checkCurrent(generation)
        if let pausedUntil { throw SuggestError.rateLimited(until: pausedUntil) }
        guard launch != nil, case .ready = availability else { throw SuggestError.unavailable(availability) }
        let request = try ProposalRequest(draft: draft, store: store, now: Date(), timeZone: configuration.timeZone)
        if let session = bar, barBusy {
            await release(session)
            try checkCurrent(generation)
        }
        guard let session = bar ?? spawnBar() else { throw SuggestError.unavailable(availability) }
        barBusy = true
        barIdleTimer?.cancel()
        let timeout = configuration.requestTimeout
        let result = await withTaskCancellationHandler {
            await session.run(request.message, timeout: timeout)
        } onCancel: {
            Task { await session.cancel() }
        }
        Task { [weak self] in
            await session.terminate()
            await self?.barFinished(session, generation: generation)
        }
        try checkCurrent(generation)
        switch result.outcome {
        case .answered(let data):
            barRateLimitAttempts = 0
            return request.validate(data)
        case .timedOut:
            return .question("The suggestion took too long. What should this item become?")
        case .failed:
            return .question("The agent stopped before it answered. What should this item become?")
        case .cancelled:
            throw SuggestError.superseded
        case .notSignedIn:
            setAvailability(.notSignedIn)
            throw SuggestError.unavailable(.notSignedIn)
        case .rateLimited(let resetsAt):
            barRateLimitAttempts += 1
            let until = retryTime(attempt: barRateLimitAttempts, resetsAt: resetsAt)
            pause(until: until)
            throw SuggestError.rateLimited(until: until)
        }
    }

    /// Today's picks, from a one-shot session launched with the morning prompt and schema in a folder of its own, so it never shares a process or schema file with clarification.
    /// A newer call cancels an older one, which then throws `SuggestError.superseded`. The picks are only offers: nothing here writes to the store.
    public func suggestToday() async throws -> [MorningPick] {
        if let previous = morning { await previous.cancel() }
        try Task.checkCancellation()
        if let pausedUntil { throw SuggestError.rateLimited(until: pausedUntil) }
        guard case .ready(let executable, _) = availability, let backend = configuration.manifest.backend(configuration.kind) else { throw SuggestError.unavailable(availability) }
        let request = try MorningRequest(store: store, now: Date(), timeZone: configuration.timeZone)
        guard !request.candidates.isEmpty else { return [] }
        let session: AgentSession
        do {
            session = try launchOneShot(executable, backend, folder: "-morning", systemPrompt: MorningRequest.systemPrompt, schema: MorningRequest.schema)
        } catch {
            throw MorningFailure.failed("Lekon could not start the agent: \(error.localizedDescription)")
        }
        morning = session
        let timeout = configuration.morningTimeout
        let result = await withTaskCancellationHandler {
            await session.run(request.message, timeout: timeout)
        } onCancel: {
            Task { await session.cancel() }
        }
        if morning === session { morning = nil }
        Task { await session.terminate() }
        switch result.outcome {
        case .answered(let data): return request.validate(data)
        case .timedOut: throw MorningFailure.timedOut
        case .failed(let reason): throw MorningFailure.failed(reason)
        case .cancelled: throw SuggestError.superseded
        case .notSignedIn:
            setAvailability(.notSignedIn)
            throw SuggestError.unavailable(.notSignedIn)
        case .rateLimited(let resetsAt):
            let until = retryTime(attempt: 1, resetsAt: resetsAt)
            pause(until: until)
            throw SuggestError.rateLimited(until: until)
        }
    }

    /// A one-shot session with its own prompt and schema, in a folder of its own beside the agent folder, so it never shares a process or schema file with clarification.
    private func launchOneShot(_ executable: URL, _ backend: AgentManifest.Backend, folder suffix: String, systemPrompt: String, schema: String) throws -> AgentSession {
        let folder = configuration.workingDirectory.deletingLastPathComponent().appendingPathComponent(configuration.workingDirectory.lastPathComponent + suffix, isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let line = try backend.launch(workingDirectory: folder, systemPrompt: systemPrompt, schema: schema, strictSchema: schema, model: configuration.model, environment: AgentEnvironment.withoutSecrets(configuration.environment))
        let session = try AgentSession.launch(AgentLaunch(executable: executable, arguments: line.arguments, workingDirectory: folder, environment: line.environment, signedOutPatterns: backend.signedOutPatterns, wire: backend.wire), onExit: { _ in })
        owned.add(session)
        return session
    }

    /// The plan for one line typed into quick capture. The agent runs with no tools, as for every request, so its only output is the plan; nothing here writes to the store.
    /// A newer call cancels an older one, which then throws `SuggestError.superseded`. Unreadable output comes back as an empty plan.
    public func command(text: String) async throws -> CommandPlan {
        if let previous = command { await previous.cancel() }
        try Task.checkCancellation()
        if let pausedUntil { throw SuggestError.rateLimited(until: pausedUntil) }
        guard case .ready(let executable, _) = availability, let backend = configuration.manifest.backend(configuration.kind) else { throw SuggestError.unavailable(availability) }
        guard text.count <= CommandRequest.textLimit else { throw MorningFailure.failed("The text is longer than Suggestions read (\(CommandRequest.textLimit) characters).") }
        let request = try CommandRequest(text: text, store: store, now: Date(), timeZone: configuration.timeZone)
        let session: AgentSession
        do {
            session = try launchOneShot(executable, backend, folder: "-command", systemPrompt: CommandRequest.systemPrompt, schema: CommandRequest.schema)
        } catch {
            throw MorningFailure.failed("Lekon could not start the agent: \(error.localizedDescription)")
        }
        command = session
        let timeout = configuration.commandTimeout
        let result = await withTaskCancellationHandler {
            await session.run(request.message, timeout: timeout)
        } onCancel: {
            Task { await session.cancel() }
        }
        if command === session { command = nil }
        Task { await session.terminate() }
        switch result.outcome {
        case .answered(let data): return request.validate(data)
        case .timedOut: throw MorningFailure.timedOut
        case .failed(let reason): throw MorningFailure.failed(reason)
        case .cancelled: throw SuggestError.superseded
        case .notSignedIn:
            setAvailability(.notSignedIn)
            throw SuggestError.unavailable(.notSignedIn)
        case .rateLimited(let resetsAt):
            let until = retryTime(attempt: 1, resetsAt: resetsAt)
            pause(until: until)
            throw SuggestError.rateLimited(until: until)
        }
    }

    private func checkCurrent(_ generation: Int) throws {
        try Task.checkCancellation()
        guard generation == barGeneration else { throw SuggestError.superseded }
    }

    private func barFinished(_ session: AgentSession, generation: Int) {
        guard bar === session || bar == nil else { return }
        bar = nil
        barBusy = false
        if generation == barGeneration, isReady { spawnBar() }
    }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

private final class OwnedProcesses: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [ObjectIdentifier: AgentSession] = [:]
    private var lookups: [Int: Task<AgentAvailability, Never>] = [:]
    private var killed = false

    func add(_ session: AgentSession) {
        let doomed = lock.withLock { () -> Bool in
            sessions = sessions.filter { !$0.value.hasExited }
            sessions[ObjectIdentifier(session)] = session
            return killed
        }
        if doomed { session.killNow() }
    }

    func track(lookup: Task<AgentAvailability, Never>, generation: Int) {
        let doomed = lock.withLock { () -> Bool in
            lookups[generation] = lookup
            return killed
        }
        if doomed { lookup.cancel() }
    }

    func untrack(lookup generation: Int) { lock.withLock { lookups[generation] = nil } }

    func cancelLookups() {
        let tasks = lock.withLock { () -> [Task<AgentAvailability, Never>] in
            defer { lookups.removeAll() }
            return Array(lookups.values)
        }
        tasks.forEach { $0.cancel() }
    }

    func killAll() {
        let (live, tasks) = lock.withLock { () -> ([AgentSession], [Task<AgentAvailability, Never>]) in
            killed = true
            return (Array(sessions.values), Array(lookups.values))
        }
        tasks.forEach { $0.cancel() }
        live.forEach { $0.killNow() }
    }
}
