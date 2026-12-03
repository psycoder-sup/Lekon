import Foundation
import Testing
import LekonCore
@testable import LekonMobile

private let zone = TimeZone(identifier: "Asia/Seoul")!
private let now = ISO8601DateFormatter().date(from: "2026-11-02T01:00:00Z")!
private func fresh() throws -> LekonStore {
    try .open(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("lekon-draft-tests-\(UUID().uuidString)/db.sqlite"), origin: "ios_app", now: { now }, timeZone: zone)
}

@Suite struct TaskDraftTests {
    @Test func clarifiesAnInboxItemWithANewProjectAndADueDay() throws {
        let store = try fresh()
        let item = try store.capture(Capture(title: "dentist"))
        var draft = TaskDraft(task: item, now: now, timeZone: zone)
        #expect(draft.status == nil)
        #expect(draft.statusChoices == [.nextAction, .waitingFor, .scheduled, .someday])
        #expect(throws: LekonError.self) { try draft.save(to: store) }
        draft.title = "Call the dentist"
        draft.status = .nextAction
        draft.project = TaskDraft.newProject
        draft.newProjectTitle = "Health"
        draft.hasDue = true
        draft.dueDate = try DateResolver(timeZone: zone).date("2026-11-05")
        draft.estimate = "10"
        let saved = try draft.save(to: store)
        #expect(saved.status == .nextAction)
        #expect(saved.title == "Call the dentist")
        #expect(saved.projectTitle == "Health")
        #expect(saved.due == Due(day: "2026-11-05", timeZone: zone.identifier))
        #expect(saved.estimateMinutes == 10)
    }

    @Test func refusesIncompleteDispositions() throws {
        let store = try fresh()
        let item = try store.capture(Capture(title: "contract"))
        var draft = TaskDraft(task: item, now: now, timeZone: zone)
        draft.status = .scheduled
        #expect(#expect(throws: LekonError.self) { try draft.save(to: store) }?.message == "Scheduled needs a due date.")
        draft.status = .waitingFor
        #expect(#expect(throws: LekonError.self) { try draft.save(to: store) }?.message == "Say who you are waiting on.")
        draft.waitingOn = "Legal"
        draft.estimate = "-3"
        #expect(throws: LekonError.self) { try draft.save(to: store) }
        draft.estimate = ""
        #expect(try draft.save(to: store).waitingOn == "Legal")
    }

    @Test func editingKeepsATimedDueUntouchedAndClearsWaitingWhenMoved() throws {
        let store = try fresh()
        let item = try store.capture(Capture(title: "call"))
        let task = try store.clarify(item.id, as: Clarification(disposition: .waitingFor("Sam"), due: "2026-11-05T09:30:00+09:00"))
        var draft = TaskDraft(task: task, now: now, timeZone: zone)
        #expect(draft.hasDue && draft.dueHasTime)
        #expect(draft.dueInput == "2026-11-05T09:30:00+09:00")
        draft.status = .nextAction
        let saved = try draft.save(to: store)
        #expect(saved.status == .nextAction)
        #expect(saved.waitingOn == nil)
        #expect(saved.due == task.due)
        var clearing = TaskDraft(task: saved, now: now, timeZone: zone)
        clearing.hasDue = false
        #expect(try clearing.save(to: store).due == nil)
    }

    @Test func refusesToOverwriteAChangeMadeElsewhere() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-draft-tests-\(UUID().uuidString)/db.sqlite")
        let store = try LekonStore.open(databaseURL: url, origin: "ios_app", now: { now }, timeZone: zone)
        let task = try store.clarify(try store.capture(Capture(title: "plan")).id, as: Clarification(disposition: .nextAction))
        var draft = TaskDraft(task: task, now: now, timeZone: zone)
        // Another writer, an MCP client or the Mac app, renames the task a minute later.
        let other = try LekonStore.open(databaseURL: url, origin: "mcp", now: { now.addingTimeInterval(60) }, timeZone: zone)
        _ = try other.update(task.id, with: TaskPatch(title: "Plan the offsite"))
        draft.title = "Plan"
        #expect(throws: LekonError.self) { try draft.save(to: store) }
        #expect(try store.show(task.id).task.title == "Plan the offsite")
    }

    @Test func clarifiedTasksCanBeFinishedOrDropped() throws {
        let store = try fresh()
        let task = try store.clarify(try store.capture(Capture(title: "old idea")).id, as: Clarification(disposition: .someday))
        var draft = TaskDraft(task: task, now: now, timeZone: zone)
        #expect(draft.statusChoices.contains(.dropped))
        draft.status = .dropped
        #expect(try draft.save(to: store).status == .dropped)
    }
}
