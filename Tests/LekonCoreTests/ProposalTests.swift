import Foundation
import GRDB
import Testing
@testable import LekonCore

private let zone = TimeZone(identifier: "Asia/Seoul")!
private let stamp = ISO8601DateFormatter().date(from: "2026-10-30T03:00:00Z")!
private func fresh() throws -> LekonStore {
    try .open(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite"), origin: "tests", now: { stamp }, timeZone: zone)
}
private func clarification(_ title: String = "Call the bakery", _ disposition: ProposedDisposition = .nextAction(today: false), project: ProposedProject? = nil, contexts: [ProposedContext] = [], due: String? = nil) -> ProposedClarification {
    ProposedClarification(title: title, disposition: disposition, project: project, contexts: contexts, due: due)
}
private func proposed(_ store: LekonStore, _ body: ProposedClarification, title: String = "bakery") throws -> (LekonTask, Proposal) {
    let task = try store.capture(Capture(title: title, notes: "from mom"))
    return (task, try store.saveProposal(taskId: task.id, body: .clarify(body), agent: .claudeCode, model: "haiku"))
}
private func parse(_ json: String, projects: [Project] = [], contexts: [Context] = []) -> ProposalBody {
    ProposalValidator.parse(Data(json.utf8), projects: projects, contexts: contexts, now: stamp, timeZone: zone)
}
private func isQuestion(_ body: ProposalBody) -> Bool { if case .question = body { true } else { false } }

@Test func everyBodyShapeRoundTripsThroughTheBodyColumn() throws {
    let store = try fresh()
    let bodies: [ProposalBody] = [
        .clarify(ProposedClarification(title: "A", disposition: .nextAction(today: true), project: .existing(id: "p"), contexts: [.existing(id: "c"), .create(label: "errands")], due: "2026-11-02", estimateMinutes: 15, note: "n")),
        .clarify(clarification("Call the bakery", .scheduled, project: .create(title: "Trip"), due: "2026-11-03")),
        .clarify(clarification("Call the bakery", .waitingFor(person: "Mina"))),
        .clarify(clarification("Call the bakery", .someday)),
        .clarify(clarification("Call the bakery", .drop(reason: "not doing it"))),
        .question("What is this?"),
    ]
    for body in bodies {
        let data = try JSONEncoder().encode(body)
        #expect(try JSONDecoder().decode(ProposalBody.self, from: data) == body)
        let task = try store.capture(Capture(title: "item \(UUID().uuidString)"))
        let saved = try store.saveProposal(taskId: task.id, body: body, agent: .codex, model: "m")
        #expect(try store.proposal(forTask: task.id) == saved)
        #expect(saved.body == body)
    }
    #expect(try store.pendingProposals().count == bodies.count)
}

@Test func acceptFilesTheTaskAndMarksTheRowAccepted() throws {
    let store = try fresh()
    let (task, proposal) = try proposed(store, ProposedClarification(title: "Call the bakery", disposition: .nextAction(today: false), estimateMinutes: 10, note: "ask about cake"))
    let filed = try store.accept(proposalId: proposal.id)
    #expect(filed.id == task.id); #expect(filed.status == .nextAction); #expect(filed.title == "Call the bakery")
    #expect(filed.estimateMinutes == 10); #expect(filed.notes == "from mom\n\nask about cake")
    #expect(try store.proposal(forTask: task.id) == nil); #expect(try store.pendingProposals().isEmpty)
    #expect(throws: LekonError.self) { try store.accept(proposalId: proposal.id) }
}

@Test func acceptOnATaskThatLeftInboxGoesStaleAndFilesNothing() throws {
    let store = try fresh()
    let (task, proposal) = try proposed(store, clarification(project: .create(title: "Cakes"), contexts: [.create(label: "phone")]))
    _ = try store.clarify(task.id, as: Clarification(title: "Order cake", disposition: .someday))
    #expect(throws: LekonError.self) { try store.accept(proposalId: proposal.id) }
    #expect(try store.pendingProposals().isEmpty)
    #expect(try store.show(task.id).task.status == .someday); #expect(try store.show(task.id).task.title == "Order cake")
    #expect(try store.projects().isEmpty); #expect(try store.contexts().isEmpty)
    #expect(throws: LekonError.self) { try store.accept(proposalId: proposal.id) }
}

@Test func aSecondSaveReplacesThePendingRowAndAnEqualBodyIsIdempotent() throws {
    let store = try fresh()
    let task = try store.capture(Capture(title: "bakery"))
    let first = try store.saveProposal(taskId: task.id, body: .clarify(clarification()), agent: .claudeCode, model: "haiku")
    let same = try store.saveProposal(taskId: task.id, body: .clarify(clarification()), agent: .claudeCode, model: "haiku")
    #expect(same == first)
    let second = try store.saveProposal(taskId: task.id, body: .question("Which bakery?"), agent: .claudeCode, model: "haiku")
    #expect(second.id != first.id)
    #expect(try store.pendingProposals() == [second]); #expect(try store.proposal(forTask: task.id) == second)
    _ = try store.clarify(task.id, as: Clarification(disposition: .someday))
    #expect(throws: LekonError.self) { try store.saveProposal(taskId: task.id, body: .question("x"), agent: .codex, model: "m") }
}

@Test func dismissLeavesTheTaskInInboxAndFreesTheSlot() throws {
    let store = try fresh()
    let (task, proposal) = try proposed(store, clarification())
    try store.dismiss(proposalId: proposal.id)
    #expect(try store.show(task.id).task.status == .inbox); #expect(try store.pendingProposals().isEmpty)
    #expect(throws: LekonError.self) { try store.dismiss(proposalId: proposal.id) }
    _ = try store.saveProposal(taskId: task.id, body: .question("again"), agent: .claudeCode, model: "haiku")
    #expect(try store.pendingProposals().count == 1)
}

@Test func validatorDegradesUnsafeAgentOutputToAQuestion() throws {
    let project = Project(id: "p1", title: "Q4", archived: false), context = Context(id: "c1", label: "Phone", archived: false)
    func clarify(_ extra: String) -> String { #"{"kind":"clarify","title":"Call dentist","disposition":"next_action",\#(extra)"# }
    #expect(isQuestion(parse(clarify(#""project_id":"nope"}"#), projects: [project])))
    #expect(isQuestion(parse(clarify(#""context_ids":["nope"]}"#), contexts: [context])))
    #expect(isQuestion(parse(clarify(#""due":"sometime soon"}"#))))
    #expect(isQuestion(parse("not json")))
    #expect(isQuestion(parse(#"{"kind":"clarify","title":"x","disposition":"scheduled"}"#)))
    #expect(isQuestion(parse(#"{"kind":"clarify","title":"x","disposition":"waiting_for","person":"  "}"#)))
    #expect(isQuestion(parse(#"{"kind":"clarify","title":"  ","disposition":"next_action"}"#)))
    #expect(isQuestion(parse(#"{"kind":"clarify","title":"x","disposition":"banish"}"#)))
    guard case .clarify(let ok) = parse(clarify(#""project_id":"p1","context_ids":["c1"],"due":"tomorrow 9am","today":true,"estimate_minutes":20}"#), projects: [project], contexts: [context]) else { Issue.record("expected clarify"); return }
    #expect(ok == ProposedClarification(title: "Call dentist", disposition: .nextAction(today: true), project: .existing(id: "p1"), contexts: [.existing(id: "c1")], due: "2026-10-31T09:00:00+09:00", estimateMinutes: 20))
}

@Test func aCreateContextMatchingAnExistingLabelBecomesExisting() throws {
    let context = Context(id: "c1", label: "Phone", archived: false)
    guard case .clarify(let body) = parse(#"{"kind":"clarify","title":"Call","disposition":"next_action","context_ids":["c1"],"new_contexts":["phone","Errands"]}"#, contexts: [context]) else { Issue.record("expected clarify"); return }
    #expect(body.contexts == [.existing(id: "c1"), .create(label: "Errands")])
}

@Test func newProjectAndContextAreMadeOnAcceptOnly() throws {
    let store = try fresh()
    let (task, proposal) = try proposed(store, clarification(project: .create(title: "Cake party"), contexts: [.create(label: "phone")]))
    #expect(try store.projects().isEmpty); #expect(try store.contexts().isEmpty)
    let filed = try store.accept(proposalId: proposal.id)
    #expect(try store.projects().map(\.title) == ["Cake party"]); #expect(filed.project == (try store.projects()[0].id)); #expect(filed.projectTitle == "Cake party")
    let phone = try store.contexts()
    #expect(phone.map(\.label) == ["phone"]); #expect(try store.show(task.id).task.tags == phone.map(\.id))
}

@Test func anArchivedContextWithTheSameLabelIsUnarchivedOnAccept() throws {
    let store = try fresh()
    let context = try store.saveContext(label: "Phone")
    try store.archiveContext(context.id)
    let (_, proposal) = try proposed(store, clarification(contexts: [.create(label: "phone")]))
    #expect(try store.contexts().isEmpty)
    let filed = try store.accept(proposalId: proposal.id)
    #expect(try store.contexts().map(\.id) == [context.id]); #expect(filed.tags == [context.id])
}

@Test func aFailureAnywhereInAcceptWritesNothing() throws {
    let store = try fresh()
    let (task, proposal) = try proposed(store, clarification(project: .existing(id: "missing"), contexts: [.create(label: "phone")]))
    #expect(throws: LekonError.self) { try store.accept(proposalId: proposal.id) }
    #expect(try store.contexts().isEmpty); #expect(try store.projects().isEmpty)
    #expect(try store.show(task.id).task.status == .inbox); #expect(try store.proposal(forTask: task.id) == proposal)
    #expect(throws: LekonError.self) { try store.accept(proposalId: proposal.id, edits: clarification("Call the bakery", .scheduled)) }
    #expect(try store.proposal(forTask: task.id) == proposal)
}

@Test func editsReplaceTheProposedFieldsAtAccept() throws {
    let store = try fresh()
    let (_, proposal) = try proposed(store, clarification())
    let filed = try store.accept(proposalId: proposal.id, edits: clarification("Order the cake", .someday))
    #expect(filed.title == "Order the cake"); #expect(filed.status == .someday)
}

@Test func triageOutcomesFileThroughTheirOwnPaths() throws {
    let store = try fresh()
    let (_, waiting) = try proposed(store, clarification("Call the bakery", .waitingFor(person: "Mina")), title: "hotel")
    let waited = try store.accept(proposalId: waiting.id)
    #expect(waited.status == .waitingFor); #expect(waited.waitingOn == "Mina"); #expect(waited.waitingSince == stamp)
    let (_, someday) = try proposed(store, clarification("Learn piano", .someday), title: "piano")
    #expect(try store.accept(proposalId: someday.id).status == .someday)
    let (_, scheduled) = try proposed(store, clarification("Dentist", .scheduled, due: "2026-11-03"), title: "dentist")
    let booked = try store.accept(proposalId: scheduled.id)
    #expect(booked.status == .scheduled); #expect(booked.due?.day == "2026-11-03")
    let (task, drop) = try proposed(store, clarification("Gym idea", .drop(reason: "not doing it")), title: "gym")
    let dropped = try store.accept(proposalId: drop.id)
    #expect(dropped.status == .dropped); #expect(dropped.droppedAt == stamp); #expect(dropped.id == task.id)
    #expect(dropped.notes == "from mom\n\nDropped: not doing it")
    #expect(try store.list(TaskQuery()).items.contains { $0.id == task.id } == false)
}

@Test func todayTrueWritesOneCommitmentForToday() throws {
    let store = try fresh()
    let (task, proposal) = try proposed(store, clarification("Call the bakery", .nextAction(today: true)))
    _ = try store.accept(proposalId: proposal.id)
    let commitments = try store.show(task.id).commitments
    #expect(commitments.count == 1); #expect(commitments[0].localDay == "2026-10-30"); #expect(commitments[0].withdrawnAt == nil)
    #expect(try store.today().committed.map(\.id) == [task.id])
    let (other, plain) = try proposed(store, clarification("Other", .nextAction(today: false)), title: "other")
    _ = try store.accept(proposalId: plain.id)
    #expect(try store.show(other.id).commitments.isEmpty)
}

@Test func aQuestionCannotBeAccepted() throws {
    let store = try fresh()
    let task = try store.capture(Capture(title: "asdf"))
    let proposal = try store.saveProposal(taskId: task.id, body: .question("What is this?"), agent: .claudeCode, model: "haiku")
    #expect(throws: LekonError.self) { try store.accept(proposalId: proposal.id) }
    #expect(try store.proposal(forTask: task.id) == proposal)
}

private final class Clock: @unchecked Sendable { var now = stamp }
private func dbURL() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite") }
private func states(_ store: LekonStore, _ task: String) throws -> [ProposalState] { try store.proposalHistory(forTask: task).map(\.state) }
/// A raw connection stands in for another writer, so it registers the sync clock like every connection that writes the store.
private func raw(_ url: URL, _ sql: String, _ arguments: StatementArguments = []) throws {
    var config = Configuration()
    config.prepareDatabase { $0.add(function: SyncBookkeeping.clockFunction(now: { Date() })) }
    try DatabaseQueue(path: url.path, configuration: config).write { try $0.execute(sql: sql, arguments: arguments) }
}
private func json(_ fields: String) -> String { #"{"kind":"clarify","title":"Call","disposition":"next_action"\#(fields.isEmpty ? "" : "," + fields)}"# }

// 1
@Test func nonAsciiDigitsInADueTextDegradeInsteadOfCrashing() throws {
    for due in ["today at ٣pm", "tomorrow ٩am", "today at 3:٠٥pm", "٢٠٢٦-١١-٠٣", "next fri ١٤:٣٠"] {
        #expect(isQuestion(parse(json(#""due":"\#(due)""#))), "\(due)")
        #expect(throws: LekonError.self) { try DateResolver(timeZone: zone).resolve(due, now: stamp) }
    }
}

// 2
@Test func scheduledCannotCarryTodayAndTheValidatorDropsTheFlagOffNextAction() throws {
    guard case .clarify(let scheduled) = parse(#"{"kind":"clarify","title":"Dentist","disposition":"scheduled","due":"2026-11-03","today":true}"#),
          case .clarify(let someday) = parse(#"{"kind":"clarify","title":"Piano","disposition":"someday","today":true}"#),
          case .clarify(let next) = parse(json(#""today":true"#)) else { Issue.record("expected clarify"); return }
    #expect(scheduled.disposition == .scheduled); #expect(someday.disposition == .someday); #expect(next.disposition == .nextAction(today: true))
    let store = try fresh()
    let (task, proposal) = try proposed(store, scheduled)
    _ = try store.accept(proposalId: proposal.id)
    #expect(try store.show(task.id).commitments.isEmpty)
}

// 4
@Test func everyWriteThatLeavesInboxMarksItsPendingProposalStale() throws {
    let clock = Clock()
    let store = try LekonStore.open(databaseURL: dbURL(), origin: "tests", now: { clock.now }, timeZone: zone)
    let (clarified, a) = try proposed(store, clarification(), title: "a")
    _ = try store.clarify(clarified.id, as: Clarification(disposition: .someday))
    let (completed, b) = try proposed(store, clarification(), title: "b")
    _ = try store.complete(completed.id)
    let (source, c) = try proposed(store, clarification(), title: "c")
    let (target, d) = try proposed(store, clarification(), title: "d")
    clock.now = stamp.addingTimeInterval(60)
    _ = try store.merge(source.id, into: target.id)
    for (task, id) in [(clarified, a.id), (completed, b.id), (source, c.id), (target, d.id)] {
        #expect(try states(store, task.id) == [.stale], "\(id)")
    }
    #expect(try store.pendingProposals().isEmpty)
    let (_, live) = try proposed(store, clarification(), title: "e")
    #expect(try store.pendingProposals() == [live])
}

// 5
@Test func theStoredBodyIsAVersionedFlatShapeAndABadRowIsSkippedAndMarkedStale() throws {
    let url = dbURL()
    let store = try LekonStore.open(databaseURL: url, origin: "tests", now: { stamp }, timeZone: zone)
    let (_, good) = try proposed(store, ProposedClarification(title: "Call", disposition: .waitingFor(person: "Mina"), project: .create(title: "Trip"), contexts: [.existing(id: "c"), .create(label: "phone")], due: "2026-11-03", estimateMinutes: 5, note: "n"), title: "good")
    let stored = try DatabaseQueue(path: url.path).read { try String.fetchOne($0, sql: "SELECT body FROM proposals WHERE id = ?", arguments: [good.id]) }!
    let object = try JSONSerialization.jsonObject(with: Data(stored.utf8)) as! [String: Any]
    #expect(object["v"] as? Int == 1); #expect(object["kind"] as? String == "clarify"); #expect(object["disposition"] as? String == "waiting_for")
    #expect(object["person"] as? String == "Mina"); #expect(object["new_project"] as? String == "Trip"); #expect(object["estimate_minutes"] as? Int == 5)
    #expect(stored.contains("_0") == false)
    let bad = try store.capture(Capture(title: "bad")), future = try store.capture(Capture(title: "future"))
    try raw(url, "INSERT INTO proposals VALUES ('x',?,?,?,'claude_code','m','pending',0)", [bad.id, bad.updatedAt.timeIntervalSince1970, #"{"clarify":{"_0":{"title":"t","disposition":{"delegate":{"to":"Mina"}},"contexts":[]}}}"#])
    try raw(url, "INSERT INTO proposals VALUES ('y',?,?,?,'claude_code','m','pending',0)", [future.id, future.updatedAt.timeIntervalSince1970, #"{"v":2,"kind":"question","question":"?"}"#])
    #expect(try store.pendingProposals() == [good])
    #expect(try store.proposal(forTask: bad.id) == nil); #expect(try store.proposal(forTask: future.id) == nil)
    let marked = try DatabaseQueue(path: url.path).read { try String.fetchAll($0, sql: "SELECT state FROM proposals WHERE id IN ('x','y')") }
    #expect(marked == ["stale", "stale"])
    _ = try store.saveProposal(taskId: bad.id, body: .question("again"), agent: .claudeCode, model: "m")
    #expect(try store.pendingProposals().count == 2)
}

@Test func aBadPendingRowDoesNotBlockSavingOrAccepting() throws {
    let url = dbURL()
    let store = try LekonStore.open(databaseURL: url, origin: "tests", now: { stamp }, timeZone: zone)
    let task = try store.capture(Capture(title: "t"))
    try raw(url, "INSERT INTO proposals VALUES ('x',?,?,'not json','claude_code','m','pending',0)", [task.id, task.updatedAt.timeIntervalSince1970])
    #expect(throws: LekonError.self) { try store.accept(proposalId: "x") }
    #expect(try store.proposalHistory(forTask: task.id).isEmpty)
    let saved = try store.saveProposal(taskId: task.id, body: .question("ok"), agent: .claudeCode, model: "m")
    #expect(try store.pendingProposals() == [saved])
}

// 6
@Test func aDropKeepsTheProposalsNoteAndEditedTitle() throws {
    let store = try fresh()
    let (task, proposal) = try proposed(store, ProposedClarification(title: "Gym membership idea", disposition: .drop(reason: "not doing it"), note: "keep the receipt"))
    let dropped = try store.accept(proposalId: proposal.id)
    #expect(dropped.id == task.id); #expect(dropped.title == "Gym membership idea")
    #expect(dropped.notes == "from mom\n\nkeep the receipt\n\nDropped: not doing it")
    let (_, edited) = try proposed(store, clarification(), title: "other")
    #expect(try store.accept(proposalId: edited.id, edits: ProposedClarification(title: "Renamed", disposition: .drop(reason: ""), note: "why")).title == "Renamed")
}

// 7
@Test func theAcceptedRowRecordsTheBodyThatWasFiled() throws {
    let store = try fresh()
    let (task, proposal) = try proposed(store, clarification())
    let edits = ProposedClarification(title: "Order cake", disposition: .someday, note: "edited")
    _ = try store.accept(proposalId: proposal.id, edits: edits)
    let row = try store.proposalHistory(forTask: task.id)[0]
    #expect(row.state == .accepted); #expect(row.body == .clarify(edits))
}

// 8
@Test func contextsAndProjectsMatchByUnicodeCaseFoldingInTheValidatorAndTheStore() throws {
    let store = try fresh()
    let context = try store.saveContext(label: "Été")
    try store.archiveContext(context.id)
    let (_, proposal) = try proposed(store, clarification(contexts: [.create(label: "été")]))
    let filed = try store.accept(proposalId: proposal.id)
    #expect(filed.tags == [context.id]); #expect(try store.contexts().map(\.id) == [context.id])
    let project = try store.saveProject(title: "Büro")
    let (_, again) = try proposed(store, clarification(project: .create(title: "büro")), title: "again")
    #expect(try store.accept(proposalId: again.id).project == project.id); #expect(try store.projects().count == 1)
    let body = parse(json(#""new_project":"q4","new_contexts":["ÉTÉ"]"#), projects: [Project(id: "p", title: "Q4", archived: false)], contexts: [Context(id: "c", label: "été", archived: false)])
    #expect(body == .clarify(ProposedClarification(title: "Call", disposition: .nextAction(today: false), project: .existing(id: "p"), contexts: [.existing(id: "c")])))
}

// 9
@Test func relativeDueIsResolvedWhenTheProposalIsValidatedNotWhenItIsAccepted() throws {
    let clock = Clock()
    let store = try LekonStore.open(databaseURL: dbURL(), origin: "tests", now: { clock.now }, timeZone: zone)
    let task = try store.capture(Capture(title: "x"))
    let day = ProposalValidator.parse(Data(json(#""due":"tomorrow""#).utf8), projects: [], contexts: [], now: clock.now, timeZone: zone)
    let instant = ProposalValidator.parse(Data(json(#""due":"tomorrow 9am""#).utf8), projects: [], contexts: [], now: clock.now, timeZone: zone)
    guard case .clarify(let a) = day, case .clarify(let b) = instant else { Issue.record("expected clarify"); return }
    #expect(a.due == "2026-10-31"); #expect(b.due == "2026-10-31T09:00:00+09:00")
    let saved = try store.saveProposal(taskId: task.id, body: instant, agent: .claudeCode, model: "m")
    clock.now = stamp.addingTimeInterval(3 * 86400)
    let filed = try store.accept(proposalId: saved.id)
    #expect(filed.due?.instant == ISO8601DateFormatter().date(from: "2026-10-31T00:00:00Z"))
}

// 10
@Test func untrustedFieldsAreCappedStrippedAndDegradeToAQuestion() throws {
    func long(_ n: Int) -> String { String(repeating: "a", count: n) }
    #expect(isQuestion(parse(#"{"kind":"clarify","title":"\#(long(501))","disposition":"next_action"}"#)))
    #expect(isQuestion(parse(json(#""note":"\#(long(2001))""#))))
    #expect(isQuestion(parse(#"{"kind":"clarify","title":"x","disposition":"waiting_for","person":"\#(long(201))"}"#)))
    #expect(isQuestion(parse(#"{"kind":"clarify","title":"x","disposition":"drop","reason":"\#(long(501))"}"#)))
    #expect(isQuestion(parse(json(#""new_project":"\#(long(101))""#))))
    #expect(isQuestion(parse(json(#""new_contexts":["\#(long(101))"]"#))))
    #expect(isQuestion(parse(#"{"kind":"clarify","title":"\u0000\u001b","disposition":"next_action"}"#)))
    guard case .clarify(let ok) = parse(#"{"kind":"clarify","title":"\#(long(500))","disposition":"next_action","note":"\#(long(2000))"}"#) else { Issue.record("limits are inclusive"); return }
    #expect(ok.title.count == 500)
    guard case .clarify(let clean) = parse(#"{"kind":"clarify","title":"Call\u0007 the\u001b[31m baker\ny","disposition":"next_action","note":"line one\nline\ttwo\u0000","new_project":"Tri\np","new_contexts":["pho\u0008ne"]}"#) else { Issue.record("expected clarify"); return }
    #expect(clean.title == "Call the[31m bakery"); #expect(clean.note == "line one\nlinetwo")
    #expect(clean.project == .create(title: "Trip")); #expect(clean.contexts == [.create(label: "phone")])
}

// 11
@Test func acceptGoesStaleWhenTheTaskWasEditedButStayedInInbox() throws {
    let clock = Clock()
    let url = dbURL()
    let store = try LekonStore.open(databaseURL: url, origin: "tests", now: { clock.now }, timeZone: zone)
    let target = try store.capture(Capture(title: "bakery")), other = try store.capture(Capture(title: "bakery 2"))
    let viaMerge = try store.saveProposal(taskId: target.id, body: .clarify(clarification()), agent: .claudeCode, model: "m")
    clock.now = stamp.addingTimeInterval(60)
    _ = try store.merge(other.id, into: target.id)
    #expect(try store.show(target.id).task.status == .inbox)
    #expect(throws: LekonError.self) { try store.accept(proposalId: viaMerge.id) }
    #expect(try states(store, target.id) == [.stale]); #expect(try store.show(target.id).task.status == .inbox)
    let direct = try store.capture(Capture(title: "direct"))
    let pending = try store.saveProposal(taskId: direct.id, body: .clarify(clarification(contexts: [.create(label: "phone")])), agent: .claudeCode, model: "m")
    try raw(url, "UPDATE tasks SET updated_at = updated_at + 5 WHERE id = ?", [direct.id])
    #expect(throws: LekonError.self) { try store.accept(proposalId: pending.id) }
    #expect(try states(store, direct.id) == [.stale]); #expect(try store.contexts().isEmpty)
}

@Test func savingThroughTheStoreResolvesRelativeDueSoALateAcceptFilesTheOriginalDay() throws {
    let clock = Clock()
    let store = try LekonStore.open(databaseURL: dbURL(), origin: "tests", now: { clock.now }, timeZone: zone)
    let task = try store.capture(Capture(title: "x")), timed = try store.capture(Capture(title: "y"))
    let day = try store.saveProposal(taskId: task.id, body: .clarify(clarification(due: "tomorrow")), agent: .claudeCode, model: "m")
    let instant = try store.saveProposal(taskId: timed.id, body: .clarify(clarification(due: "tomorrow 9am")), agent: .claudeCode, model: "m")
    guard case .clarify(let storedDay) = day.body, case .clarify(let storedInstant) = instant.body else { Issue.record("expected clarify"); return }
    #expect(storedDay.due == "2026-10-31"); #expect(storedInstant.due == "2026-10-31T09:00:00+09:00")
    clock.now = stamp.addingTimeInterval(3 * 86400)
    #expect(try store.accept(proposalId: day.id).due?.day == "2026-10-31")
    #expect(try store.accept(proposalId: instant.id).due?.instant == ISO8601DateFormatter().date(from: "2026-10-31T00:00:00Z"))
}

@Test func savingThroughTheStoreAppliesTheCapsAndStripping() throws {
    let store = try fresh()
    let long = try store.capture(Capture(title: "a")), dirty = try store.capture(Capture(title: "b")), badDue = try store.capture(Capture(title: "c"))
    let tooLong = try store.saveProposal(taskId: long.id, body: .clarify(clarification(String(repeating: "a", count: 501))), agent: .claudeCode, model: "m")
    #expect(isQuestion(tooLong.body))
    let saved = try store.saveProposal(taskId: dirty.id, body: .clarify(ProposedClarification(title: "Call\u{7} the\u{202E} baker\u{200B}y", disposition: .drop(reason: "no\u{0}pe"), note: "a\nb\u{1b}")), agent: .claudeCode, model: "m")
    #expect(saved.body == .clarify(ProposedClarification(title: "Call the bakery", disposition: .drop(reason: "nope"), note: "a\nb")))
    #expect(isQuestion(try store.saveProposal(taskId: badDue.id, body: .clarify(clarification(due: "sometime soon")), agent: .claudeCode, model: "m").body))
    #expect(try store.pendingProposals().count == 3)
}

@Test func aCreateProjectMatchingAnArchivedTitleUnarchivesAndReusesIt() throws {
    let store = try fresh()
    let project = try store.saveProject(title: "Büro")
    try store.archiveProject(project.id)
    let (_, proposal) = try proposed(store, clarification(project: .create(title: "BÜRO")))
    #expect(try store.projects().isEmpty)
    let filed = try store.accept(proposalId: proposal.id)
    #expect(filed.project == project.id); #expect(try store.projects().map(\.id) == [project.id])
    let (_, active) = try proposed(store, clarification(project: .create(title: "büro")), title: "again")
    #expect(try store.accept(proposalId: active.id).project == project.id); #expect(try store.projects().count == 1)
}

@Test func invisibleFormatCharactersAreStrippedButJoinersSurvive() throws {
    guard case .clarify(let clean) = parse(#"{"kind":"clarify","title":"A‮B​C⁦D⁩E﻿F","disposition":"next_action","note":"👩‍💻 ‌ok"}"#) else { Issue.record("expected clarify"); return }
    #expect(clean.title == "ABCDEF"); #expect(clean.note == "👩\u{200D}💻 \u{200C}ok")
    let store = try fresh()
    let (_, proposal) = try proposed(store, clarification("A\u{202E}B\u{200B}C"))
    #expect(proposal.body == .clarify(clarification("ABC")))
}

@Test func acceptSanitizesEditsAndRefusesWhatFailsTheLimits() throws {
    let store = try fresh()
    let (task, proposal) = try proposed(store, clarification())
    for bad in [clarification(String(repeating: "a", count: 501)), clarification("\u{202E}"), clarification(due: "sometime soon")] {
        #expect(throws: LekonError.self) { try store.accept(proposalId: proposal.id, edits: bad) }
    }
    #expect(try store.show(task.id).task.status == .inbox); #expect(try store.proposal(forTask: task.id) == proposal)
    let filed = try store.accept(proposalId: proposal.id, edits: ProposedClarification(title: "Order\u{202E} cake\u{0007}", disposition: .nextAction(today: false), due: "tomorrow"))
    #expect(filed.title == "Order cake"); #expect(filed.due?.day == "2026-10-31")
    #expect(try store.proposalHistory(forTask: task.id)[0].body == .clarify(ProposedClarification(title: "Order cake", disposition: .nextAction(today: false), due: "2026-10-31")))
}

@Test func aSaveExpectingAnOlderTaskStampWritesNothingAndReportsStale() throws {
    let url = dbURL()
    let store = try LekonStore.open(databaseURL: url, origin: "tests", now: { stamp }, timeZone: zone)
    let task = try store.capture(Capture(title: "call dentist"))
    try raw(url, "UPDATE tasks SET title = 'cancel dentist appointment', updated_at = updated_at + 5 WHERE id = ?", [task.id])
    #expect(try store.saveProposal(taskId: task.id, body: .clarify(clarification()), agent: .claudeCode, model: "m", expectedTaskUpdatedAt: task.updatedAt) == .stale)
    #expect(try store.proposal(forTask: task.id) == nil)
    let edited = try store.show(task.id).task
    guard case .saved(let proposal) = try store.saveProposal(taskId: task.id, body: .clarify(clarification()), agent: .claudeCode, model: "m", expectedTaskUpdatedAt: edited.updatedAt) else {
        Issue.record("A save with the current stamp must store the proposal.")
        return
    }
    #expect(proposal.taskUpdatedAt == edited.updatedAt)
    #expect(try store.proposal(forTask: task.id) == proposal)
}

@Test func inboxTaskIdsWithoutProposalSkipsPendingDismissedAndAcceptedAndReturnsEditedStaleOnes() throws {
    let clock = Clock()
    let store = try LekonStore.open(databaseURL: dbURL(), origin: "tests", now: { clock.now }, timeZone: zone)
    let fresh = try store.capture(Capture(title: "fresh item"))
    let (dismissedTask, dismissed) = try proposed(store, clarification(), title: "dismissed item")
    try store.dismiss(proposalId: dismissed.id)
    let (acceptedTask, accepted) = try proposed(store, clarification(), title: "accepted item")
    _ = try store.accept(proposalId: accepted.id)
    let questioned = try store.capture(Capture(title: "questioned item"))
    _ = try store.saveProposal(taskId: questioned.id, body: .question("What is this?"), agent: .claudeCode, model: "m")
    let timedOut = try store.capture(Capture(title: "timed out item"))
    _ = try store.saveProposal(taskId: timedOut.id, body: .question("The suggestion took too long. What should this item become?"), agent: .claudeCode, model: "m")
    let edited = try store.capture(Capture(title: "edited item")), other = try store.capture(Capture(title: "other item"))
    _ = try store.saveProposal(taskId: edited.id, body: .clarify(clarification()), agent: .claudeCode, model: "m")
    #expect(try store.inboxTaskIdsWithoutProposal() == [fresh.id, other.id])
    clock.now = stamp.addingTimeInterval(60)
    _ = try store.merge(other.id, into: edited.id)
    #expect(try states(store, edited.id) == [.stale])
    #expect(try store.inboxTaskIdsWithoutProposal() == [fresh.id, edited.id])
    #expect(!(try store.inboxTaskIdsWithoutProposal()).contains(dismissedTask.id))
    #expect(!(try store.inboxTaskIdsWithoutProposal()).contains(acceptedTask.id))
    _ = try store.saveProposal(taskId: edited.id, body: .clarify(clarification()), agent: .claudeCode, model: "m")
    #expect(try store.inboxTaskIdsWithoutProposal() == [fresh.id])
}

@Test func needsProposalAgreesWithTheBulkQuery() throws {
    let clock = Clock()
    let store = try LekonStore.open(databaseURL: dbURL(), origin: "tests", now: { clock.now }, timeZone: zone)
    let fresh = try store.capture(Capture(title: "fresh"))
    let (dismissed, d) = try proposed(store, clarification(), title: "dismissed"); try store.dismiss(proposalId: d.id)
    let (pending, _) = try proposed(store, clarification(), title: "pending")
    let (accepted, a) = try proposed(store, clarification(), title: "accepted"); _ = try store.accept(proposalId: a.id)
    let edited = try store.capture(Capture(title: "edited")), scrap = try store.capture(Capture(title: "scrap"))
    _ = try store.saveProposal(taskId: edited.id, body: .clarify(clarification()), agent: .claudeCode, model: "m")
    clock.now = stamp.addingTimeInterval(60)
    _ = try store.merge(scrap.id, into: edited.id)
    let all = [fresh, dismissed, pending, accepted, edited, scrap]
    let needing = Set(try store.inboxTaskIdsWithoutProposal())
    #expect(needing == [fresh.id, edited.id])
    for task in all { #expect(try store.needsProposal(taskId: task.id) == needing.contains(task.id), "\(task.title)") }
    #expect(try store.needsProposal(taskId: "missing") == false)
}

@Test func theEligibilityQueryUsesAnIndexAndScalesLinearly() throws {
    let url = dbURL()
    let store = try LekonStore.open(databaseURL: url, origin: "tests", now: { stamp }, timeZone: zone)
    for i in 0..<1500 {
        let task = try store.capture(Capture(title: "item \(i) \(UUID().uuidString)"))
        if i % 3 != 0 { _ = try store.saveProposal(taskId: task.id, body: .clarify(clarification()), agent: .claudeCode, model: "m") }
    }
    let clock = ContinuousClock(), start = clock.now
    #expect(try store.inboxTaskIdsWithoutProposal().count == 500)
    #expect(start.duration(to: clock.now) < .milliseconds(250))
    let plan = try DatabaseQueue(path: url.path).read { try Row.fetchAll($0, sql: "EXPLAIN QUERY PLAN SELECT 1 FROM proposals WHERE task_id = ?", arguments: ["x"]).map { $0["detail"] as String } }
    #expect(plan.joined().contains("proposals_task"), "\(plan)")
}

@Test func acceptTakesTheUsersFinalNotesInTheSameTransaction() throws {
    let store = try fresh()
    let (kept, keptProposal) = try proposed(store, ProposedClarification(title: "Call", disposition: .nextAction(today: false), note: "ai note"), title: "kept")
    #expect(try store.accept(proposalId: keptProposal.id, edits: ProposedClarification(title: "Call", disposition: .nextAction(today: false), note: "ai note"), notes: .set("user text\n\nai note")).notes == "user text\n\nai note")
    #expect(try store.show(kept.id).task.notes == "user text\n\nai note")
    let (cleared, clearedProposal) = try proposed(store, clarification(), title: "cleared")
    #expect(try store.accept(proposalId: clearedProposal.id, notes: .clear).notes == nil)
    #expect(try store.show(cleared.id).task.notes == nil)
    let (untouched, untouchedProposal) = try proposed(store, clarification(), title: "untouched")
    #expect(try store.accept(proposalId: untouchedProposal.id, notes: .unchanged).notes == "from mom")
    #expect(try store.show(untouched.id).task.notes == "from mom")
}

@Test func aDropKeepsTheUsersNotesBeforeTheDropReason() throws {
    let store = try fresh()
    let value = ProposedClarification(title: "Gym", disposition: .drop(reason: "not doing it"))
    let (edited, editedProposal) = try proposed(store, value, title: "gym")
    #expect(try store.accept(proposalId: editedProposal.id, edits: value, notes: .set("User text")).notes == "User text\n\nDropped: not doing it")
    #expect(try store.show(edited.id).task.status == .dropped)
    let (cleared, clearedProposal) = try proposed(store, value, title: "gym 2")
    #expect(try store.accept(proposalId: clearedProposal.id, edits: value, notes: .clear).notes == "Dropped: not doing it")
    let bare = ProposedClarification(title: "Gym", disposition: .drop(reason: ""))
    let (empty, emptyProposal) = try proposed(store, bare, title: "gym 3")
    #expect(try store.accept(proposalId: emptyProposal.id, edits: bare, notes: .clear).notes == nil)
    #expect(try store.show(cleared.id).task.notes == "Dropped: not doing it"); #expect(try store.show(empty.id).task.notes == nil)
    let (plain, plainProposal) = try proposed(store, value, title: "gym 4")
    #expect(try store.accept(proposalId: plainProposal.id).notes == "from mom\n\nDropped: not doing it")
    #expect(try store.show(plain.id).task.notes == "from mom\n\nDropped: not doing it")
}

@Test func aFailureWhileAcceptingWithNotesCommitsNothing() throws {
    let url = dbURL()
    let store = try LekonStore.open(databaseURL: url, origin: "tests", now: { stamp }, timeZone: zone)
    let (task, proposal) = try proposed(store, clarification(project: .create(title: "Cakes"), contexts: [.create(label: "phone")]))
    try raw(url, "CREATE TRIGGER fail_accept BEFORE UPDATE OF state ON proposals WHEN NEW.state = 'accepted' BEGIN SELECT RAISE(ABORT, 'injected'); END")
    #expect(throws: (any Error).self) { try store.accept(proposalId: proposal.id, notes: .set("typed")) }
    let after = try store.show(task.id).task
    #expect(after.status == .inbox); #expect(after.notes == "from mom"); #expect(after.title == "bakery")
    #expect(try store.proposal(forTask: task.id)?.id == proposal.id)
    #expect(try store.projects().isEmpty); #expect(try store.contexts().isEmpty)
}

@Test func aBackgroundSaveNeverRecreatesWhatTheUserAlreadyAnswered() throws {
    let store = try fresh()
    let task = try store.capture(Capture(title: "gym"))
    let first = try store.saveProposal(taskId: task.id, body: .clarify(clarification()), agent: .claudeCode, model: "m", expectedTaskUpdatedAt: task.updatedAt)
    guard case .saved(let saved) = first else { Issue.record("expected saved"); return }
    #expect(try store.saveProposal(taskId: task.id, body: .clarify(clarification("Other")), agent: .claudeCode, model: "m", expectedTaskUpdatedAt: task.updatedAt) == .notNeeded)
    #expect(try store.proposal(forTask: task.id) == saved)
    try store.dismiss(proposalId: saved.id)
    #expect(try store.saveProposal(taskId: task.id, body: .clarify(clarification("Other")), agent: .claudeCode, model: "m", expectedTaskUpdatedAt: task.updatedAt) == .notNeeded)
    #expect(try store.pendingProposals().isEmpty)
    let direct = try store.saveProposal(taskId: task.id, body: .question("Bar path?"), agent: .claudeCode, model: "m")
    #expect(try store.proposal(forTask: task.id) == direct)
}

@Test func inboxTasksReturnsOnlyInboxRowsOldestFirst() throws {
    let store = try fresh()
    let first = try store.capture(Capture(title: "first")), filed = try store.capture(Capture(title: "filed")), last = try store.capture(Capture(title: "last"))
    _ = try store.clarify(filed.id, as: Clarification(disposition: .someday))
    #expect(try store.inboxTasks().map(\.id) == [first.id, last.id])
}
