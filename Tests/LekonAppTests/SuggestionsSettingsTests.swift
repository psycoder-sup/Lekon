import Foundation
import SwiftUI
import Testing
import LekonAgent
import LekonCore
@testable import LekonApp

private func defaults() -> UserDefaults {
    let suite = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-suggestions-\(UUID().uuidString)").path
    let value = UserDefaults(suiteName: suite)!
    value.removePersistentDomain(forName: suite)
    return value
}

@Suite struct SuggestionsPreferencesTests {
    @Test func defaultsAreOffWithThreeWorkers() {
        let loaded = SuggestionsPreferences.load(from: defaults())
        #expect(loaded == SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3))
    }

    @Test func choiceWithoutAcceptedNoticeReadsAsOff() {
        let store = defaults()
        store.set("claude_code", forKey: SuggestionsPreferences.choiceKey)
        #expect(SuggestionsPreferences.load(from: store).choice == .off)
        store.set(true, forKey: SuggestionsPreferences.noticeKey(.claudeCode))
        #expect(SuggestionsPreferences.load(from: store).choice == .claudeCode)
    }

    @Test func codexNeedsItsOwnNoticeAndUnknownChoicesReadAsOff() {
        let store = defaults()
        store.set(true, forKey: SuggestionsPreferences.noticeKey(.claudeCode))
        store.set("codex", forKey: SuggestionsPreferences.choiceKey)
        #expect(SuggestionsPreferences.load(from: store).choice == .off)
        store.set(true, forKey: SuggestionsPreferences.noticeKey(.codex))
        #expect(SuggestionsPreferences.load(from: store).choice == .codex)
        store.set("something_else", forKey: SuggestionsPreferences.choiceKey)
        #expect(SuggestionsPreferences.load(from: store).choice == .off)
    }

    @Test func codexReadsItsOwnModelAndPath() {
        let store = defaults()
        store.set(true, forKey: SuggestionsPreferences.noticeKey(.codex))
        store.set("codex", forKey: SuggestionsPreferences.choiceKey)
        store.set("opus", forKey: SuggestionsPreferences.modelKey(.claudeCode))
        store.set("/tmp/claude", forKey: SuggestionsPreferences.pathKey(.claudeCode))
        #expect(SuggestionsPreferences.load(from: store) == SuggestionsPreferences(choice: .codex, pathOverride: nil, maxWorkers: 3, model: nil))
        store.set("gpt-6.2-sol", forKey: SuggestionsPreferences.modelKey(.codex))
        store.set("/tmp/codex", forKey: SuggestionsPreferences.pathKey(.codex))
        #expect(SuggestionsPreferences.load(from: store) == SuggestionsPreferences(choice: .codex, pathOverride: URL(fileURLWithPath: "/tmp/codex"), maxWorkers: 3, model: "gpt-6.2-sol"))
    }

    @Test func workerCapStaysInRange() {
        let store = defaults()
        for (stored, expected) in [(0, 1), (1, 1), (4, 4), (5, 5), (9, 5), (-3, 1)] {
            store.set(stored, forKey: SuggestionsPreferences.maxWorkersKey)
            #expect(SuggestionsPreferences.load(from: store).maxWorkers == expected)
        }
        #expect(SuggestionsPreferences.workerRange == 1...5)
    }

    @Test func eachAgentKeepsItsOwnModelAndUnknownIdsReadAsDefault() {
        let store = defaults()
        store.set(true, forKey: SuggestionsPreferences.noticeKey(.claudeCode))
        store.set("claude_code", forKey: SuggestionsPreferences.choiceKey)
        #expect(SuggestionsPreferences.load(from: store).model == nil)
        store.set("opus", forKey: SuggestionsPreferences.modelKey(.claudeCode))
        #expect(SuggestionsPreferences.load(from: store).model == "opus")
        store.set("gpt-5", forKey: SuggestionsPreferences.modelKey(.claudeCode))
        #expect(SuggestionsPreferences.load(from: store).model == nil)
        store.set("opus", forKey: SuggestionsPreferences.modelKey(.claudeCode))
        store.set("claude_code", forKey: SuggestionsPreferences.choiceKey)
        store.set(false, forKey: SuggestionsPreferences.noticeKey(.claudeCode))
        #expect(SuggestionsPreferences.load(from: store).model == nil)
    }

    @Test func thePickerShowsDefaultForAnUnknownStoredModel() {
        for (choice, known) in [(SuggestionsChoice.claudeCode, "opus"), (.codex, "gpt-6.2-sol")] {
            var stored = "gpt-5"
            let selection = SuggestionsPreferences.modelSelection(Binding(get: { stored }, set: { stored = $0 }), for: choice)
            #expect(selection.wrappedValue == "")
            #expect(choice.models.contains { $0.id == selection.wrappedValue })
            selection.wrappedValue = known
            #expect(stored == known)
            #expect(selection.wrappedValue == known)
        }
    }

    @Test func blankPathIsNoOverride() {
        let store = defaults()
        store.set("  ", forKey: SuggestionsPreferences.pathKey(.claudeCode))
        #expect(SuggestionsPreferences.load(from: store).pathOverride == nil)
        store.set(" /tmp/claude ", forKey: SuggestionsPreferences.pathKey(.claudeCode))
        #expect(SuggestionsPreferences.load(from: store).pathOverride == URL(fileURLWithPath: "/tmp/claude"))
    }

    @Test func noticeIsRequiredOnlyForAnAgentBeforeConfirmation() {
        #expect(SuggestionsPreferences.needsNotice(choosing: .claudeCode, noticeAccepted: false))
        #expect(!SuggestionsPreferences.needsNotice(choosing: .claudeCode, noticeAccepted: true))
        #expect(!SuggestionsPreferences.needsNotice(choosing: .off, noticeAccepted: false))
    }

    @Test func eachAgentOffersDefaultFirstAndNoAstraModel() {
        #expect(SuggestionsChoice.claudeCode.models.map(\.label) == ["Default (Haiku)", "Sonnet", "Opus", "Fable"])
        #expect(SuggestionsChoice.codex.models.map(\.label) == ["Default (GPT-6-Luna)", "GPT-6.2-Sol", "GPT-6.1-Sol"])
        #expect(SuggestionsChoice.off.models.isEmpty)
        #expect(!SuggestionsChoice.allCases.flatMap(\.models).contains { $0.id.contains("astra") })
    }

    @Test func noticeNamesTheVendorAndEverythingSent() {
        let text = SuggestionsNotice.body(for: .claudeCode)
        #expect(text.contains("Anthropic") && text.contains("installed Claude Code") && text.contains("Anthropic’s terms apply"))
        for term in ["title and notes", "project titles, each with its three newest task titles", "context labels", "the current date, time, and time zone", "Pressing Test sends a sample item", "own plan"] { #expect(text.contains(term)) }
        #expect(!text.contains("OpenAI"))
    }

    @Test func noticeLeavesASlotForCodexAndOpenAI() {
        let text = SuggestionsNotice.body(for: .codex)
        #expect(text.contains("OpenAI") && text.contains("installed Codex") && !text.contains("Anthropic"))
    }

    @Test func workerNoteCountsInboxProcesses() {
        #expect(SuggestionsPreferences.workersNote(3).hasPrefix("Up to 3 agent processes for the inbox."))
        #expect(SuggestionsPreferences.workersNote(1).hasPrefix("Up to 1 agent process for the inbox."))
    }

    @Test func detailCopyHasNoMarkdownBackticks() {
        for availability in [AgentAvailability.notSignedIn, .notInstalled, .unsupportedVersion("1.0"), .failed("x")] {
            #expect(!(AvailabilityDisplay.make(choice: .claudeCode, availability: availability, minimumVersion: "2.1.321").detail ?? "").contains("`"))
        }
    }
}

@Suite struct AvailabilityDisplayTests {
    private func display(_ availability: AgentAvailability?, choice: SuggestionsChoice = .claudeCode) -> AvailabilityDisplay {
        .make(choice: choice, availability: availability, minimumVersion: "2.1.321")
    }

    @Test func offShowsNothingToConfigure() {
        let shown = display(.ready(URL(fileURLWithPath: "/x/claude"), version: "2.1.400"), choice: .off)
        #expect(shown.headline == "Suggestions are off")
        #expect(shown.path == nil && !shown.offersChoose)
    }

    @Test func readyShowsPathAndVersion() {
        let shown = display(.ready(URL(fileURLWithPath: "/x/claude"), version: "2.1.400"))
        #expect(shown.tone == .good && shown.path == "/x/claude" && shown.version == "2.1.400" && shown.offersChoose)
    }

    @Test func notInstalledOffersChoosing() {
        let shown = display(.notInstalled)
        #expect(shown.headline == "Not installed" && shown.offersChoose)
    }

    @Test func notSignedInExplainsWhereToFinishAndHowToRecheck() {
        let shown = display(.notSignedIn)
        #expect(shown.detail == "Finish sign-in in Terminal or your browser. Use Test to check again.")
    }

    @Test func unsupportedVersionNamesBothVersions() {
        let shown = display(.unsupportedVersion("2.0.1"))
        #expect(shown.version == "2.0.1" && (shown.detail ?? "").contains("2.1.321"))
    }

    @Test func failedCarriesTheStderrTail() {
        #expect(display(.failed("  boom: bad flag\n")).detail == "boom: bad flag")
        #expect(display(.failed("")).detail == "The agent exited before it answered.")
    }

    @Test func notYetCheckedShowsChecking() {
        #expect(display(nil).headline == "Checking…")
    }

    @Test func testSummaryShowsTitleAndTime() {
        #expect(SuggestionsTestState.proposed(title: "Call the dentist", seconds: 2.04).summary == "“Call the dentist” in 2.0 s")
        #expect(SuggestionsTestState.idle.summary == nil)
    }

    @Test func rateLimitAndUnavailableErrorsBecomeMessages() {
        let limited = SuggestionsTestState.failure(.rateLimited(until: Date()), choice: .claudeCode, minimumVersion: "2.1.321")
        if case .failed(let text) = limited { #expect(text.contains("limit")) } else { Issue.record("expected failed") }
        #expect(SuggestionsTestState.failure(.superseded, choice: .claudeCode, minimumVersion: "2.1.321") == .idle)
        #expect(SuggestionsTestState.failure(.unavailable(.notSignedIn), choice: .claudeCode, minimumVersion: "2.1.321") == .failed("Sign in to Claude Code, then press Test."))
        #expect(SuggestionsTestState.failure(.unavailable(.notSignedIn), choice: .codex, minimumVersion: "0.172.0") == .failed("Run codex in Terminal and sign in, then press Test."))
    }
}

private let fakeAgent = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/fake-agent")

private struct SpawnLine: Decodable {
    var event: String
    var pid: Int32
    var arguments: [String]?
    var executable: String?
    var home: String?
    var cwd: String?
    var environment: [String]?
}

@MainActor
private struct Rig {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-app-tests-\(UUID().uuidString)")
    let runtime: SuggestionsRuntime
    let store: LekonStore
    let log: URL

    init(scenario: String = "ok", binary: URL = fakeAgent, extraEnvironment: [String: String] = [:], launchSignIn: @escaping (ClaudeCodeLogin) async throws -> Int32 = ClaudeCodeTerminal.signIn) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try LekonStore.open(databaseURL: directory.appendingPathComponent("db.sqlite"), origin: "tests")
        let log = directory.appendingPathComponent("fake-agent.log")
        let directory = directory
        self.store = store
        self.log = log
        runtime = SuggestionsRuntime(store: { store }, configuration: { preferences in
            var configuration = SuggestionsRuntime.defaultConfiguration(preferences)
            configuration.binaryOverride = preferences.pathOverride ?? binary
            configuration.workingDirectory = directory.appendingPathComponent("agent")
            configuration.environment.merge(["FAKE_AGENT_SCENARIO": scenario, "FAKE_AGENT_LOG": log.path, "FAKE_AGENT_STATE": directory.appendingPathComponent("marker").path]) { $1 }
            configuration.environment.merge(extraEnvironment) { $1 }
            return configuration
        }, launchSignIn: launchSignIn)
    }

    func lines() -> [SpawnLine] {
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(SpawnLine.self, from: Data($0.utf8)) }
    }

    private func spawns() -> [SpawnLine] { lines().filter { $0.event == "spawn" } }

    func alivePids() -> Set<Int32> { Set(spawns().map(\.pid).filter { kill($0, 0) == 0 }) }

    func spawnedArguments() -> [[String]] { spawns().compactMap(\.arguments) }

    func spawnedModels() -> [String] {
        spawns().compactMap { line in line.arguments.flatMap { arguments in arguments.firstIndex { $0 == "--model" || $0 == "-m" }.map { arguments[$0 + 1] } } }
    }
}

@MainActor private func eventually(_ timeout: Duration, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(25))
    }
    return condition()
}

private func on(_ workers: Int = 3) -> SuggestionsPreferences { SuggestionsPreferences(choice: .claudeCode, pathOverride: nil, maxWorkers: workers) }

@Suite(.serialized) @MainActor struct SuggestionsRuntimeTests {
    @Test func turningOnReportsReadyAndKeepsASpare() async throws {
        let rig = try Rig()
        await rig.runtime.apply(on())
        #expect(rig.runtime.availability == .ready(fakeAgent, version: "2.1.400"))
        #expect(await eventually(.seconds(3)) { !rig.alivePids().isEmpty })
        await rig.runtime.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3))
    }

    @Test func theModelChosenInSettingsIsTheModelTheAgentRunsWith() async throws {
        let rig = try Rig()
        let settings = defaults()
        settings.set(true, forKey: SuggestionsPreferences.noticeKey(.claudeCode))
        settings.set(SuggestionsChoice.claudeCode.rawValue, forKey: SuggestionsPreferences.choiceKey)
        settings.set("sonnet", forKey: SuggestionsPreferences.modelKey(.claudeCode))
        await rig.runtime.apply(.load(from: settings))
        #expect(await eventually(.seconds(3)) { rig.spawnedModels() == ["sonnet"] })
        settings.set("", forKey: SuggestionsPreferences.modelKey(.claudeCode))
        await rig.runtime.apply(.load(from: settings))
        #expect(await eventually(.seconds(3)) { rig.spawnedModels() == ["sonnet", "haiku"] })
        await rig.runtime.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3))
    }

    @Test func theCodexModelChosenInSettingsIsTheModelCodexRunsWith() async throws {
        let rig = try Rig()
        let settings = defaults()
        settings.set(true, forKey: SuggestionsPreferences.noticeKey(.codex))
        settings.set(SuggestionsChoice.codex.rawValue, forKey: SuggestionsPreferences.choiceKey)
        settings.set("gpt-6.2-sol", forKey: SuggestionsPreferences.modelKey(.codex))
        settings.set("sonnet", forKey: SuggestionsPreferences.modelKey(.claudeCode))
        await rig.runtime.apply(.load(from: settings))
        #expect(await eventually(.seconds(3)) { rig.spawnedModels() == ["gpt-6.2-sol"] })
        #expect(rig.spawnedArguments().first?.first == "exec")
        await rig.runtime.signInToClaudeCode()
        #expect(rig.lines().allSatisfy { $0.event != "status" && $0.event != "login" })
        await rig.runtime.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3))
    }

    @Test func offStopsTheSpareWithinASecondAndEnqueuesNothing() async throws {
        let rig = try Rig()
        let task = try rig.store.capture(Capture(title: "call dentist"))
        await rig.runtime.apply(on())
        #expect(await eventually(.seconds(3)) { !rig.alivePids().isEmpty })
        let started = ContinuousClock.now
        await rig.runtime.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3))
        #expect(await eventually(.seconds(1)) { rig.alivePids().isEmpty })
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(rig.runtime.availability == nil)
        await rig.runtime.enqueue(task.id)
        try await Task.sleep(for: .milliseconds(300))
        #expect(rig.alivePids().isEmpty)
        #expect(try rig.store.pendingProposals().isEmpty)
    }

    @Test func testButtonShowsTheProposedTitleAndTime() async throws {
        let rig = try Rig()
        await rig.runtime.apply(on())
        await rig.runtime.runTest()
        guard case .proposed(let title, let seconds) = rig.runtime.test else { Issue.record("got \(rig.runtime.test)"); return }
        #expect(title == "Do: \(SuggestionsRuntime.sample)")
        #expect(seconds > 0 && seconds < 5)
        await rig.runtime.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3))
    }

    @Test func signedOutAgentShowsTheSignInInstruction() async throws {
        let rig = try Rig(scenario: "not_signed_in")
        await rig.runtime.apply(on())
        await rig.runtime.runTest()
        #expect(rig.runtime.test == .failed("Sign in to Claude Code, then press Test."))
        #expect(await eventually(.seconds(2)) { rig.runtime.availability == .notSignedIn })
        await rig.runtime.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3))
    }

    @Test func signInUsesTheSelectedBinaryAndProfileAndRechecksWithoutTest() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-login-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let selected = directory.appendingPathComponent("claude's CLI $(touch stray);&=x")
        let home = directory.appendingPathComponent("test user's home")
        try FileManager.default.copyItem(at: fakeAgent, to: selected)
        let rig = try Rig(extraEnvironment: [
            "HOME": home.path,
            "FAKE_AGENT_AUTH_STATE": directory.appendingPathComponent("authenticated").path
        ], launchSignIn: runSignInScript)
        var preferences = on()
        preferences.pathOverride = selected
        preferences.model = "sonnet"
        await rig.runtime.apply(preferences)
        #expect(rig.runtime.availability == .notSignedIn)
        #expect(rig.lines().map(\.event) == ["status"])

        let signIn = Task { await rig.runtime.signInToClaudeCode() }
        #expect(await eventually(.seconds(2)) { rig.runtime.isSigningIn })
        await rig.runtime.signInToClaudeCode()
        await signIn.value
        #expect(rig.runtime.availability == .ready(selected, version: "2.1.400"))
        #expect(rig.runtime.test == .idle && rig.runtime.signInMessage == nil)
        let auth = rig.lines().filter { $0.event == "status" || $0.event == "login" }
        #expect(auth.map(\.event) == ["status", "login", "status"])
        for entry in auth {
            #expect(entry.executable == selected.path)
            #expect(entry.home == home.path)
            let cwd = try #require(entry.cwd)
            #expect(URL(fileURLWithPath: cwd).resolvingSymlinksInPath() == rig.directory.appendingPathComponent("agent").resolvingSymlinksInPath())
            #expect(entry.environment?.contains("CLAUDE_CONFIG_DIR") == false)
            #expect(entry.environment?.contains("CLAUDE_CODE_OAUTH_TOKEN") == false)
        }
        #expect(!FileManager.default.fileExists(atPath: rig.directory.appendingPathComponent("agent/stray").path))
        #expect(await eventually(.seconds(3)) { rig.spawnedModels() == ["sonnet"] })
        await rig.runtime.shutdown()
    }

    @Test(arguments: [
        (130, "Sign-in canceled."),
        (1, "Claude Code sign-in did not complete. See Terminal for details."),
        (0, "Claude Code is still signed out. Try signing in again or press Test to recheck.")
    ])
    func signInCancellationFailureAndUnchangedStatusRemainRetryable(exit: Int, message: String) async throws {
        let rig = try Rig(scenario: "not_signed_in", extraEnvironment: ["FAKE_AGENT_LOGIN_EXIT": String(exit)], launchSignIn: runSignInScript)
        await rig.runtime.apply(on())
        await rig.runtime.signInToClaudeCode()
        #expect(rig.runtime.availability == .notSignedIn)
        #expect(rig.runtime.signInMessage == message)
        #expect(!rig.runtime.isSigningIn)
        await rig.runtime.shutdown()
    }

    @Test func terminalLaunchFailureLeavesSignInAvailable() async throws {
        let rig = try Rig(scenario: "not_signed_in", launchSignIn: { login in
            try await ClaudeCodeTerminal.signIn(login) { _ in throw ClaudeCodeTerminal.LaunchError.terminalUnavailable }
        })
        await rig.runtime.apply(on())
        await rig.runtime.signInToClaudeCode()
        #expect(rig.runtime.availability == .notSignedIn)
        #expect(rig.runtime.signInMessage == "Could not start Claude Code sign-in in Terminal.")
        #expect(!rig.runtime.isSigningIn)
        await rig.runtime.shutdown()
    }

    @Test func removingTheSelectedBinaryBeforeSignInShowsNotInstalled() async throws {
        let rig = try Rig(scenario: "not_signed_in", launchSignIn: { _ in
            Issue.record("Terminal should not open for a missing CLI")
            return 1
        })
        let selected = rig.directory.appendingPathComponent("selected-claude")
        try FileManager.default.copyItem(at: fakeAgent, to: selected)
        var preferences = on()
        preferences.pathOverride = selected
        await rig.runtime.apply(preferences)
        #expect(rig.runtime.availability == .notSignedIn)
        try FileManager.default.removeItem(at: selected)
        await rig.runtime.signInToClaudeCode()
        #expect(rig.runtime.availability == .notInstalled)
        await rig.runtime.shutdown()
    }

    private func runSignInScript(_ login: ClaudeCodeLogin) async throws -> Int32 {
        try await ClaudeCodeTerminal.signIn(login) { script in
            // Run the same .command file outside Terminal, with synthetic shell-only values.
            try await Task.sleep(for: .milliseconds(75))
            _ = try await AgentBinary.capture(script, [], environment: [
                "HOME": "/wrong-home",
                "CLAUDE_CONFIG_DIR": "/wrong-profile",
                "CLAUDE_CODE_OAUTH_TOKEN": "fake-shell-token"
            ], timeout: .seconds(3))
        }
    }

    @Test func missingBinaryIsNotInstalledAndStartsNoProcess() async throws {
        let rig = try Rig()
        let runtime = SuggestionsRuntime(store: { rig.store }, configuration: { _ in
            ProposalEngine.Configuration(binaryOverride: URL(fileURLWithPath: "/nonexistent/claude"), workingDirectory: rig.directory.appendingPathComponent("agent"))
        })
        await runtime.apply(on())
        #expect(runtime.availability == .notInstalled)
        #expect(rig.alivePids().isEmpty)
        await runtime.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3))
    }

    @Test func workerCapChangesLive() async throws {
        let rig = try Rig()
        await rig.runtime.apply(on(3))
        #expect(await rig.runtime.workerCap() == 3)
        await rig.runtime.setMaxWorkers(5)
        #expect(await rig.runtime.workerCap() == 5)
        await rig.runtime.setMaxWorkers(9)
        #expect(await rig.runtime.workerCap() == 5)
        await rig.runtime.setMaxWorkers(0)
        #expect(await rig.runtime.workerCap() == 1)
        await rig.runtime.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3))
    }
    @Test func testRecoversAfterTheUserSignsIn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-wrapper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let flag = directory.appendingPathComponent("signed-out")
        FileManager.default.createFile(atPath: flag.path, contents: nil)
        let wrapper = directory.appendingPathComponent("claude")
        try "#!/bin/bash\nif [ -f \"\(flag.path)\" ]; then export FAKE_AGENT_SCENARIO=not_signed_in; else export FAKE_AGENT_SCENARIO=ok; fi\nexec \"\(fakeAgent.path)\" \"$@\"\n".write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let rig = try Rig(binary: wrapper)
        await rig.runtime.apply(on())
        await rig.runtime.runTest()
        #expect(rig.runtime.test == .failed("Sign in to Claude Code, then press Test."))
        try FileManager.default.removeItem(at: flag)
        await rig.runtime.runTest()
        guard case .proposed = rig.runtime.test else { Issue.record("got \(rig.runtime.test)"); return }
        #expect(rig.runtime.availability == .ready(wrapper, version: "2.1.400"))
        await rig.runtime.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3))
    }

    @Test func testRecoversAfterTheBinaryIsInstalled() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("claude")
        let rig = try Rig(binary: target)
        await rig.runtime.apply(on())
        #expect(rig.runtime.availability == .notInstalled)
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: fakeAgent)
        await rig.runtime.runTest()
        guard case .proposed = rig.runtime.test else { Issue.record("got \(rig.runtime.test)"); return }
        await rig.runtime.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3))
    }

    @Test func aCapEditDuringReconfigurationReachesTheReplacementEngine() async throws {
        let rig = try Rig()
        await rig.runtime.apply(on(1))
        let reapplying = Task { await rig.runtime.apply(on(1)) }
        await Task.yield()
        await rig.runtime.setMaxWorkers(5)
        await reapplying.value
        #expect(await rig.runtime.workerCap() == 5)
        await rig.runtime.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3))
    }

    @Test func shutdownLeavesNoAgentChildDuringARequest() async throws {
        let rig = try Rig(scenario: "slow")
        await rig.runtime.apply(on())
        let testing = Task { await rig.runtime.runTest() }
        #expect(await eventually(.seconds(3)) { rig.runtime.test == .running && rig.alivePids().count >= 2 })
        let started = ContinuousClock.now
        await rig.runtime.shutdown()
        #expect(await eventually(.seconds(1)) { rig.alivePids().isEmpty })
        #expect(ContinuousClock.now - started < .seconds(2))
        await testing.value
    }

    @Test(arguments: ["0", "1"]) func noChildIsAliveAtTheQuitDeadline(ignoreSignals: String) async throws {
        let rig = try Rig(scenario: "slow", extraEnvironment: ["FAKE_AGENT_IGNORE_SIGNALS": ignoreSignals])
        await rig.runtime.apply(on())
        let testing = Task { await rig.runtime.runTest() }
        #expect(await eventually(.seconds(3)) { rig.runtime.test == .running && rig.alivePids().count >= 2 })
        let shutting = Task { await rig.runtime.shutdown() }
        try await Task.sleep(for: .seconds(1))
        rig.runtime.killAllNow()
        #expect(await eventually(.milliseconds(300)) { rig.alivePids().isEmpty })
        await shutting.value
        await testing.value
    }

    @Test func killAllNowReachesAnEngineThatIsStillStopping() async throws {
        let rig = try Rig(scenario: "slow", extraEnvironment: ["FAKE_AGENT_IGNORE_SIGNALS": "1"])
        await rig.runtime.apply(on())
        #expect(await eventually(.seconds(3)) { rig.alivePids().count >= 1 })
        let off = Task { await rig.runtime.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3)) }
        await Task.yield()
        rig.runtime.killAllNow()
        #expect(await eventually(.milliseconds(300)) { rig.alivePids().isEmpty })
        await off.value
    }
}
