import Foundation
import Testing
import LekonCore

private func openStore() throws -> LekonStore {
    try LekonStore.open(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("lekon-command-\(UUID().uuidString)/db.sqlite"), origin: "tests", timeZone: TimeZone(identifier: "Asia/Seoul")!)
}

private func next(_ store: LekonStore, _ title: String) throws -> LekonTask {
    try store.clarify(try store.capture(Capture(title: title)).id, as: Clarification(disposition: .nextAction, duplicates: .allow))
}

@Test func commandCreatesTasksSharingOneNewProjectAndUndoRemovesThemAll() throws {
    let store = try openStore()
    let receipt = try store.apply(CommandPlan(steps: [
        .createTask(CommandNewTask(title: "Book flights", bucket: .nextAction, project: .create("Tokyo trip"), today: true)),
        .createTask(CommandNewTask(title: "Renew passport", bucket: .scheduled, project: .create("tokyo trip"), due: "2026-12-10")),
        .capture(title: "hotel ideas?", notes: nil),
    ]))
    #expect(receipt.applied.map(\.kind) == [.created, .created, .captured])
    #expect(try store.projects().map(\.title) == ["Tokyo trip"], "both steps share the project the first one created")
    let tasks = try store.tasks(with: TaskStatus.allCases)
    #expect(Set(tasks.map(\.status)) == [.nextAction, .scheduled, .inbox])
    #expect(try store.today().committed.map(\.title) == ["Book flights"])

    try store.undo(receipt.undo)
    #expect(try store.tasks(with: TaskStatus.allCases).isEmpty)
    #expect(try store.projects().isEmpty)
    #expect(try store.today().committed.isEmpty)
}

@Test func undoRestoresEditedAndCompletedTasksWithTheirCommitments() throws {
    let store = try openStore()
    let plumber = try next(store, "Book the plumber")
    _ = try store.commitToday(plumber.id)
    let bank = try next(store, "Call the bank")
    let before = (try store.show(plumber.id), try store.show(bank.id))
    let receipt = try store.apply(CommandPlan(steps: [
        .complete(id: plumber.id),
        .editTask(id: bank.id, CommandEdit(title: "Call the bank about the card", bucket: .waitingFor, waitingOn: "Mina")),
    ]))
    #expect(try store.show(plumber.id).task.status == .done)
    #expect(try store.show(plumber.id).commitments.first?.completedAt != nil)
    #expect(try store.show(bank.id).task.waitingOn == "Mina")
    #expect(receipt.applied[1].previousTitle == "Call the bank")

    try store.undo(receipt.undo)
    let after = (try store.show(plumber.id), try store.show(bank.id))
    #expect(after.0.task == before.0.task)
    #expect(after.0.commitments == before.0.commitments)
    #expect(after.1.task == before.1.task)
}

@Test func undoBringsBackAnArchivedOrRenamedProject() throws {
    let store = try openStore()
    let home = try store.saveProject(title: "Home")
    let work = try store.saveProject(title: "Work")
    let receipt = try store.apply(CommandPlan(steps: [.archiveProject(id: home.id), .renameProject(id: work.id, title: "Day job")]))
    #expect(try store.projects().map(\.title) == ["Day job"])
    try store.undo(receipt.undo)
    #expect(try store.projects().map(\.title) == ["Home", "Work"])
}

@Test func aStepTheStoreRefusesLeavesNothingHalfDone() throws {
    let store = try openStore()
    #expect(throws: LekonError.self) {
        try store.apply(CommandPlan(steps: [
            .createTask(CommandNewTask(title: "First", bucket: .nextAction, project: .create("New project"))),
            .complete(id: "no-such-task"),
        ]))
    }
    #expect(try store.tasks(with: TaskStatus.allCases).isEmpty)
    #expect(try store.projects().isEmpty)
}

@Test func undoRefusesOnceTheUserChangedATouchedTask() throws {
    let store = try openStore()
    let task = try next(store, "Water the plants")
    let receipt = try store.apply(CommandPlan(steps: [.editTask(id: task.id, CommandEdit(title: "Water the balcony plants"))]))
    Thread.sleep(forTimeInterval: 0.01)
    _ = try store.update(task.id, with: TaskPatch(title: "Water the plants tonight"))
    #expect(throws: LekonError.self) { try store.undo(receipt.undo) }
    #expect(try store.show(task.id).task.title == "Water the plants tonight", "the user's later edit survives")
}

@Test func dropsArchivesAndBulkChangesNeedConfirmation() {
    #expect(!CommandPlan(steps: [.capture(title: "x", notes: nil), .complete(id: "a"), .commitToday(id: "b")]).needsConfirmation)
    #expect(CommandPlan(steps: [.dropTask(id: "a")]).needsConfirmation)
    #expect(CommandPlan(steps: [.archiveProject(id: "p")]).needsConfirmation)
    #expect(!CommandPlan(steps: ["a", "b", "c"].map { .complete(id: $0) }).needsConfirmation)
    #expect(CommandPlan(steps: ["a", "b", "c", "d"].map { .complete(id: $0) }).needsConfirmation, "more than three existing tasks at once")
    #expect(!CommandPlan(steps: (1...6).map { .createTask(CommandNewTask(title: "t\($0)", bucket: .nextAction)) }).needsConfirmation, "new tasks are not a bulk change")
}

@Test func creatingAProjectThatExistsReusesIt() throws {
    let store = try openStore()
    let home = try store.saveProject(title: "Home")
    let receipt = try store.apply(CommandPlan(steps: [.createProject(title: "home"), .createTask(CommandNewTask(title: "Fix the sink", bucket: .nextAction, project: .create("Home")))]))
    #expect(receipt.applied.map(\.kind) == [.created])
    #expect(try store.projects().map(\.id) == [home.id])
    try store.undo(receipt.undo)
    #expect(try store.projects().map(\.id) == [home.id], "undo leaves a project it did not create")
}

// Review finding 2: Undo refuses when anything it would put back changed afterwards.
@Test func undoRefusesAfterALaterCommitmentToAnEditedTask() throws {
    let store = try openStore()
    let task = try next(store, "Call the bank")
    let receipt = try store.apply(CommandPlan(steps: [.editTask(id: task.id, CommandEdit(title: "Call the bank about the card"))]))
    _ = try store.commitToday(task.id)
    #expect(throws: LekonError.self) { try store.undo(receipt.undo) }
    #expect(try store.today().committed.map(\.id) == [task.id], "the user's commitment survives")
}

@Test func undoRefusesAfterALaterCommitmentToACreatedTask() throws {
    let store = try openStore()
    let receipt = try store.apply(CommandPlan(steps: [.createTask(CommandNewTask(title: "Book flights", bucket: .nextAction))]))
    _ = try store.commitToday(try #require(try store.tasks(with: [.nextAction]).first).id)
    #expect(throws: LekonError.self) { try store.undo(receipt.undo) }
    #expect(try store.tasks(with: [.nextAction]).count == 1)
}

@Test func undoRefusesAfterTheUserRenamedTheProjectAgain() throws {
    let store = try openStore()
    let work = try store.saveProject(title: "Work")
    let receipt = try store.apply(CommandPlan(steps: [.renameProject(id: work.id, title: "Day job")]))
    _ = try store.saveProject(id: work.id, title: "Studio")
    #expect(throws: LekonError.self) { try store.undo(receipt.undo) }
    #expect(try store.projects().map(\.title) == ["Studio"])
}

@Test func undoRefusesOnceAnotherTaskUsesAProjectItCreated() throws {
    let store = try openStore()
    let receipt = try store.apply(CommandPlan(steps: [.createTask(CommandNewTask(title: "Book flights", bucket: .nextAction, project: .create("Tokyo trip")))]))
    let tokyo = try #require(try store.projects().first)
    _ = try store.clarify(try store.capture(Capture(title: "Pack")).id, as: Clarification(disposition: .nextAction, project: .existing(tokyo.id)))
    #expect(throws: LekonError.self) { try store.undo(receipt.undo) }
    #expect(try store.projects().map(\.title) == ["Tokyo trip"])
}

// Review finding 5: a plan that changes nothing writes nothing, not even the settled marker.
@Test func aPlanThatChangesNothingThrowsAndLeavesTheSubmissionOpen() throws {
    let store = try openStore()
    _ = try store.saveProject(title: "Home")
    #expect(throws: CommandChangedNothing.self) { try store.apply(CommandPlan(steps: [.createProject(title: "home")]), reference: "quick-capture:a", text: "create project home") }
    #expect(try !store.isSettled(reference: "quick-capture:a"))
    _ = try store.apply(CommandPlan(steps: [.capture(title: "create project home", notes: nil)]), reference: "quick-capture:a", text: "create project home")
    #expect(throws: CommandAlreadySettled.self) { try store.apply(CommandPlan(steps: [.capture(title: "again", notes: nil)]), reference: "quick-capture:a", text: "again") }
    #expect(try store.tasks(with: [.inbox]).map(\.title) == ["create project home"])
}
