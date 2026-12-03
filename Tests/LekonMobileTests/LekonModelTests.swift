import Foundation
import Testing
import LekonCore
@testable import LekonMobile

private let zone = TimeZone(identifier: "Asia/Seoul")!
private func instant(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
private let monday = instant("2026-11-02T01:00:00Z") // 10:00 in Seoul
private let tuesday = instant("2026-11-03T01:00:00Z")

private func databaseURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("lekon-mobile-tests-\(UUID().uuidString)/db.sqlite")
}
private func store(_ url: URL, now: Date) throws -> LekonStore {
    try .open(databaseURL: url, origin: "ios_app", now: { now }, timeZone: zone)
}
@MainActor private func model(_ url: URL, now: Date) throws -> LekonModel {
    let value = LekonModel(store: try store(url, now: now), timeZone: zone, now: { now })
    value.reload()
    return value
}
private func nextAction(_ store: LekonStore, _ title: String, project: ProjectSelection? = nil, due: String? = nil) throws -> LekonTask {
    try store.clarify(try store.capture(Capture(title: title)).id, as: Clarification(disposition: .nextAction, project: project, due: due))
}

@MainActor @Suite struct LekonModelTests {
    @Test func captureGoesToInboxAndIgnoresBlankText() throws {
        let model = try model(databaseURL(), now: monday)
        #expect(model.capture("  buy milk \n"))
        #expect(!model.capture("   "))
        #expect(model.inbox.map(\.title) == ["buy milk"])
        #expect(model.inbox.first?.source == "ios_app")
        #expect(model.error == nil)
    }

    @Test func commitUncommitAndCompleteMoveTasksThroughToday() throws {
        let url = databaseURL()
        let model = try model(url, now: monday)
        let task = try nextAction(model.store, "Write the brief")
        model.reload()
        #expect(model.today?.available.map(\.id) == [task.id])
        #expect(model.commit(task.id))
        #expect(model.isCommitted(task))
        #expect(model.today?.committed.map(\.id) == [task.id])
        #expect(model.remainingToday == 1)
        #expect(model.toggleCommit(task))
        #expect(!model.isCommitted(task))
        #expect(model.today?.available.map(\.id) == [task.id])
        model.commit(task.id)
        #expect(model.complete(task.id))
        #expect(model.remainingToday == 0)
        #expect(model.today?.committedDone == 1)
        #expect(model.tasks(in: .done).map(\.id) == [task.id])
    }

    @Test func mustTaskThatIsAlsoCommittedOffersUncommit() throws {
        let model = try model(databaseURL(), now: monday)
        let task = try nextAction(model.store, "Pay rent", due: "today")
        model.commit(task.id)
        #expect(model.isMust(task))
        #expect(model.isCommitted(task))
    }

    @Test func failedWriteShowsAnErrorAndKeepsData() throws {
        let model = try model(databaseURL(), now: monday)
        model.capture("still here")
        #expect(!model.commit(model.inbox[0].id))
        #expect(model.error != nil)
        #expect(model.inbox.count == 1)
    }

    @Test func unfinishedTodayItemsStayInTodayOnTheirOwn() throws {
        let url = databaseURL()
        let yesterday = try store(url, now: monday)
        let kept = try nextAction(yesterday, "Draft the plan")
        let withdrawn = try nextAction(yesterday, "Clean the desk")
        let finished = try nextAction(yesterday, "Send invoice")
        let dropped = try nextAction(yesterday, "Old idea")
        for task in [kept, withdrawn, finished, dropped] { _ = try yesterday.commitToday(task.id) }
        _ = try yesterday.complete(finished.id)
        _ = try yesterday.update(dropped.id, with: TaskPatch(status: .dropped))

        let model = try model(url, now: tuesday)
        // Unfinished next actions are committed to today without the user adding them; finished and dropped ones are not.
        #expect(Set(model.today?.committed.map(\.id) ?? []) == [kept.id, withdrawn.id])
        #expect(model.isCommitted(kept))
        #expect(model.carriedFlag(for: kept)?.hasPrefix("Carried since ") == true)
        #expect(model.carriedFlag(for: finished) == nil)

        // Removing one from today sticks: the next reload does not carry it back.
        model.uncommit(withdrawn.id)
        model.reload()
        #expect(model.today?.committed.map(\.id) == [kept.id])
        #expect(model.today?.available.map(\.id).contains(withdrawn.id) == true)
    }

    @Test func carryingOverIsIdempotentAndKeepsTheRunGoing() throws {
        let url = databaseURL()
        let first = try store(url, now: monday)
        let task = try nextAction(first, "Long one")
        _ = try first.commitToday(task.id)
        let second = try store(url, now: tuesday)
        #expect(try second.carryOverToToday().map(\.id) == [task.id])
        #expect(try second.carryOverToToday().isEmpty)
        // Wednesday sees Tuesday's automatic commitment, so the task is on its third day.
        let model = try model(url, now: instant("2026-11-04T01:00:00Z"))
        #expect(model.today?.committed.map(\.id) == [task.id])
        #expect(model.carriedFlag(for: task)?.hasSuffix(" · 3rd day") == true)
    }

    @Test func carriedFlagCountsTheDaysRunning() throws {
        let url = databaseURL()
        let first = try store(url, now: monday)
        let task = try nextAction(first, "Long one")
        _ = try first.commitToday(task.id)
        _ = try store(url, now: tuesday).commitToday(task.id)
        let model = try model(url, now: instant("2026-11-04T01:00:00Z"))
        let carried = try #require(model.carried.first)
        #expect(carried.day == 3)
        #expect(model.carriedFlag(carried).hasSuffix(" · 3rd day"))
        #expect(LekonModel.ordinal(12) == "12th")
        #expect(LekonModel.ordinal(22) == "22nd")
    }

    @Test func archivingAProjectKeepsItsTasks() throws {
        let model = try model(databaseURL(), now: monday)
        #expect(model.createProject("Garden"))
        let project = try #require(model.projects.first)
        #expect(model.isStalled(project))
        let task = try nextAction(model.store, "Buy seeds", project: .existing(project.id))
        model.reload()
        #expect(!model.isStalled(project))
        #expect(model.activeTasks(inProject: project.id).map(\.id) == [task.id])
        #expect(model.renameProject(project.id, to: "Vegetable garden"))
        #expect(model.projectTitle(project.id) == "Vegetable garden")
        #expect(model.archiveProject(project.id))
        #expect(model.projects.isEmpty)
        #expect(model.task(task.id)?.project == project.id)
        #expect(model.projectTitle(project.id) == "Archived project")
    }

    @Test func doneListShowsTheLatestFirst() throws {
        let url = databaseURL()
        let early = try store(url, now: monday)
        let first = try nextAction(early, "first")
        _ = try early.complete(first.id)
        let model = try model(url, now: tuesday)
        let second = try nextAction(model.store, "second")
        model.complete(second.id)
        #expect(model.tasks(in: .done).map(\.title) == ["second", "first"])
    }
}
