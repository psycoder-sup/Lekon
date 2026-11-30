import Foundation
import Testing
import LekonAgent
import LekonCore
@testable import LekonApp

private let fakeAgent = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/fake-agent")
private let claude = SuggestionsPreferences(choice: .claudeCode, pathOverride: nil, maxWorkers: 3)

@MainActor
private struct Harness {
    let model: AppModel
    let store: LekonStore
    let log: URL

    init(scenario: String = "ok", watchInterval: Duration = .milliseconds(200)) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-autoclarify-\(UUID().uuidString)")
        log = directory.appendingPathComponent("fake-agent.log")
        let logPath = log.path, work = directory.appendingPathComponent("agent")
        model = AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"), suggestionsConfiguration: { _ in
            var configuration = ProposalEngine.Configuration(binaryOverride: fakeAgent, workingDirectory: work)
            configuration.environment.merge(["FAKE_AGENT_SCENARIO": scenario, "FAKE_AGENT_LOG": logPath, "FAKE_AGENT_DELAY": "0.05"]) { $1 }
            return configuration
        }, watchInterval: watchInterval)
        store = try model.database()
    }

    func requests() -> Int {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.contains("\"event\": \"start\"") || $0.contains("\"event\":\"start\"") }.count
    }

    func settle(_ timeout: Duration = .seconds(10), until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            model.reload()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    func waitForStore(_ timeout: Duration = .seconds(10), _ condition: () throws -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if (try? condition()) == true { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    func quiet(for duration: Duration = .seconds(1)) async {
        let deadline = ContinuousClock.now + duration
        while ContinuousClock.now < deadline {
            model.reload()
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

@MainActor
@Suite struct AutoClarifyTests {
    @Test func aCapturedItemGetsAProposalAndAcceptFilesIt() async throws {
        let harness = try Harness()
        await harness.model.suggestions.apply(claude)
        let task = try harness.store.capture(Capture(title: "call dentist"))
        #expect(await harness.settle { harness.model.proposals[task.id] != nil })
        guard let proposal = harness.model.proposals[task.id], case .clarify(let body) = proposal.body else { Issue.record("expected a clarify proposal"); return }
        #expect(body.title == "Do: call dentist")
        #expect(try harness.store.show(task.id).task.status == .inbox)
        #expect(harness.model.accept(proposal) == nil)
        let filed = try harness.store.show(task.id).task
        #expect(filed.status == .nextAction); #expect(filed.title == "Do: call dentist")
        #expect(harness.model.proposals[task.id] == nil)
        #expect(harness.model.tasks.first { $0.id == task.id }?.status == .nextAction)
        await harness.model.suggestions.shutdown()
    }

    @Test func aDismissedItemIsNotProposedAgain() async throws {
        let harness = try Harness()
        await harness.model.suggestions.apply(claude)
        let task = try harness.store.capture(Capture(title: "maybe gym"))
        #expect(await harness.settle { harness.model.proposals[task.id] != nil })
        harness.model.dismiss(harness.model.proposals[task.id]!)
        #expect(harness.model.proposals[task.id] == nil)
        await harness.quiet()
        #expect(harness.model.proposals[task.id] == nil)
        #expect(harness.requests() == 1)
        #expect(try harness.store.show(task.id).task.status == .inbox)
        await harness.model.suggestions.shutdown()
    }

    @Test func aStaleAcceptFilesNothingDropsTheProposalAndProposesAgain() async throws {
        let harness = try Harness()
        await harness.model.suggestions.apply(claude)
        let task = try harness.store.capture(Capture(title: "pay rent"))
        #expect(await harness.settle { harness.model.proposals[task.id] != nil })
        let old = harness.model.proposals[task.id]!
        let other = try harness.store.capture(Capture(title: "pay rent again"))
        _ = try harness.store.merge(other.id, into: task.id)
        let message = harness.model.accept(old)
        #expect(message?.contains("nothing was filed") == true)
        #expect(try harness.store.show(task.id).task.status == .inbox)
        #expect(await harness.settle { harness.model.proposals[task.id].map { $0.id != old.id } ?? false })
        await harness.model.suggestions.shutdown()
    }

    @Test func aQuestionRowCannotBeAccepted() async throws {
        let harness = try Harness(scenario: "malformed")
        await harness.model.suggestions.apply(claude)
        let task = try harness.store.capture(Capture(title: "stuff"))
        #expect(await harness.settle { harness.model.proposals[task.id] != nil })
        guard let proposal = harness.model.proposals[task.id], case .question = proposal.body else { Issue.record("expected a question"); return }
        #expect(harness.model.accept(proposal) != nil)
        #expect(try harness.store.show(task.id).task.status == .inbox)
        #expect(harness.model.proposals[task.id]?.id == proposal.id)
        await harness.model.suggestions.shutdown()
    }

    @Test func nothingIsEnqueuedWhileSuggestionsAreOff() async throws {
        let harness = try Harness()
        let task = try harness.store.capture(Capture(title: "call dentist"))
        await harness.quiet()
        #expect(harness.model.proposals[task.id] == nil)
        #expect(harness.requests() == 0)
        #expect(try harness.store.inboxTaskIdsWithoutProposal() == [task.id])
    }

    @Test func turningSuggestionsOffKeepsExistingProposalsVisibleAndStopsNewOnes() async throws {
        let harness = try Harness()
        await harness.model.suggestions.apply(claude)
        let first = try harness.store.capture(Capture(title: "call dentist"))
        #expect(await harness.settle { harness.model.proposals[first.id] != nil })
        await harness.model.suggestions.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3))
        let second = try harness.store.capture(Capture(title: "pay rent"))
        await harness.quiet()
        #expect(harness.model.proposals[first.id] != nil)
        #expect(harness.model.proposals[second.id] == nil)
    }

    @Test func itemsAlreadyInTheInboxGetProposalsWhenSuggestionsTurnOn() async throws {
        let harness = try Harness()
        let tasks = try ["a", "b", "c"].map { try harness.store.capture(Capture(title: $0)) }
        await harness.model.suggestions.apply(claude)
        #expect(await harness.settle { tasks.allSatisfy { harness.model.proposals[$0.id] != nil } })
        await harness.quiet(for: .seconds(1))
        #expect(try harness.store.pendingProposals().count == 3)
        #expect(harness.requests() == 3)
        await harness.model.suggestions.shutdown()
    }

    @Test func aLateEnqueueAfterTheProposalIsStoredDoesNotAskAgain() async throws {
        let harness = try Harness()
        await harness.model.suggestions.apply(claude)
        let task = try harness.store.capture(Capture(title: "call dentist"))
        #expect(await harness.settle { harness.model.proposals[task.id] != nil })
        let proposal = harness.model.proposals[task.id]!
        await harness.model.suggestions.enqueue(task.id)
        harness.model.dismiss(proposal)
        await harness.model.suggestions.enqueue(task.id)
        await harness.quiet()
        #expect(harness.requests() == 1)
        #expect(harness.model.proposals[task.id] == nil)
        await harness.model.suggestions.shutdown()
    }

    @Test func notesTypedInASeededCardAreFiled() async throws {
        let harness = try Harness()
        await harness.model.suggestions.apply(claude)
        let task = try harness.store.capture(Capture(title: "call dentist"))
        #expect(await harness.settle { harness.model.proposals[task.id] != nil })
        let proposal = harness.model.proposals[task.id]!
        guard case .clarify(let body) = proposal.body else { Issue.record("expected clarify"); return }
        var draft = ClarifyDraft(task: task, seededFrom: body)
        draft.notes = "typed by the user"
        #expect(harness.model.accept(proposal, draft: draft) == nil)
        #expect(try harness.store.show(task.id).task.notes == "typed by the user")
        await harness.model.suggestions.shutdown()
    }

    @Test func rewrittenAndClearedNotesAreFiledAsTyped() async throws {
        let harness = try Harness()
        await harness.model.suggestions.apply(claude)
        let rewritten = try harness.store.capture(Capture(title: "call dentist", notes: "from mom"))
        let cleared = try harness.store.capture(Capture(title: "pay rent", notes: "old"))
        #expect(await harness.settle { harness.model.proposals[rewritten.id] != nil && harness.model.proposals[cleared.id] != nil })
        for (task, typed, expected) in [(rewritten, "from mom, ask about cleaning", "from mom, ask about cleaning"), (cleared, "", nil)] as [(LekonTask, String, String?)] {
            let proposal = harness.model.proposals[task.id]!
            guard case .clarify(let body) = proposal.body else { Issue.record("expected clarify"); return }
            var draft = ClarifyDraft(task: task, seededFrom: body)
            draft.notes = typed
            #expect(harness.model.accept(proposal, draft: draft) == nil)
            #expect(try harness.store.show(task.id).task.notes == expected)
        }
        await harness.model.suggestions.shutdown()
    }

    @Test func itemsAlreadyInTheInboxAreQueuedAsSoonAsSuggestionsStartWithoutAnyReload() async throws {
        let harness = try Harness()
        let tasks = try ["a", "b"].map { try harness.store.capture(Capture(title: $0)) }
        await harness.model.suggestions.apply(claude)
        #expect(await harness.waitForStore { try harness.store.pendingProposals().count == 2 })
        #expect(Set(try harness.store.pendingProposals().map(\.taskId)) == Set(tasks.map(\.id)))
        await harness.model.suggestions.shutdown()
    }

    @Test func anItemCapturedWhileNothingReloadsStillGetsAProposal() async throws {
        let harness = try Harness()
        await harness.model.suggestions.apply(claude)
        let task = try harness.store.capture(Capture(title: "captured by the assistant while Lekon is in the background"))
        #expect(await harness.waitForStore { try harness.store.proposal(forTask: task.id) != nil })
        await harness.model.suggestions.shutdown()
    }

    @Test func aStoredProposalReachesTheRowWithoutAReload() async throws {
        let harness = try Harness(watchInterval: .seconds(60))
        await harness.model.suggestions.apply(claude)
        let task = try harness.store.capture(Capture(title: "call dentist"))
        harness.model.enqueueUnproposed()
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline, harness.model.proposals[task.id] == nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(harness.model.proposals[task.id] != nil)
        await harness.model.suggestions.shutdown()
    }

    @Test func turningSuggestionsOnLaterQueuesTheExistingInbox() async throws {
        let harness = try Harness()
        let task = try harness.store.capture(Capture(title: "waiting since before"))
        await harness.quiet(for: .milliseconds(500))
        #expect(try harness.store.proposal(forTask: task.id) == nil)
        await harness.model.suggestions.apply(claude)
        #expect(await harness.waitForStore { try harness.store.proposal(forTask: task.id) != nil })
        await harness.model.suggestions.shutdown()
    }

    @Test func theInboxWatcherStopsWhenSuggestionsTurnOffAndRestartsOnOn() async throws {
        let harness = try Harness()
        #expect(!harness.model.isWatchingInbox)
        await harness.model.suggestions.apply(claude)
        #expect(harness.model.isWatchingInbox)
        await harness.model.suggestions.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 3))
        #expect(!harness.model.isWatchingInbox)
        await harness.model.suggestions.apply(claude)
        #expect(harness.model.isWatchingInbox)
        let task = try harness.store.capture(Capture(title: "after restart"))
        #expect(await harness.waitForStore { try harness.store.proposal(forTask: task.id) != nil })
        await harness.model.suggestions.shutdown()
        #expect(!harness.model.isWatchingInbox)
    }

    @Test func aBackgroundCaptureShowsItsRowAndProposalWithoutAFullReload() async throws {
        let harness = try Harness()
        await harness.model.suggestions.apply(claude)
        let task = try harness.store.capture(Capture(title: "captured over MCP behind another app"))
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline, harness.model.proposals[task.id] == nil || !harness.model.tasks.contains(where: { $0.id == task.id }) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(harness.model.tasks.contains { $0.id == task.id && $0.status == .inbox })
        #expect(harness.model.proposals[task.id] != nil)
        await harness.model.suggestions.shutdown()
    }

    @Test func theLoadedMembershipCheckIsLinear() {
        let ids = (0..<200_000).map { "task-\($0)" }
        let known = Set(ids)
        let clock = ContinuousClock(), start = clock.now
        #expect(!AppModel.hasUnloaded(ids, known: known))
        #expect(AppModel.hasUnloaded(ids + ["new"], known: known))
        #expect(start.duration(to: clock.now) < .seconds(2))
    }

    @Test func anUnavailableAgentCostsNoInboxWork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-unavailable-\(UUID().uuidString)")
        let model = AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"), suggestionsConfiguration: { _ in
            ProposalEngine.Configuration(binaryOverride: URL(fileURLWithPath: "/nonexistent/claude"), workingDirectory: directory.appendingPathComponent("agent"))
        }, watchInterval: .milliseconds(100))
        await model.suggestions.apply(claude)
        #expect(model.suggestions.isOn); #expect(!model.suggestions.isReady)
        let task = try model.database().capture(Capture(title: "while unavailable"))
        try await Task.sleep(for: .milliseconds(600))
        #expect(!model.tasks.contains { $0.id == task.id })
        await model.suggestions.shutdown()
    }
}
