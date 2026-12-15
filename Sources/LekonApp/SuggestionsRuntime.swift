import Foundation
import LekonAgent
import LekonCore

@MainActor
final class SuggestionsRuntime: ObservableObject {
    static let sample = "call dentist about cleaning next week"

    @Published private(set) var availability: AgentAvailability? { didSet { if let availability, availability != oldValue { LekonLog.app.notice("suggestions: \(String(describing: availability), privacy: .public)") } } }
    @Published private(set) var test: SuggestionsTestState = .idle
    @Published private(set) var isRunning = false
    @Published private(set) var isSigningIn = false
    @Published private(set) var signInMessage: String?
    /// False until the first `apply` has decided between Off and an engine, so a caller at launch can tell "starting" from "off".
    @Published private(set) var settled = false

    private let openStore: () throws -> LekonStore
    private let configure: (SuggestionsPreferences) -> ProposalEngine.Configuration
    private let launchSignIn: (ClaudeCodeLogin) async throws -> Int32
    private var engine: ProposalEngine?
    private var activity: NSObjectProtocol?
    var didStart: (@MainActor () -> Void)?
    var didStop: (@MainActor () -> Void)?
    var didStore: (@MainActor (Proposal) -> Void)?
    private var running: [ObjectIdentifier: ProposalEngine] = [:]
    private var events: Task<Void, Never>?
    private var generation = 0
    private var preferences = SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: SuggestionsPreferences.defaultWorkers)

    init(store: @escaping () throws -> LekonStore, configuration: @escaping (SuggestionsPreferences) -> ProposalEngine.Configuration = SuggestionsRuntime.defaultConfiguration, launchSignIn: @escaping (ClaudeCodeLogin) async throws -> Int32 = ClaudeCodeTerminal.signIn) {
        openStore = store
        configure = configuration
        self.launchSignIn = launchSignIn
    }

    nonisolated static func defaultConfiguration(_ preferences: SuggestionsPreferences) -> ProposalEngine.Configuration {
        var configuration = ProposalEngine.Configuration(binaryOverride: preferences.pathOverride ?? AgentBinary.environmentOverride)
        if let kind = preferences.choice.kind { configuration.kind = kind }
        if let directory = InstanceScope.current.agentDirectory { configuration.workingDirectory = directory }
        configuration.maxWorkers = preferences.maxWorkers
        configuration.model = preferences.model
        return configuration
    }

    var minimumVersion: String { preferences.choice.backend?.minimumVersion ?? "" }

    /// Stops the previous engine before starting the next, so Off ends the spare process and a changed path never leaves two agents running.
    func apply(_ requested: SuggestionsPreferences) async {
        preferences = requested
        generation += 1
        let current = generation
        let previous = engine
        engine = nil
        events?.cancel()
        events = nil
        availability = nil
        test = .idle
        signInMessage = nil
        isRunning = false
        endActivity()
        didStop?()
        await previous?.stop()
        if let previous { running[ObjectIdentifier(previous)] = nil }
        guard current == generation, preferences.choice.kind != nil else {
            if current == generation { settled = true }
            return
        }
        let latest = preferences
        let store: LekonStore
        do { store = try openStore() } catch {
            settled = true
            availability = .failed(error.localizedDescription)
            return
        }
        let next = ProposalEngine(store: store, configuration: configure(latest))
        engine = next
        settled = true
        running[ObjectIdentifier(next)] = next
        events = Task { [weak self] in
            for await event in next.events {
                switch event {
                case .availability(let value): self?.received(value, from: next)
                case .stored(let proposal, _): self?.stored(proposal, from: next)
                default: break
                }
            }
        }
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Suggestions watch the inbox")
        let found = await next.start(checkClaudeSignIn: true)
        received(found, from: next)
        if engine === next { didStart?() }
    }

    private func endActivity() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    private func stored(_ proposal: Proposal, from source: ProposalEngine) {
        guard engine === source else { return }
        didStore?(proposal)
    }

    /// The cap is recorded before the engine is touched, because a replacement engine under construction reads it from here.
    func setMaxWorkers(_ value: Int) async {
        let clamped = SuggestionsPreferences.clampWorkers(value)
        preferences.maxWorkers = clamped
        await engine?.setMaxWorkers(clamped)
    }

    /// Quit's last resort: reaches an engine that is still stopping, which `engine` no longer references.
    func killAllNow() {
        running.values.forEach { $0.killAllNow() }
    }

    func shutdown() async {
        await apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: preferences.maxWorkers))
    }

    func workerCap() async -> Int? { await engine?.maxWorkers }

    var isOn: Bool { engine != nil }

    func enqueue(_ taskId: String) async {
        await engine?.enqueue(taskId)
    }

    var agentName: String { preferences.choice.kind?.productName ?? "The agent" }

    func signInToClaudeCode() async {
        guard preferences.choice == .claudeCode, availability == .notSignedIn,
              !isSigningIn, !isRunning, let engine else { return }
        isSigningIn = true
        signInMessage = nil
        test = .idle
        defer { isSigningIn = false }
        guard let login = await engine.claudeCodeLogin, self.engine === engine else { return }
        guard FileManager.default.isExecutableFile(atPath: login.executable.path) else {
            received(await engine.recheckClaudeCodeLogin(), from: engine)
            return
        }
        do {
            let status = try await launchSignIn(login)
            guard self.engine === engine else { return }
            switch status {
            case 0:
                let found = await engine.recheckClaudeCodeLogin()
                guard self.engine === engine else { return }
                received(found, from: engine)
                if found == .notSignedIn {
                    signInMessage = "Claude Code is still signed out. Try signing in again or press Test to recheck."
                }
            case 129, 130, 143:
                signInMessage = "Sign-in canceled."
            default:
                signInMessage = "Claude Code sign-in did not complete. See Terminal for details."
            }
        } catch {
            guard self.engine === engine else { return }
            switch error {
            case is CancellationError, ClaudeCodeTerminal.LaunchError.interrupted:
                signInMessage = "Sign-in canceled."
            default:
                signInMessage = "Could not start Claude Code sign-in in Terminal."
            }
        }
    }

    /// Today's picks from the running engine. Off counts as not installed; the morning window says so.
    func suggestToday() async throws -> [MorningPick] {
        guard let engine else { throw ProposalEngine.SuggestError.unavailable(.notInstalled) }
        return try await engine.suggestToday()
    }

    /// The plan for one line typed into quick capture. Off counts as not installed; the capture bar then saves the text as typed.
    func command(text: String) async throws -> CommandPlan {
        guard let engine else { throw ProposalEngine.SuggestError.unavailable(.notInstalled) }
        return try await engine.command(text: text)
    }

    /// A not-ready engine is probed again first, so signing in, updating, or installing is picked up without toggling Off and On.
    func runTest() async {
        guard !isRunning, preferences.choice.kind != nil, !(preferences.choice == .claudeCode && isSigningIn) else { return }
        if engine == nil { await apply(preferences) }
        guard let engine else { return }
        isRunning = true
        signInMessage = nil
        test = .running
        if case .ready = await engine.availability {} else { received(await engine.start(checkClaudeSignIn: true), from: engine) }
        let clock = ContinuousClock()
        let started = clock.now
        let outcome: SuggestionsTestState
        do {
            let body = try await engine.suggest(draft: Self.sample)
            let seconds = Self.seconds(started.duration(to: clock.now))
            switch body {
            case .clarify(let clarification): outcome = .proposed(title: clarification.title, seconds: seconds)
            case .question(let question): outcome = .asked(question: question, seconds: seconds)
            }
        } catch let error as ProposalEngine.SuggestError {
            outcome = .failure(error, choice: preferences.choice, minimumVersion: minimumVersion)
        } catch {
            outcome = .failed(error.localizedDescription)
        }
        guard self.engine === engine else { return }
        isRunning = false
        test = outcome
    }

    var isReady: Bool {
        if case .ready = availability { true } else { false }
    }

    private func received(_ value: AgentAvailability, from source: ProposalEngine) {
        guard engine === source else { return }
        availability = value
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
