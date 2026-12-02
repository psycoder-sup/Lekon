import Foundation
import Testing
import LekonAgent
import LekonCore

private let zone = TimeZone(identifier: "Asia/Seoul")!

private struct Fixture {
    let store: LekonStore
    let open: [LekonTask]
    let committed: LekonTask
    let due: LekonTask

    init() throws {
        let store = try LekonStore.open(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("lekon-morning-\(UUID().uuidString)/db.sqlite"), origin: "tests", timeZone: zone)
        func next(_ title: String) throws -> LekonTask { try store.clarify(try store.capture(Capture(title: title)).id, as: Clarification(disposition: .nextAction)) }
        open = try ["Book the plumber", "Collect 1099s", "Review signing options", "Water the plants", "Call the bank"].map(next)
        let committed = try next("Draft release notes")
        _ = try store.commitToday(committed.id)
        due = try store.clarify(try store.capture(Capture(title: "Renew passport")).id, as: Clarification(disposition: .nextAction, due: "today"))
        self.store = store; self.committed = committed
    }

    func request() throws -> MorningRequest { try MorningRequest(store: store, now: Date(), timeZone: zone) }
}

private func answer(_ picks: [(String, String)]) -> Data {
    try! JSONSerialization.data(withJSONObject: ["picks": picks.map { ["task_id": $0.0, "reason": $0.1] }])
}

@Test func morningCandidatesAreAvailableNextActionsOnly() throws {
    let fixture = try Fixture()
    let request = try fixture.request()
    #expect(Set(request.candidates.map(\.id)) == Set(fixture.open.map(\.id)))
    #expect(Set(request.onToday.map(\.id)) == [fixture.committed.id, fixture.due.id])
    #expect(!request.message.contains(fixture.committed.id), "tasks on Today go to the agent as context, without an id it could pick")
}

@Test func morningValidationDropsUnknownIdsAndTasksAlreadyOnToday() throws {
    let fixture = try Fixture()
    let picks = try fixture.request().validate(answer([
        ("made-up", "Sounds useful."),
        (fixture.committed.id, "Already committed."),
        (fixture.due.id, "Due today."),
        (fixture.open[0].id, "Five minutes, and it has waited 9 days."),
    ]))
    #expect(picks == [MorningPick(taskId: fixture.open[0].id, reason: "Five minutes, and it has waited 9 days.")])
}

@Test func morningValidationDropsRepeatsAndEmptyReasonsThenCapsAtThree() throws {
    let fixture = try Fixture()
    let ids = fixture.open.map(\.id)
    let picks = try fixture.request().validate(answer([
        (ids[0], "First."), (ids[0], "Again."), (ids[1], "  "), (ids[2], " Third. "), (ids[3], "Fourth."), (ids[4], "Fifth."),
    ]))
    #expect(picks.map(\.taskId) == [ids[0], ids[2], ids[3]])
    #expect(picks.map(\.reason) == ["First.", "Third.", "Fourth."])
}

@Test func morningValidationReturnsNothingForUnreadableOutput() throws {
    let request = try Fixture().request()
    #expect(request.validate(Data("not json".utf8)).isEmpty)
    #expect(request.validate(Data(#"{"kind":"clarify"}"#.utf8)).isEmpty)
    #expect(request.validate(Data(#"{"picks":[{"task_id":null,"reason":null}]}"#.utf8)).isEmpty)
}

@Test func morningSchemaIsClosedSoItDoublesAsTheStrictSchema() throws {
    let root = try #require(try JSONSerialization.jsonObject(with: Data(MorningRequest.schema.utf8)) as? [String: Any])
    let picks = try #require((root["properties"] as? [String: Any])?["picks"] as? [String: Any])
    let item = try #require(picks["items"] as? [String: Any])
    #expect(root["additionalProperties"] as? Bool == false && item["additionalProperties"] as? Bool == false)
    #expect(Set(item["required"] as? [String] ?? []) == Set((item["properties"] as? [String: Any] ?? [:]).keys))
    #expect(picks["maxItems"] as? Int == MorningRequest.pickLimit)
}
