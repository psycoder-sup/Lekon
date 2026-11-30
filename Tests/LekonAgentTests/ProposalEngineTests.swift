import Darwin
import Foundation
import Testing
import LekonAgent
import LekonCore

private let fakeAgent = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/fake-agent")

private struct LogLine: Decodable {
    var event: String
    var pid: Int32
    var time: Double
    var title: String?
    var arguments: [String]?
    var cwd: String?
    var at: Double?
    var environment: [String]?
    var codexHome: String?
    var helper: Int32?
}

private struct Harness {
    let directory: URL
    let store: LekonStore
    let engine: ProposalEngine
    let workingDirectory: URL
    private let log: URL

    init(scenario: String = "ok", maxWorkers: Int = 3, timeout: Duration = .seconds(15), idleExit: Duration = .seconds(30), environment: [String: String] = [:], binary: URL = fakeAgent, kind: AgentKind = .claudeCode, model: String? = nil) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-agent-tests-\(UUID().uuidString)")
        log = directory.appendingPathComponent("fake-agent.log")
        workingDirectory = directory.appendingPathComponent("agent")
        store = try LekonStore.open(databaseURL: directory.appendingPathComponent("db.sqlite"), origin: "tests")
        var configuration = ProposalEngine.Configuration(binaryOverride: binary, workingDirectory: workingDirectory)
        configuration.environment.merge(["FAKE_AGENT_SCENARIO": scenario, "FAKE_AGENT_LOG": log.path, "FAKE_AGENT_STATE": directory.appendingPathComponent("marker").path]) { $1 }
        configuration.environment.merge(environment) { $1 }
        configuration.maxWorkers = maxWorkers
        configuration.requestTimeout = timeout
        configuration.idleExit = idleExit
        configuration.kind = kind
        configuration.model = model
        engine = ProposalEngine(store: store, configuration: configuration)
    }

    func lines(_ event: String) -> [LogLine] {
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(LogLine.self, from: Data($0.utf8)) }.filter { $0.event == event }
    }

    func alivePids() -> Set<Int32> { Set(lines("spawn").map(\.pid).filter { kill($0, 0) == 0 }) }

    func capture(_ titles: String...) throws -> [LekonTask] { try titles.map { try store.capture(Capture(title: $0)) } }

    func stored(_ count: Int, within timeout: Duration = .seconds(10)) async throws -> [Proposal] {
        _ = try await eventually(timeout) { try store.pendingProposals().count >= count }
        return try store.pendingProposals()
    }
}

private func eventually(_ timeout: Duration = .seconds(10), _ condition: () async throws -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try await condition() { return true }
        try await Task.sleep(for: .milliseconds(50))
    }
    return try await condition()
}

private func peakConcurrency(starts: [LogLine], ends: [LogLine]) -> Int {
    let edges = starts.map { ($0.time, 1) } + ends.map { ($0.time, -1) }
    var current = 0, peak = 0
    for edge in edges.sorted(by: { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }) {
        current += edge.1
        peak = max(peak, current)
    }
    return peak
}

private func isQuestion(_ body: ProposalBody?) -> Bool { if case .question = body { true } else { false } }
private func isClarify(_ body: ProposalBody?) -> Bool { if case .clarify = body { true } else { false } }

@Suite(.serialized) struct ProposalEngineTests {
    @Test func validProposalIsStored() async throws {
        let harness = try Harness()
        let task = try harness.capture("call dentist")[0]
        #expect(await harness.engine.start() == .ready(fakeAgent, version: "2.1.400"))
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1)
        await harness.engine.stop()
        #expect(stored.count == 1)
        #expect(stored.first?.taskId == task.id)
        #expect(stored.first?.agent == .claudeCode)
        #expect(stored.first?.model == "fake-haiku")
        #expect(stored.first?.body == .clarify(ProposedClarification(title: "Do: call dentist", disposition: .nextAction(today: false), contexts: [.create(label: "phone")], due: "2026-11-20", estimateMinutes: 15)))
    }

    @Test func enqueueAfterAProposalIsStoredDoesNotAskAgain() async throws {
        let harness = try Harness()
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1)
        await harness.engine.enqueue(task.id)
        try await Task.sleep(for: .seconds(1))
        await harness.engine.stop()
        #expect(harness.lines("start").count == 1)
        #expect(try harness.store.proposal(forTask: task.id) == stored.first)
    }

    @Test func enqueueAfterADismissIsNotProposedAgain() async throws {
        let harness = try Harness()
        let task = try harness.capture("maybe gym")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1)
        try harness.store.dismiss(proposalId: stored[0].id)
        await harness.engine.enqueue(task.id)
        try await Task.sleep(for: .seconds(1))
        await harness.engine.stop()
        #expect(harness.lines("start").count == 1)
        #expect(try harness.store.pendingProposals().isEmpty)
    }

    @Test func twoEnginesOnOneDatabaseNeverRecreateADismissedProposal() async throws {
        let slow = try Harness(environment: ["FAKE_AGENT_DELAY": "1.5"])
        var fastConfiguration = ProposalEngine.Configuration(binaryOverride: fakeAgent, workingDirectory: slow.directory.appendingPathComponent("agent-fast"))
        fastConfiguration.environment.merge(["FAKE_AGENT_SCENARIO": "ok", "FAKE_AGENT_DELAY": "0.05", "FAKE_AGENT_LOG": slow.directory.appendingPathComponent("fast.log").path]) { $1 }
        let fast = ProposalEngine(store: slow.store, configuration: fastConfiguration)
        let task = try slow.capture("maybe gym")[0]
        await slow.engine.start(); await fast.start()
        await slow.engine.enqueue(task.id)
        try await Task.sleep(for: .milliseconds(300))
        await fast.enqueue(task.id)
        let stored = try await slow.stored(1)
        try slow.store.dismiss(proposalId: stored[0].id)
        try await Task.sleep(for: .seconds(2))
        await slow.engine.stop(); await fast.stop()
        #expect(try slow.store.pendingProposals().isEmpty)
        #expect(try slow.store.needsProposal(taskId: task.id) == false)
    }

    @Test func anEditedItemWhoseProposalWentStaleIsAskedAgain() async throws {
        let harness = try Harness()
        let tasks = try harness.capture("call dentist", "scrap")
        await harness.engine.start()
        await harness.engine.enqueue(tasks[0].id)
        let first = try await harness.stored(1)
        _ = try harness.store.merge(tasks[1].id, into: tasks[0].id)
        await harness.engine.enqueue(tasks[0].id)
        _ = try await eventually { try harness.store.proposal(forTask: tasks[0].id).map { $0.id != first[0].id } ?? false }
        await harness.engine.stop()
        #expect(harness.lines("start").count == 2)
    }

    @Test func malformedOutputIsStoredAsQuestion() async throws {
        let harness = try Harness(scenario: "malformed")
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1)
        await harness.engine.stop()
        #expect(isQuestion(stored.first?.body))
    }

    @Test func timeoutIsStoredAsQuestionAndKillsTheProcess() async throws {
        let harness = try Harness(scenario: "slow", timeout: .seconds(1))
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        let started = ContinuousClock.now
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1)
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(isQuestion(stored.first?.body))
        let slowPid = try #require(harness.lines("start").first?.pid)
        #expect(try await eventually(.seconds(3)) { kill(slowPid, 0) != 0 })
        await harness.engine.stop()
        #expect(harness.alivePids().isEmpty)
    }

    @Test func notSignedInIsReportedAsAvailability() async throws {
        let harness = try Harness(scenario: "not_signed_in")
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        #expect(try await eventually { await harness.engine.availability == .notSignedIn })
        #expect(try harness.store.pendingProposals().isEmpty)
        #expect(await harness.engine.snapshot().queued == 1)
        await harness.engine.stop()
    }

    @Test func crashIsFollowedByAFreshSpare() async throws {
        let harness = try Harness(scenario: "crash")
        let tasks = try harness.capture("call dentist", "buy milk")
        await harness.engine.start()
        await harness.engine.enqueue(tasks[0].id)
        let first = try await harness.stored(1)
        #expect(isQuestion(first.first?.body))
        await harness.engine.enqueue(tasks[1].id)
        _ = try await harness.stored(2)
        await harness.engine.stop()
        #expect(isClarify(try harness.store.proposal(forTask: tasks[1].id)?.body))
        let starts = harness.lines("start")
        #expect(starts.count == 2)
        #expect(Set(starts.map(\.pid)).count == 2)
    }

    @Test func aTaskQueuedTwiceIsAskedOnce() async throws {
        let harness = try Harness(maxWorkers: 1, environment: ["FAKE_AGENT_DELAY": "0.5"])
        let tasks = try harness.capture("call dentist", "buy milk")
        await harness.engine.start()
        await harness.engine.enqueue(tasks[0].id)
        await harness.engine.enqueue(tasks[0].id)
        await harness.engine.enqueue(tasks[1].id)
        await harness.engine.enqueue(tasks[1].id)
        _ = try await harness.stored(2)
        try await Task.sleep(for: .seconds(1))
        await harness.engine.stop()
        #expect(harness.lines("start").map(\.title) == ["call dentist", "buy milk"])
        #expect(try harness.store.pendingProposals().count == 2)
    }

    @Test func atMostMaxWorkersRequestsRunWithTwentyQueued() async throws {
        let harness = try Harness(maxWorkers: 3, environment: ["FAKE_AGENT_DELAY": "0.3"])
        let tasks = try (1...20).map { try harness.store.capture(Capture(title: "item \($0)")) }
        await harness.engine.start()
        for task in tasks { await harness.engine.enqueue(task.id) }
        let stored = try await harness.stored(20, within: .seconds(30))
        await harness.engine.stop()
        #expect(stored.count == 20)
        #expect(stored.allSatisfy { isClarify($0.body) })
        #expect(peakConcurrency(starts: harness.lines("start"), ends: harness.lines("end")) == 3)
        #expect(Set(harness.lines("spawn").map(\.pid)).count >= 20)
    }

    @Test func aLoweredCapLetsInFlightWorkFinish() async throws {
        let harness = try Harness(maxWorkers: 3, environment: ["FAKE_AGENT_DELAY": "1"])
        let tasks = try (1...6).map { try harness.store.capture(Capture(title: "item \($0)")) }
        await harness.engine.start()
        for task in tasks { await harness.engine.enqueue(task.id) }
        #expect(try await eventually { harness.lines("start").count == 3 })
        await harness.engine.setMaxWorkers(1)
        let lowered = Date().timeIntervalSince1970
        let stored = try await harness.stored(6, within: .seconds(20))
        await harness.engine.stop()
        #expect(stored.count == 6)
        #expect(stored.allSatisfy { isClarify($0.body) })
        let starts = harness.lines("start"), ends = harness.lines("end")
        for start in starts where start.time > lowered {
            let running = starts.filter { other in other.time <= start.time && !ends.contains { $0.pid == other.pid && $0.time < start.time } }
            #expect(running.count == 1)
        }
    }

    @Test func aBurstLeavesExactlyOneWarmSpare() async throws {
        let harness = try Harness(maxWorkers: 3, environment: ["FAKE_AGENT_DELAY": "0.2"])
        let tasks = try harness.capture("one", "two", "three")
        await harness.engine.start()
        for task in tasks { await harness.engine.enqueue(task.id) }
        _ = try await harness.stored(3)
        try await Task.sleep(for: .seconds(2))
        let snapshot = await harness.engine.snapshot()
        let alive = harness.alivePids().count
        await harness.engine.stop()
        #expect(snapshot.workers == 1)
        #expect(snapshot.idleWorkers == 1)
        #expect(alive == 1)
        #expect(try await eventually(.seconds(3)) { harness.alivePids().isEmpty })
    }

    @Test func aBarRequestIsServedWhileThePoolIsFull() async throws {
        let harness = try Harness(maxWorkers: 1, environment: ["FAKE_AGENT_DELAY": "2"])
        let tasks = try harness.capture("one", "two", "three")
        await harness.engine.start()
        for task in tasks { await harness.engine.enqueue(task.id) }
        let started = ContinuousClock.now
        let body = try await harness.engine.suggest(draft: "buy milk")
        let elapsed = ContinuousClock.now - started
        let storedWhenAnswered = try harness.store.pendingProposals().count
        await harness.engine.stop()
        #expect(body == .clarify(ProposedClarification(title: "Do: buy milk", disposition: .nextAction(today: false), contexts: [.create(label: "phone")], due: "2026-11-20", estimateMinutes: 15)))
        #expect(elapsed < .seconds(4))
        #expect(storedWhenAnswered <= 1)
    }

    @Test func aNewerDraftSupersedesTheOlderOne() async throws {
        let harness = try Harness(environment: ["FAKE_AGENT_DELAY": "1"])
        await harness.engine.start()
        let older = Task { try await harness.engine.suggest(draft: "buy mil") }
        #expect(try await eventually { harness.lines("start").count == 1 })
        let newer = try await harness.engine.suggest(draft: "buy milk")
        await #expect(throws: ProposalEngine.SuggestError.superseded) { try await older.value }
        await harness.engine.stop()
        #expect(isClarify(newer))
        #expect(try await eventually(.seconds(3)) { harness.alivePids().isEmpty })
    }

    @Test func aRateLimitedReplyIsRetriedAfterItsStatedDelay() async throws {
        let harness = try Harness(scenario: "rate_limited", environment: ["FAKE_AGENT_RETRY_SECONDS": "2"])
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1, within: .seconds(10))
        await harness.engine.stop()
        #expect(isClarify(stored.first?.body))
        let retryAt = try #require(harness.lines("retry_at").first?.at)
        let starts = harness.lines("start")
        #expect(starts.count == 2)
        #expect(starts.last.map { $0.time >= retryAt } == true)
    }

    @Test func theAgentRunsWithoutToolsOrMcpInTheAgentFolder() async throws {
        let harness = try Harness()
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        _ = try await harness.stored(1)
        await harness.engine.stop()
        let spawn = try #require(harness.lines("spawn").first)
        let arguments = try #require(spawn.arguments)
        func value(after flag: String) -> String? { arguments.firstIndex(of: flag).map { arguments[$0 + 1] } }
        #expect(value(after: "--tools") == "")
        #expect(value(after: "--setting-sources") == "")
        #expect(arguments.contains("--strict-mcp-config"))
        #expect(arguments.contains("--no-session-persistence"))
        #expect(value(after: "--json-schema") == ProposalRequest.schema)
        #expect(value(after: "--model") == "haiku")
        #expect(!arguments.contains { ["--bare", "--mcp-config", "--allowedTools", "--dangerously-skip-permissions"].contains($0) })
        #expect(spawn.cwd.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() } == harness.workingDirectory.resolvingSymlinksInPath())
        #expect(try FileManager.default.contentsOfDirectory(atPath: harness.workingDirectory.path).isEmpty)
    }

    @Test func aMissingOverrideIsNotInstalledAndStartsNothing() async throws {
        let harness = try Harness(binary: URL(fileURLWithPath: "/nonexistent/claude"))
        let task = try harness.capture("call dentist")[0]
        #expect(await harness.engine.start() == .notInstalled)
        await harness.engine.enqueue(task.id)
        try await Task.sleep(for: .milliseconds(500))
        await harness.engine.stop()
        #expect(harness.lines("spawn").isEmpty)
        #expect(try harness.store.pendingProposals().isEmpty)
    }

    @Test func anOldCliIsUnsupported() async throws {
        let harness = try Harness(environment: ["FAKE_AGENT_VERSION": "1.0.9"])
        #expect(await harness.engine.start() == .unsupportedVersion("1.0.9"))
        await harness.engine.stop()
        #expect(harness.lines("spawn").isEmpty)
    }

    @Test func theProposalEngineSchemaCoversEveryFieldTheValidatorReads() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-agent-tests-\(UUID().uuidString)")
        let store = try LekonStore.open(databaseURL: directory.appendingPathComponent("db.sqlite"), origin: "tests")
        let project = try store.saveProject(title: "Trip")
        let context = try store.saveContext(label: "phone")
        let request = try ProposalRequest(draft: "ask Mina about the hotel", store: store, now: Date(), timeZone: TimeZone(identifier: "Asia/Seoul")!)
        let schema = try #require(try JSONSerialization.jsonObject(with: Data(ProposalRequest.schema.utf8)) as? [String: Any])
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(Set(properties.keys) == ["v", "kind", "question", "title", "disposition", "today", "person", "reason", "project_id", "new_project", "context_ids", "new_contexts", "due", "estimate_minutes", "note"])
        func parse(_ object: [String: Any]) throws -> ProposalBody { request.validate(try JSONSerialization.data(withJSONObject: object)) }
        let waiting = try parse(["v": 1, "kind": "clarify", "title": "Ask Mina about the hotel", "disposition": "waiting_for", "person": "Mina", "project_id": project.id, "context_ids": [context.id], "new_contexts": ["errands"], "due": "2026-11-20", "estimate_minutes": 10, "note": "booked for two"])
        #expect(waiting == .clarify(ProposedClarification(title: "Ask Mina about the hotel", disposition: .waitingFor(person: "Mina"), project: .existing(id: project.id), contexts: [.existing(id: context.id), .create(label: "errands")], due: "2026-11-20", estimateMinutes: 10, note: "booked for two")))
        #expect(try parse(["kind": "clarify", "title": "Plan the trip", "disposition": "scheduled", "new_project": "Japan trip", "due": "2026-11-20"]) == .clarify(ProposedClarification(title: "Plan the trip", disposition: .scheduled, project: .create(title: "Japan trip"), due: "2026-11-20")))
        #expect(try parse(["kind": "clarify", "title": "Gym idea", "disposition": "drop", "reason": "not doing it"]) == .clarify(ProposedClarification(title: "Gym idea", disposition: .drop(reason: "not doing it"))))
        #expect(try parse(["kind": "question", "question": "Which hotel?"]) == .question("Which hotel?"))
        let titleCap = try #require((properties["title"] as? [String: Any])?["maxLength"] as? Int)
        #expect(isClarify(try parse(["kind": "clarify", "title": String(repeating: "a", count: titleCap), "disposition": "someday"])))
        #expect(isQuestion(try parse(["kind": "clarify", "title": String(repeating: "a", count: titleCap + 1), "disposition": "someday"])))
    }

    @Test func theProposalEngineRequestListsProjectsWithTheirNewestTasks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-agent-tests-\(UUID().uuidString)")
        let store = try LekonStore.open(databaseURL: directory.appendingPathComponent("db.sqlite"), origin: "tests")
        let project = try store.saveProject(title: "Q4 Planning")
        let context = try store.saveContext(label: "computer")
        for title in ["draft budget", "book room", "send agenda", "review slides"] {
            let task = try store.capture(Capture(title: title))
            _ = try store.clarify(task.id, as: Clarification(disposition: .nextAction, project: .existing(project.id), duplicates: .allow))
            Thread.sleep(forTimeInterval: 0.01)
        }
        let item = try store.capture(Capture(title: "send Q4 budget to Jun", notes: "before monday"))
        let request = try ProposalRequest(task: item, store: store, now: Date(), timeZone: TimeZone(identifier: "Asia/Seoul")!)
        #expect(request.projects == [ProposalRequest.ProjectContext(project: project, recentTaskTitles: ["review slides", "send agenda", "book room"])])
        #expect(request.contexts == [context])
        #expect(request.message.contains(#""title":"send Q4 budget to Jun""#))
        #expect(request.message.contains(#""time_zone":"Asia/Seoul""#))
    }

    @Test func theChildEnvironmentCarriesNoTokensOrUnlistedVariables() async throws {
        setenv("CLAUDE_CODE_OAUTH_TOKEN", "canary-oauth", 1)
        setenv("LEKON_TEST_CANARY_SECRET", "canary-secret", 1)
        defer { unsetenv("CLAUDE_CODE_OAUTH_TOKEN"); unsetenv("LEKON_TEST_CANARY_SECRET") }
        let harness = try Harness(environment: ["ANTHROPIC_API_KEY": "canary-key", "AWS_SECRET_ACCESS_KEY": "canary-aws"])
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        _ = try await harness.stored(1)
        await harness.engine.stop()
        let keys = Set(try #require(harness.lines("spawn").first?.environment))
        #expect(keys.isDisjoint(with: ["CLAUDE_CODE_OAUTH_TOKEN", "LEKON_TEST_CANARY_SECRET", "ANTHROPIC_API_KEY", "AWS_SECRET_ACCESS_KEY"]))
        #expect(keys.isSuperset(of: ["HOME", "PATH"]))
    }

    @Test func aChildThatNeverReadsItsInputStillTimesOut() async throws {
        let harness = try Harness(scenario: "no_read", timeout: .seconds(1))
        let task = try harness.store.capture(Capture(title: "call dentist", notes: String(repeating: "n", count: 200_000)))
        await harness.engine.start()
        let started = ContinuousClock.now
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1, within: .seconds(5))
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(isQuestion(stored.first?.body))
        await harness.engine.stop()
        #expect(try await eventually(.seconds(3)) { harness.alivePids().isEmpty })
    }

    @Test func aHelperThatHoldsThePipesNeitherHoldsASlotNorHangsStop() async throws {
        let harness = try Harness(scenario: "grandchild", maxWorkers: 1)
        let tasks = try harness.capture("one", "two")
        await harness.engine.start()
        await harness.engine.enqueue(tasks[0].id)
        _ = try await harness.stored(1)
        await harness.engine.enqueue(tasks[1].id)
        _ = try await harness.stored(2, within: .seconds(5))
        #expect(try harness.store.pendingProposals().count == 2)
        let started = ContinuousClock.now
        await harness.engine.stop()
        #expect(ContinuousClock.now - started < .seconds(3))
        let helpers = harness.lines("helper").compactMap(\.helper)
        #expect(!helpers.isEmpty)
        #expect(try await eventually(.seconds(3)) { helpers.allSatisfy { kill($0, 0) != 0 } && harness.alivePids().isEmpty })
    }

    @Test func aChildThatClosesItsPipesIsStillTimedOutAndKilled() async throws {
        let harness = try Harness(scenario: "close_pipes", timeout: .seconds(1))
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1, within: .seconds(5))
        #expect(isQuestion(stored.first?.body))
        let pid = try #require(harness.lines("start").first?.pid)
        #expect(try await eventually(.seconds(3)) { kill(pid, 0) != 0 })
        await harness.engine.stop()
    }

    @Test func aFloodedLineKillsTheChildAndStoresAQuestion() async throws {
        let harness = try Harness(scenario: "flood")
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1, within: .seconds(8))
        #expect(isQuestion(stored.first?.body))
        let pid = try #require(harness.lines("start").first?.pid)
        #expect(try await eventually(.seconds(3)) { kill(pid, 0) != 0 })
        await harness.engine.stop()
    }

    @Test func aWorkerThatDiesAtStartupBacksOffAndReportsFailure() async throws {
        let harness = try Harness(scenario: "exit_at_spawn", environment: ["FAKE_AGENT_STDERR": "unknown option --tools"])
        await harness.engine.start()
        try await Task.sleep(for: .seconds(6))
        let availability = await harness.engine.availability
        let spawns = harness.lines("spawn").count
        await harness.engine.stop()
        #expect(spawns <= 4)
        guard case .failed(let detail) = availability else {
            Issue.record("Expected a failed availability, got \(availability).")
            return
        }
        #expect(detail.contains("unknown option --tools"))
    }

    @Test func aLoginErrorAtStartupReportsNotSignedIn() async throws {
        let harness = try Harness(scenario: "exit_at_spawn", environment: ["FAKE_AGENT_STDERR": "Not logged in · Please run /login"])
        await harness.engine.start()
        #expect(try await eventually(.seconds(5)) { await harness.engine.availability == .notSignedIn })
        try await Task.sleep(for: .seconds(1))
        let spawns = harness.lines("spawn").count
        await harness.engine.stop()
        #expect(spawns <= 2)
    }

    @Test func aCancelledCallerStopsItsDraftAndItsProcess() async throws {
        let harness = try Harness(environment: ["FAKE_AGENT_DELAY": "5"])
        await harness.engine.start()
        let call = Task { try await harness.engine.suggest(draft: "buy milk") }
        #expect(try await eventually { harness.lines("start").count == 1 })
        let started = ContinuousClock.now
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
        #expect(ContinuousClock.now - started < .seconds(2))
        let pid = try #require(harness.lines("start").first?.pid)
        #expect(try await eventually(.seconds(3)) { kill(pid, 0) != 0 })
        await harness.engine.stop()
    }

    @Test func theBarNeverRunsMoreThanOneProcess() async throws {
        let harness = try Harness(maxWorkers: 1, environment: ["FAKE_AGENT_DELAY": "2", "FAKE_AGENT_IGNORE_SIGNALS": "1"])
        await harness.engine.start()
        #expect(try await eventually { harness.alivePids().count == 1 })
        let sampler = Task {
            var peak = 0
            while !Task.isCancelled {
                peak = max(peak, harness.alivePids().count)
                try? await Task.sleep(for: .milliseconds(20))
            }
            return peak
        }
        let drafts = (1...5).map { index in Task { try? await harness.engine.suggest(draft: "draft \(index)") } }
        for _ in 1...5 {
            await harness.engine.prepareBar()
            try await Task.sleep(for: .milliseconds(200))
        }
        for draft in drafts { _ = await draft.value }
        sampler.cancel()
        let peak = await sampler.value
        await harness.engine.stop()
        #expect(peak <= 2)
    }

    @Test func stopDuringARateLimitPauseDoesNotWedgeTheNextStart() async throws {
        let harness = try Harness(scenario: "rate_limited", environment: ["FAKE_AGENT_RETRY_SECONDS": "30"])
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        #expect(try await eventually { harness.lines("retry_at").count == 1 })
        try await Task.sleep(for: .milliseconds(300))
        await harness.engine.stop()
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1, within: .seconds(5))
        await harness.engine.stop()
        #expect(isClarify(stored.first?.body))
    }

    @Test func theTimeoutFiresOnTime() async throws {
        let harness = try Harness(scenario: "slow", timeout: .seconds(5))
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        #expect(try await eventually { harness.alivePids().count == 1 })
        await harness.engine.enqueue(task.id)
        let started = ContinuousClock.now
        _ = try await harness.stored(1)
        let elapsed = ContinuousClock.now - started
        await harness.engine.stop()
        #expect(elapsed >= .seconds(5))
        #expect(elapsed < .milliseconds(5250))
    }

    @Test func startDoesNotBlockTheEngineWhileTheVersionCheckRuns() async throws {
        let harness = try Harness(environment: ["FAKE_AGENT_VERSION_DELAY": "2"])
        let starting = Task { await harness.engine.start() }
        try await Task.sleep(for: .milliseconds(300))
        let asked = ContinuousClock.now
        _ = await harness.engine.snapshot()
        #expect(ContinuousClock.now - asked < .milliseconds(500))
        _ = await starting.value
        await harness.engine.stop()
    }

    @Test func anExistingAgentFolderIsTightenedToOwnerOnly() async throws {
        let harness = try Harness()
        try FileManager.default.createDirectory(at: harness.workingDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o777])
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: harness.workingDirectory.path)
        await harness.engine.start()
        await harness.engine.stop()
        let mode = try FileManager.default.attributesOfItem(atPath: harness.workingDirectory.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
    }

    @Test func thePromptResolvesARelativeWeekToItsLastWeekday() async throws {
        let harness = try Harness()
        let task = try harness.capture("call dentist about cleaning next week")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        _ = try await harness.stored(1)
        await harness.engine.stop()
        let arguments = try #require(harness.lines("spawn").first?.arguments)
        let prompt = try #require(arguments.firstIndex(of: "--system-prompt").map { arguments[$0 + 1] })
        #expect(prompt.contains("\"next week\" means Friday of next week"))
        #expect(prompt.contains("\"this week\" means this Friday"))
        #expect(prompt.contains("\"next month\" means the last weekday of next month"))
        #expect(prompt.contains("Never mention where the item came from"))
    }

    @Test func theProposalEngineMessageNeverCarriesTheCaptureSource() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-agent-tests-\(UUID().uuidString)")
        let store = try LekonStore.open(databaseURL: directory.appendingPathComponent("db.sqlite"), origin: "agent_probe")
        let task = try store.capture(Capture(title: "call dentist"))
        let request = try ProposalRequest(task: task, store: store, now: Date(), timeZone: TimeZone(identifier: "Asia/Seoul")!)
        #expect(!request.message.contains("agent_probe"))
        #expect(!request.message.contains("captured_from"))
    }

    @Test func theProposalEngineRequestStaysFarUnderThePipeBuffer() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-agent-tests-\(UUID().uuidString)")
        let store = try LekonStore.open(databaseURL: directory.appendingPathComponent("db.sqlite"), origin: "tests")
        for index in 1...300 { _ = try store.saveProject(title: "project \(index) " + String(repeating: "p", count: 400)) }
        for index in 1...300 { _ = try store.saveContext(label: "context \(index) " + String(repeating: "c", count: 400)) }
        let task = try store.capture(Capture(title: String(repeating: "t", count: 5_000), notes: String(repeating: "n", count: 1_000_000)))
        let request = try ProposalRequest(task: task, store: store, now: Date(), timeZone: TimeZone(identifier: "Asia/Seoul")!)
        #expect(request.message.utf8.count < 48 * 1024)
    }

    @Test func aTimeoutStoresTheModelTheAgentReported() async throws {
        let harness = try Harness(scenario: "slow", timeout: .seconds(1))
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1)
        await harness.engine.stop()
        #expect(isQuestion(stored.first?.body))
        #expect(stored.first?.model == "fake-haiku")
    }

    @Test func aStopDuringADelayedStartLeavesNoWorker() async throws {
        let harness = try Harness(environment: ["FAKE_AGENT_VERSION_DELAY": "1.5"])
        let starting = Task { await harness.engine.start() }
        try await Task.sleep(for: .milliseconds(300))
        await harness.engine.stop()
        _ = await starting.value
        try await Task.sleep(for: .milliseconds(500))
        let snapshot = await harness.engine.snapshot()
        let task = try harness.capture("call dentist")[0]
        await harness.engine.enqueue(task.id)
        try await Task.sleep(for: .milliseconds(500))
        #expect(snapshot.workers == 0)
        #expect(harness.lines("spawn").isEmpty)
        #expect(try harness.store.pendingProposals().isEmpty)
        await harness.engine.stop()
    }

    @Test func anExpiredLoginResultReportsNotSignedInAndStoresNothing() async throws {
        let harness = try Harness(scenario: "oauth_expired")
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        #expect(try await eventually { await harness.engine.availability == .notSignedIn })
        #expect(try harness.store.pendingProposals().isEmpty)
        #expect(await harness.engine.snapshot().queued == 1)
        await harness.engine.stop()
    }

    @Test func thePromptResolvesBeforeAndByDeliberately() async throws {
        let harness = try Harness()
        let task = try harness.capture("send Q4 budget draft to Jun before monday")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        _ = try await harness.stored(1)
        await harness.engine.stop()
        let arguments = try #require(harness.lines("spawn").first?.arguments)
        let prompt = try #require(arguments.firstIndex(of: "--system-prompt").map { arguments[$0 + 1] })
        #expect(prompt.contains("\"before Monday\" means the day before Monday"))
        #expect(prompt.contains("\"by Monday\" and \"by end of Monday\" mean Monday itself"))
    }
    @Test func stopKillsAnInFlightVersionLookup() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-lookup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pidFile = directory.appendingPathComponent("pid")
        let script = directory.appendingPathComponent("claude")
        try "#!/bin/sh\necho $$ > \"\(pidFile.path)\"\nexec /bin/sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let harness = try Harness(binary: script)
        let starting = Task { await harness.engine.start() }
        #expect(try await eventually(.seconds(3)) { FileManager.default.fileExists(atPath: pidFile.path) })
        let pid = try #require(Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let stopped = ContinuousClock.now
        await harness.engine.stop()
        #expect(try await eventually(.seconds(1)) { kill(pid, 0) != 0 })
        #expect(ContinuousClock.now - stopped < .seconds(2))
        _ = await starting.value
    }

    @Test func killAllNowKillsALookupAndEverySessionAtOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-killall-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pidFile = directory.appendingPathComponent("pid")
        let script = directory.appendingPathComponent("claude")
        try "#!/bin/sh\necho $$ > \"\(pidFile.path)\"\nexec /bin/sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let lookup = try Harness(binary: script)
        let starting = Task { await lookup.engine.start() }
        #expect(try await eventually(.seconds(3)) { FileManager.default.fileExists(atPath: pidFile.path) })
        let pid = try #require(Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        lookup.engine.killAllNow()
        #expect(try await eventually(.milliseconds(300)) { kill(pid, 0) != 0 })
        _ = await starting.value

        let sessions = try Harness(scenario: "slow", maxWorkers: 3, environment: ["FAKE_AGENT_IGNORE_SIGNALS": "1"])
        let tasks = try sessions.capture("a", "b", "c")
        await sessions.engine.start()
        for task in tasks { await sessions.engine.enqueue(task.id) }
        await sessions.engine.prepareBar()
        #expect(try await eventually(.seconds(3)) { sessions.alivePids().count >= 3 })
        sessions.engine.killAllNow()
        #expect(try await eventually(.milliseconds(300)) { sessions.alivePids().isEmpty })
        await sessions.engine.stop()
    }

    @Test func stopTerminatesEverySessionWithOneSharedGrace() async throws {
        let harness = try Harness(scenario: "slow", maxWorkers: 3, environment: ["FAKE_AGENT_IGNORE_SIGNALS": "1"])
        let tasks = try harness.capture("a", "b", "c")
        await harness.engine.start()
        for task in tasks { await harness.engine.enqueue(task.id) }
        await harness.engine.prepareBar()
        #expect(try await eventually(.seconds(3)) { harness.alivePids().count >= 3 })
        let started = ContinuousClock.now
        await harness.engine.stop()
        #expect(ContinuousClock.now - started < .milliseconds(900))
        #expect(try await eventually(.milliseconds(200)) { harness.alivePids().isEmpty })
    }

    @Test func codexRunsToolFreeWithTheChosenModelTheSchemaFileAndAOneModelCatalog() async throws {
        let harness = try Harness(kind: .codex, model: "gpt-6.2-sol")
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1)
        await harness.engine.stop()
        #expect(stored.first?.agent == .codex)
        #expect(stored.first?.model == "gpt-6.2-sol")
        #expect(stored.first?.body == .clarify(ProposedClarification(title: "Do: call dentist", disposition: .nextAction(today: false), contexts: [.create(label: "phone")], due: "2026-11-20", estimateMinutes: 15)))
        let arguments = try #require(harness.lines("spawn").first?.arguments)
        func value(after flag: String) -> String? { arguments.firstIndex(of: flag).map { arguments[$0 + 1] } }
        #expect(arguments.first == "exec")
        #expect(arguments.last == "-")
        #expect(value(after: "-m") == "gpt-6.2-sol")
        #expect(value(after: "--sandbox") == "read-only")
        #expect(arguments.contains("--ignore-user-config"))
        #expect(arguments.contains("--ephemeral"))
        for feature in ["shell_tool", "unified_exec", "apps", "plugins", "computer_use", "browser_use"] {
            #expect(arguments.indices.contains { arguments[$0] == "--disable" && arguments[$0 + 1] == feature })
        }
        let schemaPath = try #require(value(after: "--output-schema"))
        #expect(try String(contentsOfFile: schemaPath, encoding: .utf8) == ProposalRequest.strictSchema)
        #expect(arguments.contains("tools.experimental_request_user_input.enabled=false"))
        let catalogPath = try #require(arguments.first { $0.hasPrefix("model_catalog_json=") }).dropFirst("model_catalog_json=".count)
        let catalog = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: JSONDecoder().decode(String.self, from: Data(catalogPath.utf8))))) as? [String: Any])
        let models = try #require(catalog["models"] as? [[String: Any]])
        #expect(models.count == 1)
        #expect(models.first?["slug"] as? String == "gpt-6.2-sol")
        #expect(models.first?["tool_mode"] as? String == "direct")
        #expect(models.first?["shell_type"] as? String == "disabled")
        #expect((models.first?["experimental_supported_tools"] as? [Any])?.isEmpty == true)
        #expect(models.first?["base_instructions"] as? String == AgentManifest.bundled.systemPrompt)
        #expect(try FileManager.default.contentsOfDirectory(atPath: harness.workingDirectory.path).isEmpty)
    }

    @Test func theStrictSchemaRequiresEveryKeyAndKeepsOptionalKeysNullable() throws {
        let strict = try #require(JSONSerialization.jsonObject(with: Data(ProposalRequest.strictSchema.utf8)) as? [String: Any])
        let loose = try #require(JSONSerialization.jsonObject(with: Data(ProposalRequest.schema.utf8)) as? [String: Any])
        let properties = try #require(strict["properties"] as? [String: [String: Any]])
        #expect(Set(strict["required"] as? [String] ?? []) == Set(properties.keys))
        #expect(Set(properties.keys) == Set((loose["properties"] as? [String: Any] ?? [:]).keys))
        #expect(properties["kind"]?["type"] as? String == "string")
        #expect(properties["note"]?["type"] as? [String] == ["string", "null"])
        #expect((properties["disposition"]?["enum"] as? [Any])?.contains { $0 is NSNull } == true)
    }

    @Test func claudeRunsWithAutoMemoryOff() async throws {
        let backend = try #require(AgentManifest.bundled.backend(.claudeCode))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-claude-env-\(UUID().uuidString)/agent")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #expect(try backend.launch(workingDirectory: directory, systemPrompt: "prompt", environment: [:]).environment["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] == "1")
        let harness = try Harness()
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        _ = try await harness.stored(1)
        await harness.engine.stop()
        #expect(harness.lines("spawn").first?.environment?.contains("CLAUDE_CODE_DISABLE_AUTO_MEMORY") == true)
    }

    @Test func codexRunsInItsOwnHomeWithTheUsersSignInAndNeverTouchesTheUsersCodexFolder() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-codex-home-\(UUID().uuidString)")
        let userCodex = home.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: userCodex, withIntermediateDirectories: true)
        for (name, text) in ["AGENTS.md": "Always answer in French.", "config.toml": "model = \"other\"", "auth.json": "{}"] {
            try Data(text.utf8).write(to: userCodex.appendingPathComponent(name))
        }
        func snapshot() throws -> [String: Data] {
            try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(atPath: userCodex.path).map { ($0, try Data(contentsOf: userCodex.appendingPathComponent($0))) })
        }
        let before = try snapshot()
        let harness = try Harness(environment: ["HOME": home.path], kind: .codex)
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        _ = try await harness.stored(1)
        await harness.engine.stop()
        let codexHome = try #require(harness.lines("spawn").first?.codexHome)
        #expect(!codexHome.hasPrefix(userCodex.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: codexHome) == ["auth.json"])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: codexHome + "/auth.json") == userCodex.appendingPathComponent("auth.json").path)
        #expect(try snapshot() == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: harness.workingDirectory.path).isEmpty)
    }

    @Test func codexWithoutAChosenModelRunsTheManifestDefault() async throws {
        let harness = try Harness(kind: .codex)
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1)
        await harness.engine.stop()
        let arguments = try #require(harness.lines("spawn").first?.arguments)
        #expect(arguments.firstIndex(of: "-m").map { arguments[$0 + 1] } == "gpt-6-luna")
        #expect(stored.first?.model == "gpt-6-luna")
    }

    @Test func codexUnauthorizedIsNotSignedInWithoutWaitingOutItsRetries() async throws {
        let harness = try Harness(scenario: "not_signed_in", kind: .codex)
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        #expect(try await eventually(.seconds(3)) { await harness.engine.availability == .notSignedIn })
        #expect(try harness.store.pendingProposals().isEmpty)
        await harness.engine.stop()
    }

    @Test func codexExpiredLoginTurnFailureIsNotSignedInAndStoresNothing() async throws {
        let event = #"{"type":"turn.failed","error":{"message":"Your access token could not be refreshed. Please log out and sign in again."}}"#
        let harness = try Harness(scenario: "error", environment: ["FAKE_AGENT_RESULT": event], kind: .codex)
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        #expect(try await eventually { await harness.engine.availability == .notSignedIn })
        try await Task.sleep(for: .milliseconds(300))
        #expect(try harness.store.pendingProposals().isEmpty)
        #expect(await harness.engine.snapshot().queued == 1)
        await harness.engine.stop()
    }

    @Test func codexUnrelatedTurnFailureIsStoredAsQuestionNotSignedOut() async throws {
        let event = #"{"type":"turn.failed","error":{"message":"The model produced an invalid response."}}"#
        let harness = try Harness(scenario: "error", environment: ["FAKE_AGENT_RESULT": event], kind: .codex)
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1)
        await harness.engine.stop()
        #expect(isQuestion(stored.first?.body))
        #expect(await harness.engine.availability != .notSignedIn)
    }

    @Test func codexMalformedAnswerIsStoredAsQuestion() async throws {
        let harness = try Harness(scenario: "malformed", kind: .codex)
        let task = try harness.capture("call dentist")[0]
        await harness.engine.start()
        await harness.engine.enqueue(task.id)
        let stored = try await harness.stored(1)
        await harness.engine.stop()
        #expect(isQuestion(stored.first?.body))
    }
}
