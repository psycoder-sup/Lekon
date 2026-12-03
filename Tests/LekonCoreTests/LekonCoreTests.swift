import Foundation
import Testing
@testable import LekonCore

private let zone = TimeZone(identifier: "Asia/Seoul")!
private func instant(_ value: String) -> Date { ISO8601DateFormatter().date(from:value)! }
private func fresh(now: Date = instant("2026-10-30T03:00:00Z"), origin: String = "tests") throws -> LekonStore {
    try .open(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite"),origin:origin,now:{now},timeZone:zone)
}
@Test func captureRetryUsesOriginalInputAndPreservesSource() throws {
    let store = try fresh()
    let task = try store.capture(Capture(title:"cake",notes:"original",clientReference:"retry"))
    _ = try store.clarify(task.id,as:Clarification(title:"Call bakery",disposition:.nextAction))
    let retry = try store.capture(Capture(title:"cake",notes:"original",clientReference:"retry"))
    #expect(retry.id == task.id); #expect(retry.title == "Call bakery"); #expect(retry.source == "tests")
    #expect(throws:LekonError.self) { try store.capture(Capture(title:"other",clientReference:"retry")) }
}
@Test func countMatchesTheListedTasksOfOneStatus() throws {
    let store = try fresh()
    #expect(try store.count(status:.nextAction) == 0)
    for title in ["one","two","three"] { _ = try store.clarify(try store.capture(Capture(title:title)).id,as:Clarification(disposition:.nextAction)) }
    let done = try store.list(TaskQuery(status:.nextAction)).items[0]
    _ = try store.complete(done.id); _ = try store.capture(Capture(title:"unclarified"))
    #expect(try store.count(status:.nextAction) == 2); #expect(try store.count(status:.nextAction) == store.list(TaskQuery(status:.nextAction)).items.count)
    #expect(try store.count(status:.inbox) == 1); #expect(try store.count(status:.done) == 1)
}
@Test func clarificationIsAtomicAndUpdatePreservesAbsentFields() throws {
    let store = try fresh(), task = try store.capture(Capture(title:"Mom"))
    #expect(throws:LekonError.self) { try store.clarify(task.id,as:Clarification(disposition:.nextAction,project:.create("Birthday"),tags:["unknown"])) }
    #expect(try store.projects().isEmpty); #expect(try store.show(task.id).task.status == .inbox)
    #expect(throws:LekonError.self) { try store.update(task.id,with:TaskPatch(title:"Skip clarify")) }
    _ = try store.clarify(task.id,as:Clarification(disposition:.nextAction,due:"tomorrow 9am",estimateMinutes:20))
    var patch = TaskPatch(title:"Call Mom"); patch.notes = .set("Keep this"); patch.due = .clear
    let edited = try store.update(task.id,with:patch)
    #expect(edited.due == nil); #expect(edited.estimateMinutes == 20); #expect(edited.notes == "Keep this")
    var invalid = TaskPatch(status:.scheduled); invalid.due = .clear
    #expect(throws:LekonError.self) { try store.update(task.id,with:invalid) }
    #expect(try store.show(task.id).task.status == .nextAction)
}
@Test func todayIsDisjointAndCommitmentsExpireWithoutMutation() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite")
    let stamp = instant("2026-10-30T03:00:00Z")
    let store = try LekonStore.open(databaseURL:url,origin:"tests",now:{stamp},timeZone:zone)
    let task = try store.capture(Capture(title:"Do it"))
    _ = try store.clarify(task.id,as:Clarification(disposition:.nextAction,due:"today"))
    _ = try store.commitToday(task.id); _ = try store.commitToday(task.id)
    var today = try store.today()
    #expect(today.must.count == 1); #expect(today.committed.isEmpty); #expect(today.available.isEmpty); #expect(today.committedTotal == 1)
    let done = try store.complete(task.id); let again = try store.complete(task.id)
    #expect(done == again)
    today = try store.today(); #expect(today.committedDone == 1); #expect(today.committed.count == 1)
    let tomorrow = try LekonStore.open(databaseURL:url,now:{stamp.addingTimeInterval(86400)},timeZone:zone)
    #expect(try tomorrow.today().committedTotal == 0)
    #expect(try tomorrow.show(task.id).commitments.count == 1)
}
@Test func keysetCursorExcludesLaterCapturesAndBindsFilters() throws {
    let store = try fresh()
    for n in 0..<5 { _ = try store.capture(Capture(title:"Task \(n)")) }
    let first = try store.list(TaskQuery(limit:2))
    #expect(first.items.count == 2); #expect(first.nextCursor != nil)
    _ = try store.capture(Capture(title:"Later"))
    let second = try store.list(TaskQuery(limit:2,cursor:first.nextCursor))
    let third = try store.list(TaskQuery(limit:2,cursor:second.nextCursor))
    #expect(third.items.count == 1); #expect(third.nextCursor == nil)
    #expect(Set((first.items + second.items + third.items).map(\.id)).count == 5)
    #expect(throws:LekonError.self) { try store.list(TaskQuery(status:.nextAction,limit:2,cursor:first.nextCursor)) }
}
@Test func searchIsLiteralAndContextsAreResolved() throws {
    let store = try fresh(), context = try store.saveContext(label:"@home")
    let task = try store.capture(Capture(title:"100% _done",notes:"literal"))
    _ = try store.clarify(task.id,as:Clarification(disposition:.nextAction,tags:["@home"]))
    #expect(try store.search("%").count == 1); #expect(try store.search("missing").isEmpty)
    #expect(try store.list(TaskQuery(tag:context.id)).items.count == 1)
    #expect(try store.today(availableContexts:[context.id]).available.count == 1)
    #expect(try store.today(availableContexts:["other"]).available.isEmpty)
}
@Test func waitingAgeSurvivesUnrelatedEditAndReviewDoesNotMarkReviewed() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite")
    let stamp = instant("2026-09-01T03:00:00Z")
    let early = try LekonStore.open(databaseURL:url,now:{stamp},timeZone:zone)
    let task = try early.capture(Capture(title:"Invoice"))
    _ = try early.clarify(task.id,as:Clarification(disposition:.waitingFor("Sam")))
    let laterStamp = instant("2026-10-30T03:00:00Z")
    let later = try LekonStore.open(databaseURL:url,now:{laterStamp},timeZone:zone)
    _ = try later.update(task.id,with:TaskPatch(title:"Invoice followup"))
    #expect(try later.review().staleWaiting.count == 1)
    #expect(try later.review().staleWaiting.count == 1)
}
@Test func datesUseLocalCalendarAndRejectAmbiguity() throws {
    let dates = DateResolver(timeZone:zone), now = instant("2026-10-30T03:00:00Z")
    #expect(try dates.resolve("tomorrow",now:now).day == "2026-10-31")
    #expect(try dates.resolve("next fri",now:now).day == "2026-11-06")
    #expect(try dates.resolve("tomorrow 9am",now:now).instant == instant("2026-10-31T00:00:00Z"))
    #expect(throws:LekonError.self) { try dates.resolve("2026-02-30",now:now) }
    #expect(throws:LekonError.self) { try dates.resolve("11/3",now:now) }
    let dst = DateResolver(timeZone:TimeZone(identifier:"America/New_York")!)
    #expect(throws:LekonError.self) { try dst.resolve("tomorrow 2:30am",now:instant("2026-03-07T12:00:00Z")) }
}
@Test func dueWaitingBelongsToMustAndTimestampFilterUsesInstant() throws {
    let store = try fresh(), task = try store.capture(Capture(title:"Follow up"))
    _ = try store.clarify(task.id,as:Clarification(disposition:.waitingFor("Sam"),due:"today 9am"))
    #expect(try store.today().must.map(\.id) == [task.id])
    #expect(try store.list(TaskQuery(dueBefore:"2026-10-30T10:00:00+09:00")).items.count == 1)
    #expect(try store.list(TaskQuery(dueBefore:"2026-10-30T08:00:00+09:00")).items.isEmpty)
}
@Test func changingWaitingPersonResetsWaitingAge() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite")
    let earlyStamp = instant("2026-09-01T03:00:00Z"), laterStamp = instant("2026-10-30T03:00:00Z")
    let early = try LekonStore.open(databaseURL:url,now:{earlyStamp},timeZone:zone)
    let task = try early.capture(Capture(title:"Invoice"))
    _ = try early.clarify(task.id,as:Clarification(disposition:.waitingFor("Sam")))
    let later = try LekonStore.open(databaseURL:url,now:{laterStamp},timeZone:zone)
    var patch = TaskPatch(); patch.waitingOn = .set("Alex")
    #expect(try later.update(task.id,with:patch).waitingSince == laterStamp)
    #expect(try later.review().staleWaiting.isEmpty)
}
@Test func independentStoresPreserveOtherFieldsAndNamespaceCaptureKeys() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite")
    let a = try LekonStore.open(databaseURL:url,origin:"a"), b = try LekonStore.open(databaseURL:url,origin:"b")
    let first = try a.capture(Capture(title:"Original",clientReference:"key"))
    let second = try b.capture(Capture(title:"Original",clientReference:"key"))
    #expect(first.id != second.id)
    _ = try a.clarify(first.id,as:Clarification(disposition:.nextAction,duplicates:.allow))
    var notes = TaskPatch(); notes.notes = .set("MCP wrote this")
    _ = try b.update(first.id,with:notes)
    _ = try a.update(first.id,with:TaskPatch(title:"App wrote this"))
    let read = try b.show(first.id).task
    #expect(read.title == "App wrote this"); #expect(read.notes == "MCP wrote this"); #expect(read.source == "a")
}
@Test func reopeningClearsTodaysCompletionButPreservesEarlierHistory() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite")
    let dayOne = instant("2026-10-29T03:00:00Z"), dayTwo = instant("2026-10-30T03:00:00Z")
    let yesterday = try LekonStore.open(databaseURL:url,now:{dayOne},timeZone:zone)
    let task = try yesterday.capture(Capture(title:"Repeat manually"))
    _ = try yesterday.clarify(task.id,as:Clarification(disposition:.nextAction))
    _ = try yesterday.commitToday(task.id); _ = try yesterday.complete(task.id)
    let today = try LekonStore.open(databaseURL:url,now:{dayTwo},timeZone:zone)
    _ = try today.update(task.id,with:TaskPatch(status:.nextAction))
    _ = try today.commitToday(task.id); _ = try today.complete(task.id)
    #expect(try today.today().committedDone == 1)
    _ = try today.update(task.id,with:TaskPatch(status:.nextAction))
    #expect(try today.today().committedDone == 0)
    let history = try today.show(task.id).commitments
    #expect(history[0].completedAt != nil); #expect(history[1].completedAt == nil)
}
@Test func timestampGrammarRequiresOffsetAndValidDate() throws {
    let dates = DateResolver(timeZone:zone), now = instant("2026-10-30T03:00:00Z")
    #expect(try dates.resolve(" 2026-11-03T09:00:00+09:00 ",now:now).instant == instant("2026-11-03T00:00:00Z"))
    #expect(throws:LekonError.self) { try dates.resolve("2026-11-03T09:00:00",now:now) }
    #expect(throws:LekonError.self) { try dates.resolve("2026-02-30T09:00:00Z",now:now) }
}
@Test func resultsCarryTheCurrentProjectTitle() throws {
    let store = try fresh(), other = try store.saveProject(title:"Garden")
    let task = try store.capture(Capture(title:"Plant bulbs"))
    let clarified = try store.clarify(task.id,as:Clarification(disposition:.nextAction,project:.create("Spring")))
    #expect(clarified.projectTitle == "Spring")
    #expect(try store.search("bulbs").map(\.projectTitle) == ["Spring"])
    var patch = TaskPatch(); patch.project = .set(.existing(other.id))
    #expect(try store.update(task.id,with:patch).projectTitle == "Garden")
    #expect(try store.list().items.map(\.projectTitle) == ["Garden"])
    patch.project = .clear
    #expect(try store.update(task.id,with:patch).projectTitle == nil)
}
@Test func archivingAProjectKeepsItsTasksAndNeedsAnExactId() throws {
    let store = try fresh(), garden = try store.saveProject(title:"Garden"), kept = try store.saveProject(title:"Kitchen")
    let task = try store.capture(Capture(title:"Plant bulbs"))
    _ = try store.clarify(task.id,as:Clarification(disposition:.nextAction,project:.existing(garden.id)))
    #expect(throws:LekonError.self) { try store.archiveProject("Garden") }
    #expect(try store.projects().map(\.id).sorted() == [garden.id,kept.id].sorted())
    #expect(try store.archiveProject(garden.id) == Project(id:garden.id,title:"Garden",archived:true))
    #expect(try store.archiveProject(garden.id).archived)
    #expect(try store.projects().map(\.id) == [kept.id])
    let after = try store.show(task.id).task
    #expect(after.status == .nextAction); #expect(after.project == garden.id); #expect(after.projectTitle == "Garden")
    #expect(try store.list().items.map(\.id).contains(task.id))
    let shed = try store.saveProject(title:"Shed")
    #expect(try store.review().stalledProjects.map(\.id).contains(shed.id))
    try store.archiveProject(shed.id)
    #expect(!(try store.review().stalledProjects.map(\.id).contains(shed.id)))
    var patch = TaskPatch(); patch.project = .set(.existing(garden.id))
    #expect(throws:LekonError.self) { try store.update(task.id,with:patch) }
    #expect(throws:LekonError.self) { try store.archiveProject("no-such-project") }
}
@Test func clarifySetsPreservesAndClearsNotes() throws {
    let store = try fresh()
    let kept = try store.capture(Capture(title:"Book flights",notes:"captured"))
    #expect(try store.clarify(kept.id,as:Clarification(disposition:.nextAction)).notes == "captured")
    let replaced = try store.capture(Capture(title:"Renew passport",notes:"captured"))
    #expect(try store.clarify(replaced.id,as:Clarification(disposition:.nextAction,notes:.set("photo first"))).notes == "photo first")
    let cleared = try store.capture(Capture(title:"Call dentist",notes:"captured"))
    #expect(try store.clarify(cleared.id,as:Clarification(disposition:.nextAction,notes:.clear)).notes == nil)
}
@Test func mergeKeepsNotesAndIsNotACompletion() throws {
    let store = try fresh()
    let kept = try store.capture(Capture(title:"Draft talk",notes:"outline done"))
    let duplicate = try store.capture(Capture(title:"Draft the talk",notes:"start at slide 6"))
    for task in [kept,duplicate] { _ = try store.clarify(task.id,as:Clarification(disposition:.nextAction,duplicates:.allow)); _ = try store.commitToday(task.id) }
    let result = try store.merge(duplicate.id,into:kept.id)
    #expect(result.task.notes == "outline done\n\nMerged from: Draft the talk\nstart at slide 6")
    #expect(result.merged.status == .dropped); #expect(result.merged.mergedInto == kept.id)
    #expect(result.merged.completedAt == nil); #expect(result.merged.droppedAt != nil)
    #expect(try store.show(duplicate.id).task == result.merged)
    let today = try store.today()
    #expect(today.committedTotal == 1); #expect(today.committedDone == 0)
    #expect(today.committed.map(\.id) == [kept.id])
    #expect(try store.review().commitmentStats.completed == 0)
    #expect(throws:LekonError.self) { try store.merge(kept.id,into:kept.id) }
    #expect(throws:LekonError.self) { try store.merge(kept.id,into:duplicate.id) }
    #expect(try store.update(duplicate.id,with:TaskPatch(status:.nextAction)).mergedInto == nil)
}
@Test func mergeWithSameTitleCarriesOnlyNotes() throws {
    let store = try fresh()
    let kept = try store.capture(Capture(title:"Pay rent"))
    let duplicate = try store.capture(Capture(title:"Pay rent",notes:"landlord changed account"))
    #expect(try store.merge(duplicate.id,into:kept.id).task.notes == "landlord changed account")
    let bare = try store.capture(Capture(title:"Pay rent"))
    #expect(try store.merge(bare.id,into:kept.id).task.notes == "landlord changed account")
}
@Test func clarifyRefusesLikelyDuplicatesUntilConfirmedDistinct() throws {
    let store = try fresh()
    for (existing,incoming) in [("Draft the talk","Draft talk"),("1부 수정·검수","1부 6장부터 수정·검수")] {
        let original = try store.capture(Capture(title:existing))
        _ = try store.clarify(original.id,as:Clarification(disposition:.nextAction,due:"2026-11-05"))
        let scrap = try store.capture(Capture(title:incoming,notes:"from chat"))
        let attempt = Clarification(disposition:.nextAction,notes:.set("changed"),project:.create("Talk"))
        let refusal = try #require(throws:LekonError.self) { try store.clarify(scrap.id,as:attempt) }
        #expect(refusal.message.contains(original.id)); #expect(refusal.message.contains(scrap.id))
        #expect(refusal.message.contains("confirm_distinct")); #expect(refusal.message.contains("merge"))
        let untouched = try store.show(scrap.id).task
        #expect(untouched.status == .inbox); #expect(untouched.notes == "from chat"); #expect(try store.projects().isEmpty)
        var confirmed = attempt; confirmed.duplicates = .allow
        #expect(try store.clarify(scrap.id,as:confirmed).status == .nextAction)
        try store.projects().forEach { try store.archiveProject($0.id) }
    }
}
@Test func onlyActiveSimilarTasksAreDuplicateCandidates() throws {
    let store = try fresh()
    let done = try store.capture(Capture(title:"Renew passport")), dropped = try store.capture(Capture(title:"Renew the passport"))
    for task in [done,dropped] { _ = try store.clarify(task.id,as:Clarification(disposition:.nextAction,duplicates:.allow)) }
    _ = try store.complete(done.id); _ = try store.update(dropped.id,with:TaskPatch(status:.dropped))
    let again = try store.capture(Capture(title:"Renew passport"))
    #expect(try store.clarify(again.id,as:Clarification(disposition:.nextAction)).status == .nextAction)
    let unrelated = try store.capture(Capture(title:"Book flights"))
    #expect(try store.clarify(unrelated.id,as:Clarification(disposition:.nextAction)).status == .nextAction)
    _ = try store.capture(Capture(title:"Call Mom"))
    let sibling = try store.capture(Capture(title:"call mom!"))
    #expect(throws:LekonError.self) { try store.clarify(sibling.id,as:Clarification(disposition:.nextAction)) }
}
@Test func titleSimilaritySeparatesDuplicatesFromNeighbours() {
    let duplicates = [("1부 6장부터 수정·검수","1부 수정·검수"),("ZEP 발표 대본: 1부 6장부터 수정·검수","발표 대본 수정·검수"),("치과 예약","치과 예약하기"),("Draft talk","Draft the talk"),("Call bakery about cake","call the bakery re: cake"),("Renew passport","Passport renewal")]
    let distinct = [("Call bakery","Call Mom"),("Call Mom","Call Dad"),("ZEP 발표 대본 수정","ZEP 발표 덱 만들기"),("치과 예약","미용실 예약"),("발표 연습","발표 자료 만들기"),("Pay rent","Pay taxes")]
    for (a,b) in duplicates { #expect(TitleSimilarity.score(a,b) > TitleSimilarity.duplicateThreshold, "\(a) | \(b)") }
    for (a,b) in distinct { #expect(TitleSimilarity.score(a,b) <= TitleSimilarity.duplicateThreshold, "\(a) | \(b)") }
}

private final class TestClock: @unchecked Sendable { var now: Date; init(_ now: Date) { self.now = now } }
private func nextAction(_ store: LekonStore, _ title: String) throws -> LekonTask { try store.clarify(try store.capture(Capture(title:title)).id,as:Clarification(disposition:.nextAction)) }
/// Monday 2026-11-30 09:00 in Seoul, plus whole days.
private func seoulDay(_ offset: Int) -> Date { instant("2026-11-30T00:00:00Z").addingTimeInterval(Double(offset) * 86400) }

@Test func carriedCountsTheUnbrokenRunEndingOnTheLastCommitmentDay() throws {
    let clock = TestClock(seoulDay(0))
    let store = try LekonStore.open(databaseURL:FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite"),origin:"tests",now:{clock.now},timeZone:zone)
    let notes = try nextAction(store,"Draft release notes"), demo = try nextAction(store,"Record the demo"), gap = try nextAction(store,"Gap day")
    _ = try store.commitToday(notes.id); _ = try store.commitToday(gap.id)
    clock.now = seoulDay(1)
    _ = try store.commitToday(notes.id); _ = try store.commitToday(demo.id)
    clock.now = seoulDay(2)
    _ = try store.commitToday(gap.id)
    clock.now = seoulDay(3)
    _ = try store.commitToday(notes.id); clock.now += 60
    _ = try store.commitToday(demo.id); clock.now += 60
    _ = try store.commitToday(gap.id)
    clock.now = seoulDay(4)
    let carried = try store.carried()
    #expect(carried.map(\.task.id) == [gap.id, notes.id, demo.id], "longest run first, then the order they were committed")
    #expect(carried.map(\.since) == ["2026-12-02", "2026-12-03", "2026-12-03"])
    #expect(carried.map(\.day) == [3, 2, 2])
}

@Test func carriedSkipsEmptyDaysButNotDaysTheTaskSatOut() throws {
    let clock = TestClock(seoulDay(0))
    let store = try LekonStore.open(databaseURL:FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite"),origin:"tests",now:{clock.now},timeZone:zone)
    let notes = try nextAction(store,"Draft release notes"), demo = try nextAction(store,"Record the demo")
    _ = try store.commitToday(notes.id); _ = try store.commitToday(demo.id)
    clock.now = seoulDay(1)
    _ = try store.commitToday(notes.id)
    clock.now = seoulDay(4)
    _ = try store.commitToday(notes.id); _ = try store.commitToday(demo.id)
    clock.now = seoulDay(7)
    let carried = try store.carried()
    #expect(carried.map(\.task.id) == [notes.id, demo.id])
    #expect(carried.map(\.since) == ["2026-11-30", "2026-12-04"])
    #expect(carried.map(\.day) == [4, 2])
}

@Test func carriedLeavesOutCompletedWithdrawnAndRefiledTasksAndKeepsTodaysAdds() throws {
    let clock = TestClock(seoulDay(0))
    let store = try LekonStore.open(databaseURL:FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite"),origin:"tests",now:{clock.now},timeZone:zone)
    let done = try nextAction(store,"Done"), withdrawn = try nextAction(store,"Withdrawn"), someday = try nextAction(store,"Later"), kept = try nextAction(store,"Kept"), due = try nextAction(store,"Due")
    for task in [done, withdrawn, someday, kept, due] { _ = try store.commitToday(task.id) }
    _ = try store.complete(done.id); _ = try store.uncommitToday(withdrawn.id)
    _ = try store.update(someday.id,with:TaskPatch(status:.someday))
    var patch = TaskPatch(); patch.due = .set("2026-12-01"); _ = try store.update(due.id,with:patch)
    clock.now = seoulDay(1)
    #expect(try store.carried().map(\.task.id) == [kept.id])
    _ = try store.commitToday(kept.id)
    #expect(try store.carried().map(\.task.id) == [kept.id], "a carried task added today stays listed so the window can show it as added")
    #expect(try store.carried().first?.day == 2)
}

@Test func carriedIsEmptyBeforeAnyCommitment() throws {
    #expect(try fresh().carried().isEmpty)
}

@Test func aDayTheTaskWasWithdrawnBreaksItsRunAndIsNotOffered() throws {
    let clock = TestClock(instant("2026-12-01T00:00:00Z"))
    let store = try LekonStore.open(databaseURL:FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite"),origin:"tests",now:{clock.now},timeZone:zone)
    let task = try nextAction(store,"Draft release notes")
    _ = try store.commitToday(task.id)
    clock.now = instant("2026-12-02T00:00:00Z")
    _ = try store.commitToday(task.id); _ = try store.uncommitToday(task.id)
    clock.now = instant("2026-12-03T00:00:00Z")
    #expect(try store.carried().isEmpty, "withdrawn yesterday, so it is not offered back")
    _ = try store.commitToday(task.id)
    clock.now = instant("2026-12-04T00:00:00Z")
    let carried = try store.carried()
    #expect(carried.map(\.since) == ["2026-12-03"])
    #expect(carried.map(\.day) == [2], "December 2's withdrawal broke the run, so no third-day Split prompt")
}
@Test func carryOverCommitsUnfinishedWorkOnceAndLeavesCarriedUnchanged() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite")
    let monday = try LekonStore.open(databaseURL: url, origin: "tests", now: { instant("2026-11-02T01:00:00Z") }, timeZone: zone)
    let open = try monday.clarify(try monday.capture(Capture(title: "open")).id, as: Clarification(disposition: .nextAction))
    let withdrawn = try monday.clarify(try monday.capture(Capture(title: "withdrawn later")).id, as: Clarification(disposition: .nextAction))
    for task in [open, withdrawn] { _ = try monday.commitToday(task.id) }
    let tuesday = try LekonStore.open(databaseURL: url, origin: "tests", now: { instant("2026-11-03T01:00:00Z") }, timeZone: zone)
    // carried() only reads; the Mac's morning window relies on that.
    #expect(Set(try tuesday.carried().map(\.task.id)) == [open.id, withdrawn.id])
    #expect(try tuesday.today().committed.isEmpty)
    _ = try tuesday.commitToday(withdrawn.id); _ = try tuesday.uncommitToday(withdrawn.id)
    #expect(try tuesday.carryOverToToday().map(\.id) == [open.id])
    #expect(try tuesday.carryOverToToday().isEmpty)
    #expect(try tuesday.today().committed.map(\.id) == [open.id])
}
/// A clock that turns over to `after` once it has been read `reads` times after being armed, to put midnight inside one store call.
private final class MidnightClock: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false, calls = 0
    let before: Date, after: Date, reads: Int
    init(before: Date, after: Date, reads: Int) { self.before = before; self.after = after; self.reads = reads }
    func arm() { lock.lock(); armed = true; calls = 0; lock.unlock() }
    func now() -> Date {
        lock.lock(); defer { lock.unlock() }
        guard armed else { return before }
        calls += 1
        return calls <= reads ? before : after
    }
}
@Test(arguments: [1, 2, 3, 4]) func carryOverAcrossMidnightCommitsEveryTaskToOneDay(reads: Int) throws {
    let utc = TimeZone(secondsFromGMT: 0)!
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite")
    let sunday = try LekonStore.open(databaseURL: url, origin: "tests", now: { instant("2026-11-01T12:00:00Z") }, timeZone: utc)
    let tasks = try ["one", "two", "three"].map { try sunday.clarify(try sunday.capture(Capture(title: $0)).id, as: Clarification(disposition: .nextAction)) }
    for task in tasks { _ = try sunday.commitToday(task.id) }
    // The carry starts at Monday 23:59:59 and the clock passes midnight after `reads` reads, partway through the transaction.
    let clock = MidnightClock(before: instant("2026-11-02T23:59:59Z"), after: instant("2026-11-03T00:00:01Z"), reads: reads)
    let crossing = try LekonStore.open(databaseURL: url, origin: "tests", now: { clock.now() }, timeZone: utc)
    clock.arm()
    #expect(try crossing.carryOverToToday().count == 3)
    let days = try tasks.map { task in try crossing.show(task.id).commitments.map(\.localDay).filter { $0 > "2026-11-01" } }
    #expect(days == Array(repeating: ["2026-11-02"], count: 3))
    // Wednesday still carries all three: none fell out of the chain.
    let wednesday = try LekonStore.open(databaseURL: url, origin: "tests", now: { instant("2026-11-04T09:00:00Z") }, timeZone: utc)
    #expect(Set(try wednesday.carryOverToToday().map(\.id)) == Set(tasks.map(\.id)))
}
