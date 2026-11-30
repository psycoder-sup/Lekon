import Darwin
import Foundation
import Testing
@testable import LekonAgent
import LekonCore

private let fakeAgent = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/fake-agent")

private func launch(_ scenario: String) throws -> ClaudeCodeSession {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-session-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var environment = AgentEnvironment.child(from: ProcessInfo.processInfo.environment)
    environment["FAKE_AGENT_SCENARIO"] = scenario
    return try ClaudeCodeSession.launch(AgentLaunch(executable: fakeAgent, arguments: [], workingDirectory: directory, environment: environment)) { _ in }
}

private func request(_ title: String) -> String {
    "Clarify.\n" + String(decoding: try! JSONSerialization.data(withJSONObject: ["item": ["title": title]]), as: UTF8.self)
}

@Suite(.serialized) struct ProposalEngineSessionTests {
    @Test func aLargeRequestToAStalledChildStillTimesOut() async throws {
        let session = try launch("no_read")
        let started = ContinuousClock.now
        let result = await session.run(String(repeating: "x", count: 1 << 20), timeout: .milliseconds(300))
        #expect(result.outcome == .timedOut)
        #expect(ContinuousClock.now - started < .seconds(1))
        let pid = session.processIdentifier
        await session.terminate()
        #expect(kill(pid, 0) != 0)
    }

    @Test func aCancelThatArrivesBeforeTheRunIsHonored() async throws {
        let session = try launch("ok")
        await session.cancel()
        let result = await session.run(request("buy milk"), timeout: .seconds(5))
        #expect(result.outcome == .cancelled)
        await session.terminate()
    }

    @Test func theChildEnvironmentIsBuiltFromAnAllowlist() {
        let parent = ["HOME": "/Users/me", "USER": "me", "LOGNAME": "me", "SHELL": "/bin/zsh", "TMPDIR": "/tmp/x", "LANG": "en_US.UTF-8", "LC_ALL": "C", "PATH": "/evil/bin", "CLAUDE_CODE_OAUTH_TOKEN": "canary", "ANTHROPIC_API_KEY": "canary", "AWS_PROFILE": "canary", "GITHUB_TOKEN": "canary"]
        let child = AgentEnvironment.child(from: parent)
        #expect(Set(child.keys) == ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "PATH"])
        #expect(child["PATH"] == "/Users/me/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin")
        #expect(AgentEnvironment.withoutSecrets(["ANTHROPIC_BASE_URL": "x", "CLAUDE_CODE_OAUTH_TOKEN": "x", "AWS_REGION": "x", "FAKE_AGENT_SCENARIO": "ok"]) == ["FAKE_AGENT_SCENARIO": "ok"])
    }

    @Test func aRateLimitIsRetriedThreeTimesWithGrowingDelaysThenAsked() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-session-tests-\(UUID().uuidString)")
        let log = directory.appendingPathComponent("fake-agent.log")
        let store = try LekonStore.open(databaseURL: directory.appendingPathComponent("db.sqlite"), origin: "tests")
        var configuration = ProposalEngine.Configuration(binaryOverride: fakeAgent, workingDirectory: directory.appendingPathComponent("agent"))
        configuration.environment.merge(["FAKE_AGENT_SCENARIO": "rate_limited", "FAKE_AGENT_RETRY_SECONDS": "-100", "FAKE_AGENT_LOG": log.path]) { $1 }
        configuration.maxWorkers = 1
        configuration.rateLimitBackoff = .milliseconds(200)
        let engine = ProposalEngine(store: store, configuration: configuration)
        let task = try store.capture(Capture(title: "call dentist"))
        await engine.start()
        await engine.enqueue(task.id)
        let deadline = ContinuousClock.now + .seconds(10)
        while try store.pendingProposals().isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        await engine.stop()
        let body = try store.proposal(forTask: task.id)?.body
        #expect(body == .question("Claude Code's usage limit was reached. What should this item become?"))
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        let starts = text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }.filter { $0["event"] as? String == "start" }.compactMap { $0["time"] as? Double }
        #expect(starts.count == 4)
        let gaps = zip(starts.dropFirst(), starts).map { $0 - $1 }
        #expect(gaps.count == 3)
        #expect(zip(gaps.dropFirst(), gaps).allSatisfy { $0 > $1 })
        #expect(gaps.first.map { $0 >= 0.2 } == true)
    }

    @Test func aMissingUserAndLognameComeFromTheAccountDatabase() throws {
        let account = try #require(getpwuid(getuid()).map { String(cString: $0.pointee.pw_name) })
        let child = AgentEnvironment.child(from: ["HOME": "/Users/me"])
        #expect(child["USER"] == account)
        #expect(child["LOGNAME"] == account)
        #expect(AgentEnvironment.child(from: ["HOME": "/Users/me", "USER": "someone"])["USER"] == "someone")
    }

    @Test func aBarRateLimitWaitsNoLongerThanTheCap() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-session-tests-\(UUID().uuidString)")
        let store = try LekonStore.open(databaseURL: directory.appendingPathComponent("db.sqlite"), origin: "tests")
        var configuration = ProposalEngine.Configuration(binaryOverride: fakeAgent, workingDirectory: directory.appendingPathComponent("agent"))
        configuration.environment.merge(["FAKE_AGENT_SCENARIO": "rate_limited", "FAKE_AGENT_RETRY_SECONDS": "86400", "FAKE_AGENT_STATE": ""]) { $1 }
        configuration.rateLimitBackoff = .milliseconds(100)
        configuration.rateLimitMaxWait = .seconds(1)
        let engine = ProposalEngine(store: store, configuration: configuration)
        await engine.start()
        do {
            _ = try await engine.suggest(draft: "buy milk")
            Issue.record("A rate-limited draft must throw.")
        } catch ProposalEngine.SuggestError.rateLimited(let until) {
            #expect(until.timeIntervalSinceNow <= 1.1)
        }
        let task = try store.capture(Capture(title: "call dentist"))
        await engine.enqueue(task.id)
        let deadline = ContinuousClock.now + .seconds(8)
        while try store.pendingProposals().isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        await engine.stop()
        #expect(try store.proposal(forTask: task.id)?.body == .question("Claude Code's usage limit was reached. What should this item become?"))
    }

    @Test func theProbeRefusesTheRealDatabaseByFileIdentity() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-home-\(UUID().uuidString)")
        let folder = home.appendingPathComponent("Library/Application Support/Lekon")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let real = folder.appendingPathComponent("lekon.sqlite")
        try Data("real".utf8).write(to: real)
        let hardLink = home.appendingPathComponent("link.sqlite")
        try FileManager.default.linkItem(at: real, to: hardLink)
        let caseVariant = home.appendingPathComponent("Library/Application Support/LEKON/Lekon.SQLITE")
        #expect(throws: (any Error).self) { try ProbeDatabase.url(real.path, home: home) }
        #expect(throws: (any Error).self) { try ProbeDatabase.url(hardLink.path, home: home) }
        #expect(throws: (any Error).self) { try ProbeDatabase.url(caseVariant.path, home: home) }
        let temp = home.appendingPathComponent("probe.sqlite")
        #expect(try ProbeDatabase.url(temp.path, home: home).lastPathComponent == "probe.sqlite")
    }

    private func classify(_ lines: [String]) -> SessionOutcome? {
        var reader = StreamReader(signedOutPatterns: AgentManifest.bundled.backend(.claudeCode)!.signedOutPatterns)
        var outcome: SessionOutcome?
        for line in lines { if let event = StreamEvent.parse(Data(line.utf8)), let next = reader.consume(event) { outcome = next } }
        return outcome
    }

    private func isFailed(_ outcome: SessionOutcome?) -> Bool { if case .failed = outcome { true } else { false } }

    @Test func unrelatedErrorsAreNotTreatedAsASignOut() {
        let unrelated = [
            #"{"type":"result","is_error":true,"api_error_status":500,"result":"API Error: 500 request expired, retry the request"}"#,
            #"{"type":"result","is_error":true,"result":"API Error: 500 {\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"Internal server error\"},\"request_id\":\"req_011CW401pQx\"}"}"#,
            #"{"type":"result","is_error":true,"result":"prompt cache entry expired"}"#,
            #"{"type":"result","is_error":true,"result":"Request timed out after 140123401 ms"}"#,
            #"{"type":"result","is_error":true,"result":"API Error: 403 Unauthorized region for this model"}"#,
        ]
        for line in unrelated { #expect(isFailed(classify([line])), "\(line)") }
        let usage = classify([
            #"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1794472800}}"#,
            #"{"type":"result","is_error":true,"result":"Claude AI usage limit reached. Your OAuth plan resets at 3pm; run /login to switch accounts"}"#,
        ])
        #expect(usage == .rateLimited(resetsAt: Date(timeIntervalSince1970: 1794472800)))
    }

    @Test func authFailuresAreTreatedAsASignOut() {
        #expect(classify([#"{"type":"result","is_error":true,"api_error_status":401,"result":"Authentication required"}"#]) == .notSignedIn)
        #expect(classify([#"{"type":"result","is_error":true,"api_error_status":401,"result":"API Error"}"#]) == .notSignedIn)
        #expect(classify([#"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["OAuth session expired"]}"#]) == .notSignedIn)
        #expect(classify([#"{"type":"result","is_error":true,"result":"Failed to authenticate: OAuth session expired and could not be refreshed"}"#]) == .notSignedIn)
        #expect(classify([#"{"type":"result","is_error":true,"result":"Not logged in · Please run /login"}"#]) == .notSignedIn)
    }

    @Test func aServerErrorMentioningExpiryKeepsTheEngineReady() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-session-tests-\(UUID().uuidString)")
        let store = try LekonStore.open(databaseURL: directory.appendingPathComponent("db.sqlite"), origin: "tests")
        var configuration = ProposalEngine.Configuration(binaryOverride: fakeAgent, workingDirectory: directory.appendingPathComponent("agent"))
        configuration.environment.merge(["FAKE_AGENT_SCENARIO": "error", "FAKE_AGENT_RESULT": #"{"type":"result","is_error":true,"api_error_status":500,"result":"API Error: 500 request expired, request id req_011CW401pQx"}"#]) { $1 }
        let engine = ProposalEngine(store: store, configuration: configuration)
        let task = try store.capture(Capture(title: "call dentist"))
        await engine.start()
        await engine.enqueue(task.id)
        let deadline = ContinuousClock.now + .seconds(5)
        while try store.pendingProposals().isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let availability = await engine.availability
        await engine.stop()
        #expect(availability == .ready(fakeAgent, version: "2.1.400"))
        #expect(isQuestionBody(try store.proposal(forTask: task.id)?.body))
    }

    private func isQuestionBody(_ body: ProposalBody?) -> Bool { if case .question = body { true } else { false } }

    @Test func theProbeRejectsNegativeAndNonFiniteNumbersBeforeAnyInference() throws {
        let probe = Bundle(for: ProbeLocator.self).bundleURL.deletingLastPathComponent().appendingPathComponent("LekonAgentProbe")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-probe-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let log = directory.appendingPathComponent("fake-agent.log")
        let cases: [[String]] = [["--linger", "-1"], ["--linger", "nan"], ["--warm-seconds", "-5"], ["--max-workers", "inf"], ["--backlog", "-3"]]
        for extra in cases {
            let process = Process()
            process.executableURL = probe
            process.arguments = ["bench", "--db", directory.appendingPathComponent("db-\(UUID().uuidString).sqlite").path, "--backlog", "1", "--warm-seconds", "0"] + extra
            process.environment = ["HOME": NSHomeDirectory(), "LEKON_AGENT_BINARY": fakeAgent.path, "FAKE_AGENT_LOG": log.path, "PATH": "/usr/bin:/bin"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationReason == .exit && process.terminationStatus == 2, "\(extra)")
        }
        #expect(!FileManager.default.fileExists(atPath: log.path))
    }
}

private final class ProbeLocator {}
