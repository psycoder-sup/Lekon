import Foundation
import Testing
import LekonCore
@testable import LekonApp

private func inboxTask(title: String = "call dentist") throws -> (LekonStore, LekonTask) {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-app-tests-\(UUID().uuidString)/db.sqlite")
    let store = try LekonStore.open(databaseURL: url, origin: "tests")
    return (store, try store.capture(Capture(title: title)))
}

private func change(_ value: FieldChange<String>) -> String {
    switch value {
    case .unchanged: "unchanged"
    case .clear: "clear"
    case .set(let text): "set:\(text)"
    }
}

@Suite struct ProposalSummaryTests {
    private let projects: [Project]
    private let contexts: [Context]

    init() throws {
        let (store, _) = try inboxTask()
        projects = [try store.saveProject(title: "Health")]
        contexts = [try store.saveContext(label: "phone")]
    }

    @Test func summaryNamesListProjectDueContextsAndToday() {
        let proposal = ProposedClarification(title: "Call the dentist", disposition: .nextAction(today: true), project: .existing(id: projects[0].id), contexts: [.existing(id: contexts[0].id), .create(label: "errands")], due: "2026-11-20")
        #expect(ProposalSummary.line(for: proposal, projects: projects, contexts: contexts) == "Next action · Health · Due 2026-11-20 · phone, errands (new) · Today")
    }

    @Test func summaryOmitsWhatTheProposalLeavesOut() {
        let proposal = ProposedClarification(title: "Maybe learn Rust", disposition: .someday)
        #expect(ProposalSummary.line(for: proposal, projects: projects, contexts: contexts) == "Someday")
    }

    @Test func summaryShowsNewProjectWaitingPersonAndDropReason() {
        let waiting = ProposedClarification(title: "Wait for Mina", disposition: .waitingFor(person: "Mina"), project: .create(title: "Trip"))
        #expect(ProposalSummary.line(for: waiting, projects: [], contexts: []) == "Waiting for Mina · New project Trip")
        let dropped = ProposedClarification(title: "Gym idea", disposition: .drop(reason: "not doing it"))
        #expect(ProposalSummary.line(for: dropped, projects: [], contexts: []) == "Drop: not doing it")
    }

    @Test func archivedReferencesStillRender() {
        let proposal = ProposedClarification(title: "x", disposition: .scheduled, project: .existing(id: "gone"), contexts: [.existing(id: "gone")], due: "2026-11-20")
        #expect(ProposalSummary.line(for: proposal, projects: [], contexts: []) == "Scheduled · Archived project · Due 2026-11-20 · Archived context")
    }

    @Test func instantDueReadsAsADateNotRawISO() {
        let proposal = ProposedClarification(title: "x", disposition: .scheduled, due: "2026-11-20T09:00:00+09:00")
        #expect(!ProposalSummary.line(for: proposal, projects: [], contexts: []).contains("T09"))
    }
}

@Suite struct ClarifyDraftTests {
    @Test func seedsEveryProposedField() throws {
        let (_, task) = try inboxTask()
        let proposal = ProposedClarification(title: "Call the dentist", disposition: .nextAction(today: true), project: .create(title: "Health"), contexts: [.existing(id: "c1"), .create(label: "errands")], due: "2026-11-20", estimateMinutes: 10)
        let draft = ClarifyDraft(task: task, seededFrom: proposal)
        #expect(draft.title == "Call the dentist"); #expect(draft.status == "next_action"); #expect(draft.today)
        #expect(draft.project == ClarifyDraft.newProject); #expect(draft.newProjectTitle == "Health")
        #expect(draft.tags == ["c1"]); #expect(draft.newContexts == ["errands"])
        #expect(draft.due == "2026-11-20"); #expect(draft.estimate == "10")
        #expect(draft.suggested == [.title, .status, .today, .project, .contexts, .due, .estimate])
    }

    @Test func seedsWaitingPersonAndDropReason() throws {
        let (_, task) = try inboxTask()
        let waiting = ClarifyDraft(task: task, seededFrom: ProposedClarification(title: "t", disposition: .waitingFor(person: "Mina"), project: .existing(id: "p1")))
        #expect(waiting.status == "waiting_for"); #expect(waiting.waiting == "Mina"); #expect(waiting.project == "p1")
        #expect(waiting.suggested == [.title, .status, .waiting, .project])
        let dropped = ClarifyDraft(task: task, seededFrom: ProposedClarification(title: "t", disposition: .drop(reason: "not doing it")))
        #expect(dropped.status == "dropped"); #expect(dropped.dropReason == "not doing it")
        #expect(dropped.suggested == [.title, .status, .dropReason])
    }

    @Test func fieldsTheProposalLeavesBlankCarryNoMark() throws {
        let (_, task) = try inboxTask()
        let draft = ClarifyDraft(task: task, seededFrom: ProposedClarification(title: "t", disposition: .someday))
        #expect(draft.suggested == [.title, .status])
    }

    @Test func editingAFieldClearsOnlyItsMark() throws {
        let (_, task) = try inboxTask()
        var draft = ClarifyDraft(task: task, seededFrom: ProposedClarification(title: "t", disposition: .scheduled, due: "2026-11-20"))
        draft.edited(.due)
        #expect(draft.suggested == [.title, .status])
        #expect(!draft.isSuggested(.due)); #expect(draft.isSuggested(.title))
    }

    @Test func plainDraftCarriesNoMarks() throws {
        let (_, task) = try inboxTask()
        #expect(ClarifyDraft(task: task).suggested.isEmpty)
        #expect(ClarifyDraft(task: task).status.isEmpty)
    }

    @Test func editsRebuildTheProposalFromTheCurrentFields() throws {
        let (_, task) = try inboxTask()
        var draft = ClarifyDraft(task: task, seededFrom: ProposedClarification(title: "Call the dentist", disposition: .nextAction(today: false), project: .create(title: "Health"), contexts: [.existing(id: "c1"), .create(label: "errands")], due: "2026-11-20", note: "ask about cleaning"))
        draft.title = "Phone the dentist"; draft.project = "p9"; draft.today = true; draft.newContexts = []; draft.due = " "
        #expect(try draft.edits(note: "ask about cleaning") == ProposedClarification(title: "Phone the dentist", disposition: .nextAction(today: true), project: .existing(id: "p9"), contexts: [.existing(id: "c1")], due: nil, note: "ask about cleaning"))
    }

    @Test func editsMapEveryDisposition() throws {
        let (_, task) = try inboxTask()
        var draft = ClarifyDraft(task: task)
        draft.title = "t"
        for (status, expected) in [("scheduled", ProposedDisposition.scheduled), ("someday", .someday), ("waiting_for", .waitingFor(person: "Mina")), ("dropped", .drop(reason: "no"))] {
            draft.status = status; draft.waiting = "Mina"; draft.dropReason = "no"
            #expect(try draft.edits(note: nil).disposition == expected)
        }
    }

    @Test func editsRefuseAnUnchosenDispositionAndABadEstimate() throws {
        let (_, task) = try inboxTask()
        var draft = ClarifyDraft(task: task)
        #expect(throws: LekonError.self) { try draft.edits(note: nil) }
        draft.status = "someday"; draft.estimate = "abc"
        #expect(throws: LekonError.self) { try draft.edits(note: nil) }
    }

    @Test func notesTypedInASeededCardBecomeTheNotesChange() throws {
        let (_, task) = try inboxTask()
        var draft = ClarifyDraft(task: task, seededFrom: ProposedClarification(title: "t", disposition: .someday))
        #expect(change(draft.notesChange(note: nil)) == "unchanged")
        draft.notes = "typed by the user"
        #expect(change(draft.notesChange(note: nil)) == "set:typed by the user")
        #expect(change(draft.notesChange(note: "ask about cleaning")) == "set:typed by the user\n\nask about cleaning")
        #expect(try draft.edits(note: "ask about cleaning").note == "ask about cleaning")
    }

    @Test func untouchedNotesAddNothingToTheProposalNote() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-app-tests-\(UUID().uuidString)/db.sqlite")
        let store = try LekonStore.open(databaseURL: url, origin: "tests")
        let task = try store.capture(Capture(title: "x", notes: "from mom"))
        let draft = ClarifyDraft(task: task, seededFrom: ProposedClarification(title: "t", disposition: .someday))
        #expect(!draft.notesChanged)
        #expect(change(draft.notesChange(note: "ai")) == "unchanged")
    }

    @Test func archivedSelectionsStayVisibleSoTheUserCanRemoveThem() throws {
        let (store, task) = try inboxTask()
        let live = try store.saveContext(label: "phone"), gone = try store.saveContext(label: "errands")
        let project = try store.saveProject(title: "Health")
        try store.archiveContext(gone.id)
        var draft = ClarifyDraft(task: task, seededFrom: ProposedClarification(title: "t", disposition: .someday, project: .existing(id: "old-project"), contexts: [.existing(id: live.id), .existing(id: gone.id)]))
        #expect(draft.archivedTags(active: try store.contexts()) == [gone.id])
        #expect(draft.archivedProject(active: [project]) == "old-project")
        draft.tags.remove(gone.id)
        #expect(draft.archivedTags(active: try store.contexts()) == [gone.id])
        #expect(try draft.edits(note: nil).contexts == [.existing(id: live.id)])
        #expect(ClarifyDraft(task: task).archivedProject(active: []) == nil)
    }

    @Test func zoneLessInstantsFormatAsLocalDateAndTime() {
        var parts = DateComponents(); parts.year = 2026; parts.month = 11; parts.day = 20; parts.hour = 9
        let expected = Calendar.current.date(from: parts)!.formatted(date: .abbreviated, time: .shortened)
        #expect(ProposalSummary.dueLabel("2026-11-20T09:00") == expected)
        #expect(ProposalSummary.dueLabel("2026-11-20T09:00:00") == expected)
        #expect(ProposalSummary.dueLabel("2026-11-20") == "2026-11-20")
    }
}
