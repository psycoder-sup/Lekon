import Foundation
import Testing
import LekonAgent
import LekonCore
@testable import LekonApp

private let fakeAgent = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/fake-agent")

@MainActor private func app() -> AppModel {
    AppModel(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("lekon-quick-\(UUID().uuidString)/db.sqlite"))
}

@MainActor private func titles(_ app: AppModel, _ status: TaskStatus) throws -> [String] {
    try app.database().tasks(with: [status]).map(\.title).sorted()
}

@MainActor
private final class Planner {
    var calls: [String] = []
    var answer: Result<CommandPlan, Error>
    init(_ answer: Result<CommandPlan, Error>) { self.answer = answer }
    func plan(_ text: String) async throws -> CommandPlan { calls.append(text); return try answer.get() }
}

@MainActor
@Suite struct QuickCaptureTests {
    @Test func withSuggestionsOffReturnSavesToInboxWithoutAskingTheAgent() async throws {
        let model = app()
        let planner = Planner(.success(CommandPlan(steps: [])))
        let capture = QuickCapture(app: model, planner: planner.plan, suggestionsOn: { false })
        capture.text = "  buy milk "
        #expect(capture.submit(plain: false), "the bar closes")
        await capture.settle()
        #expect(planner.calls.isEmpty)
        #expect(try titles(model, .inbox) == ["buy milk"])
        #expect(capture.result?.lines == ["Captured “buy milk” to Inbox"])
        #expect(capture.result?.note == nil)
        #expect(capture.text.isEmpty)
    }

    @Test func optionReturnSavesAsTypedEvenWithSuggestionsOn() async throws {
        let model = app()
        let planner = Planner(.success(CommandPlan(steps: [.createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction))])))
        let capture = QuickCapture(app: model, planner: planner.plan, suggestionsOn: { true })
        capture.text = "buy milk"
        capture.submit(plain: true)
        await capture.settle()
        #expect(planner.calls.isEmpty)
        #expect(try titles(model, .inbox) == ["buy milk"])
    }

    @Test func returnRunsTheAgentsPlanAndUndoTakesItBack() async throws {
        let model = app()
        let planner = Planner(.success(CommandPlan(steps: [
            .createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction, project: .create("Groceries"))),
            .createTask(CommandNewTask(title: "Call the vet", bucket: .scheduled, due: "2026-12-10")),
        ])))
        let capture = QuickCapture(app: model, planner: planner.plan, suggestionsOn: { true })
        capture.text = "buy milk and call the vet on the 10th"
        #expect(capture.submit(plain: false))
        #expect(capture.notice == .working("buy milk and call the vet on the 10th"), "the notch says it is working")
        #expect(capture.text.isEmpty, "the bar is free for the next capture")
        await capture.settle()
        #expect(planner.calls == ["buy milk and call the vet on the 10th"])
        #expect(try titles(model, .nextAction) == ["Buy milk"])
        #expect(try titles(model, .scheduled) == ["Call the vet"])
        #expect(try titles(model, .inbox).isEmpty, "the typed text became the tasks; it is not also kept in Inbox")
        #expect(capture.result?.lines == ["Added “Buy milk” to Next actions · Groceries", "Added “Call the vet” to Scheduled · due 2026-12-10"])
        #expect(model.tasks.count == 2, "the main window's lists reload")

        capture.undo()
        #expect(try model.database().tasks(with: TaskStatus.allCases).isEmpty)
        #expect(try model.database().projects().isEmpty)
        #expect(capture.result?.undone == true)
    }

    @Test func anAgentFailureSavesTheTextAsTypedAndSaysWhy() async throws {
        let model = app()
        let planner = Planner(.failure(ProposalEngine.MorningFailure.timedOut))
        let capture = QuickCapture(app: model, planner: planner.plan, suggestionsOn: { true })
        capture.text = "renew passport"
        capture.submit(plain: false)
        await capture.settle()
        #expect(try titles(model, .inbox) == ["renew passport"])
        #expect(capture.result?.note?.contains("took too long") == true, "the notch says the text went to Inbox as typed, and why")
    }

    @Test func anEmptyPlanOrOneTheStoreRefusesStillSavesTheText() async throws {
        let model = app()
        let empty = QuickCapture(app: model, planner: Planner(.success(CommandPlan(steps: []))).plan, suggestionsOn: { true })
        empty.text = "hmm"
        empty.submit(plain: false)
        await empty.settle()
        let refused = QuickCapture(app: model, planner: Planner(.success(CommandPlan(steps: [.complete(id: "gone")]))).plan, suggestionsOn: { true })
        refused.text = "finish the gone thing"
        refused.submit(plain: false)
        await refused.settle()
        #expect(try titles(model, .inbox) == ["finish the gone thing", "hmm"])
        #expect(refused.result?.note?.contains("could not do that") == true)
    }

    @Test func aDestructivePlanWaitsForRunInTheNotch() async throws {
        let model = app()
        let store = try model.database()
        let project = try store.saveProject(title: "Old house")
        let capture = QuickCapture(app: model, planner: Planner(.success(CommandPlan(steps: [.archiveProject(id: project.id)]))).plan, suggestionsOn: { true })
        capture.text = "archive old house"
        #expect(capture.submit(plain: false))
        await capture.settle()
        #expect(capture.notice == .confirming(CommandPlan(steps: [.archiveProject(id: project.id)]), lines: ["Archive project “Old house”"]))
        #expect(try store.projects().map(\.title) == ["Old house"], "nothing runs before Run")
        capture.dismiss()
        #expect(capture.notice != nil, "a waiting plan does not time out of the notch")

        capture.confirm()
        #expect(try store.projects().isEmpty)
        #expect(capture.result?.summary == "Archived project “Old house”")
        #expect(try titles(model, .inbox).isEmpty)
        capture.undo()
        #expect(try store.projects().map(\.title) == ["Old house"])
        #expect(capture.result?.undone == true)
    }

    @Test func cancelDoesNotRunThePlanAndKeepsTheTextInInbox() async throws {
        let model = app()
        let store = try model.database()
        let task = try store.clarify(try store.capture(Capture(title: "Old chore")).id, as: Clarification(disposition: .nextAction))
        let capture = QuickCapture(app: model, planner: Planner(.success(CommandPlan(steps: [.dropTask(id: task.id)]))).plan, suggestionsOn: { true })
        capture.text = "drop the old chore"
        capture.submit(plain: false)
        await capture.settle()
        capture.cancel()
        #expect(try store.show(task.id).task.status == .nextAction)
        #expect(try titles(model, .inbox) == ["drop the old chore"])
        #expect(capture.result?.note == "Not run. Saved to Inbox as typed.")
    }

    @Test func changingMoreThanThreeTasksAsksFirst() async throws {
        let model = app()
        let store = try model.database()
        let tasks = try (1...4).map { try store.clarify(try store.capture(Capture(title: "Chore \($0)")).id, as: Clarification(disposition: .nextAction, duplicates: .allow)) }
        let capture = QuickCapture(app: model, planner: Planner(.success(CommandPlan(steps: tasks.map { .complete(id: $0.id) }))).plan, suggestionsOn: { true })
        capture.text = "finish every chore"
        capture.submit(plain: false)
        await capture.settle()
        guard case .confirming(_, let lines) = capture.notice else { Issue.record("expected a confirmation, got \(String(describing: capture.notice))"); return }
        #expect(lines.count == 4)
        #expect(try titles(model, .done).isEmpty)
    }

    @Test func aSecondCaptureWhileTheFirstIsOutIsKeptAsTyped() async throws {
        let model = app()
        let planner = Planner(.success(CommandPlan(steps: [.createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction))])))
        let capture = QuickCapture(app: model, planner: planner.plan, suggestionsOn: { true })
        capture.text = "buy milk"
        capture.submit(plain: false)
        capture.text = "call the vet"
        #expect(capture.submit(plain: false))
        #expect(capture.notice == .working("buy milk"), "the first request keeps the notch")
        await capture.settle()
        #expect(planner.calls == ["buy milk"])
        #expect(try titles(model, .inbox) == ["call the vet"])
        #expect(try titles(model, .nextAction) == ["Buy milk"])
    }

    /// End to end through the real engine and the fake agent: the plan comes from a one-shot session, and Lekon applies it.
    @Test func withTheEngineOnReturnGoesThroughTheAgent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-quick-\(UUID().uuidString)")
        let model = AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"), suggestionsConfiguration: { _ in
            ProposalEngine.Configuration(binaryOverride: fakeAgent, workingDirectory: directory.appendingPathComponent("agent"))
        })
        await model.suggestions.apply(SuggestionsPreferences(choice: .claudeCode, pathOverride: nil, maxWorkers: 1))
        let capture = QuickCapture(app: model)
        #expect(capture.usesSuggestions)
        capture.text = "Buy milk; Call the vet"
        capture.submit(plain: false)
        await capture.settle()
        #expect(try titles(model, .nextAction) == ["Buy milk", "Call the vet"])
        await model.suggestions.shutdown()
    }
}
