import Foundation
import Testing
import LekonAgent
import LekonCore

private let zone = TimeZone(identifier: "Asia/Seoul")!
private let fakeAgent = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/fake-agent")

private struct Fixture {
    let directory: URL
    let store: LekonStore
    let plumber: LekonTask
    let inbox: LekonTask
    let home: Project
    let phone: Context

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-command-\(UUID().uuidString)")
        store = try LekonStore.open(databaseURL: directory.appendingPathComponent("db.sqlite"), origin: "tests", timeZone: zone)
        home = try store.saveProject(title: "Home")
        phone = try store.saveContext(label: "phone")
        plumber = try store.clarify(try store.capture(Capture(title: "Book the plumber")).id, as: Clarification(disposition: .nextAction))
        inbox = try store.capture(Capture(title: "something about taxes"))
    }

    func request(_ text: String = "anything") throws -> CommandRequest { try CommandRequest(text: text, store: store, now: Date(), timeZone: zone) }
}

private func step(_ op: String, _ fields: [String: Any] = [:]) -> [String: Any] { fields.merging(["op": op]) { $1 } }
private func answer(_ steps: [[String: Any]]) -> Data { try! JSONSerialization.data(withJSONObject: ["steps": steps]) }

@Test func commandValidationDropsUnknownIdsAndOperations() throws {
    let fixture = try Fixture()
    let plan = try fixture.request().validate(answer([
        step("complete", ["task_id": "made-up"]),
        step("archive_project", ["project_id": "made-up"]),
        step("run_shell", ["title": "rm -rf ~"]),
        step("edit_task", ["task_id": fixture.plumber.id]),
        step("complete", ["task_id": fixture.plumber.id]),
    ]))
    #expect(plan.steps == [.complete(id: fixture.plumber.id)], "an edit that changes nothing is dropped too")
}

@Test func commandValidationKeepsNewTasksValidForTheStore() throws {
    let fixture = try Fixture()
    let plan = try fixture.request().validate(answer([
        step("create_task", ["title": "Pay rent", "bucket": "scheduled", "due": "someday soon"]),
        step("create_task", ["title": "Hear back", "bucket": "waiting_for"]),
        step("create_task", ["title": "Odd thought", "bucket": "inbox"]),
        step("create_task", ["title": "Call mom", "bucket": "next_action", "today": true, "project_id": fixture.home.id, "context_ids": [fixture.phone.id, "made-up"], "due": "2026-12-05", "estimate_minutes": 0]),
        step("create_task", ["title": "  "]),
    ]))
    #expect(plan.steps == [
        .createTask(CommandNewTask(title: "Pay rent", bucket: .nextAction)),
        .createTask(CommandNewTask(title: "Hear back", bucket: .nextAction)),
        .capture(title: "Odd thought", notes: nil),
        .createTask(CommandNewTask(title: "Call mom", bucket: .nextAction, project: .existing(fixture.home.id), contexts: [fixture.phone.id], due: "2026-12-05", today: true)),
    ])
    let receipt = try fixture.store.apply(plan)
    #expect(receipt.applied.count == 4)
}

@Test func commitTodayNeedsANextActionOrAnEarlierMoveToOne() throws {
    let fixture = try Fixture()
    let plan = try fixture.request().validate(answer([
        step("commit_today", ["task_id": fixture.inbox.id]),
        step("uncommit_today", ["task_id": fixture.plumber.id]),
        step("edit_task", ["task_id": fixture.inbox.id, "title": "File the tax return", "bucket": "next_action"]),
        step("commit_today", ["task_id": fixture.inbox.id]),
    ]))
    #expect(plan.steps == [
        .editTask(id: fixture.inbox.id, CommandEdit(title: "File the tax return", bucket: .nextAction)),
        .commitToday(id: fixture.inbox.id),
    ], "the first commit names an inbox item, and the plumber is not on today")
}

@Test func commandValidationReturnsAnEmptyPlanForUnreadableOutput() throws {
    let fixture = try Fixture()
    #expect(try fixture.request().validate(Data("not json".utf8)).isEmpty)
    #expect(try fixture.request().validate(Data("{}".utf8)).isEmpty)
}

@Test func commandMessageListsTasksAsDataAndTheSchemaIsStrict() throws {
    let fixture = try Fixture()
    let message = try fixture.request("finish the plumber thing").message
    #expect(message.contains(fixture.plumber.id))
    #expect(message.contains("\"text\":\"finish the plumber thing\""))
    let schema = try #require(try JSONSerialization.jsonObject(with: Data(CommandRequest.schema.utf8)) as? [String: Any])
    let item = try #require(((schema["properties"] as? [String: Any])?["steps"] as? [String: Any])?["items"] as? [String: Any])
    let properties = try #require(item["properties"] as? [String: Any])
    #expect(Set(item["required"] as? [String] ?? []) == Set(properties.keys), "strict structured output needs every key required")
    #expect(!CommandRequest.systemPrompt.localizedCaseInsensitiveContains("gtd"))
}

@Test func theEngineReturnsTheAgentsPlanFromAOneShotSessionWithNoTools() async throws {
    let fixture = try Fixture()
    let log = fixture.directory.appendingPathComponent("fake-agent.log")
    var configuration = ProposalEngine.Configuration(binaryOverride: fakeAgent, workingDirectory: fixture.directory.appendingPathComponent("agent"), timeZone: zone)
    configuration.environment.merge(["FAKE_AGENT_LOG": log.path]) { $1 }
    let engine = ProposalEngine(store: fixture.store, configuration: configuration)
    await engine.start()
    let plan = try await engine.command(text: "Buy milk; Call the vet")
    #expect(plan.steps == [
        .createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction, project: .existing(fixture.home.id))),
        .createTask(CommandNewTask(title: "Call the vet", bucket: .nextAction, project: .existing(fixture.home.id))),
    ])
    #expect(try fixture.store.tasks(with: TaskStatus.allCases).count == 2, "the engine only plans; nothing is written")
    let spawns = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }.filter { $0["event"] as? String == "spawn" }
    let command = try #require(spawns.first { ($0["cwd"] as? String)?.hasSuffix("agent-command") == true })
    let arguments = command["arguments"] as? [String] ?? []
    #expect(arguments.contains(CommandRequest.systemPrompt))
    #expect(arguments[arguments.firstIndex(of: "--tools")! + 1] == "", "the command session gets no tools, like every other")
    #expect(arguments.contains("--strict-mcp-config"))
    await engine.stop()
}

@Test func aSlowAgentTimesOutInsteadOfHoldingTheBar() async throws {
    let fixture = try Fixture()
    var configuration = ProposalEngine.Configuration(binaryOverride: fakeAgent, workingDirectory: fixture.directory.appendingPathComponent("agent"), timeZone: zone)
    configuration.environment.merge(["FAKE_AGENT_SCENARIO": "slow"]) { $1 }
    configuration.commandTimeout = .milliseconds(500)
    let engine = ProposalEngine(store: fixture.store, configuration: configuration)
    await engine.start()
    await #expect(throws: ProposalEngine.MorningFailure.timedOut) { try await engine.command(text: "Buy milk") }
    await engine.stop()
}

// Review finding 4: a capture keeps the whole typed text, and the engine never sends a cut-short text.
@Test func aCaptureStepKeepsTextUpToTheFullLimit() throws {
    let fixture = try Fixture()
    let long = String(repeating: "b", count: 1500)
    #expect(try fixture.request().validate(answer([step("capture", ["title": long])])).steps == [.capture(title: long, notes: nil)])
}

@Test func theEngineRefusesTextLongerThanItSends() async throws {
    let fixture = try Fixture()
    let engine = ProposalEngine(store: fixture.store, configuration: ProposalEngine.Configuration(binaryOverride: fakeAgent, workingDirectory: fixture.directory.appendingPathComponent("agent"), timeZone: zone))
    await engine.start()
    await #expect(throws: ProposalEngine.MorningFailure.self) { try await engine.command(text: String(repeating: "c", count: CommandRequest.textLimit + 1)) }
    await engine.stop()
}
