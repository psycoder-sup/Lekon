import Foundation
import Testing
import GRDB
@testable import LekonCore

/// Decision 0004 as amended: unfinished commitments carry over to the next day's Today on their own.
@Suite struct CarryOverTests {
    private let seoul = TimeZone(identifier: "Asia/Seoul")!
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-carry-\(UUID().uuidString)/db.sqlite")

    private func instant(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
    /// 10:00 in Seoul on 2026-11-02 plus whole days, so day 0 is a Monday.
    private func store(day: Int, at time: String = "01:00:00", zone: TimeZone? = nil) throws -> LekonStore {
        let stamp = instant("2026-11-02T\(time)Z").addingTimeInterval(Double(day) * 86400)
        return try LekonStore.open(databaseURL: url, origin: "tests", now: { stamp }, timeZone: zone ?? seoul)
    }
    private func nextAction(_ store: LekonStore, _ title: String) throws -> LekonTask {
        try store.clarify(try store.capture(Capture(title: title)).id, as: Clarification(disposition: .nextAction, duplicates: .allow))
    }
    private func committedIds(_ store: LekonStore) throws -> Set<String> { Set(try store.today().committed.map(\.id)) }

    @Test func unfinishedWorkCarriesToTheNextDayButFinishedAndDroppedWorkDoesNot() throws {
        let monday = try store(day: 0)
        let open = try nextAction(monday, "Draft the brief")
        let finished = try nextAction(monday, "Call the bank")
        let dropped = try nextAction(monday, "Old idea")
        for task in [open, finished, dropped] { _ = try monday.commitToday(task.id) }
        _ = try monday.complete(finished.id)
        _ = try monday.update(dropped.id, with: TaskPatch(status: .dropped))

        let tuesday = try store(day: 1)
        #expect(try tuesday.carryOverToToday().map(\.id) == [open.id])
        #expect(try committedIds(tuesday) == [open.id])
        let carried = try tuesday.carried()
        #expect(carried.map(\.task.id) == [open.id])
        #expect(carried.map(\.since) == ["2026-11-02"])
        #expect(carried.map(\.day) == [2])
    }

    @Test func aTaskCarriedSeveralDaysKeepsItsFirstDayAndCountsUp() throws {
        let monday = try store(day: 0)
        let task = try nextAction(monday, "Write the report")
        _ = try monday.commitToday(task.id)
        for day in 1...3 { try store(day: day).carryOverToToday() }
        let thursday = try store(day: 3)
        #expect(try committedIds(thursday) == [task.id])
        #expect(try thursday.carried().map(\.since) == ["2026-11-02"])
        #expect(try thursday.carried().map(\.day) == [4], "Mon, Tue, Wed and now Thu")
        #expect(try thursday.show(task.id).commitments.map(\.localDay) == ["2026-11-02", "2026-11-03", "2026-11-04", "2026-11-05"], "each day gets its own row, so the re-commitment diagnostic still works")
    }

    @Test func daysAwayCarryFromTheLastDayWithAnyCommitment() throws {
        let friday = try store(day: 4)
        let task = try nextAction(friday, "Plan the offsite")
        _ = try friday.commitToday(task.id)
        let monday = try store(day: 7)
        #expect(try monday.carryOverToToday().map(\.id) == [task.id], "the weekend with the app closed does not lose Friday's list")
        #expect(try monday.carried().map(\.since) == ["2026-11-06"])
        #expect(try monday.carried().map(\.day) == [2])
    }

    @Test func runningAgainTheSameDayChangesNothing() throws {
        let monday = try store(day: 0)
        let task = try nextAction(monday, "Review the PR")
        _ = try monday.commitToday(task.id)
        let tuesday = try store(day: 1)
        #expect(try tuesday.carryOverToToday().count == 1)
        #expect(try tuesday.carryOverToToday().isEmpty)
        #expect(try store(day: 1, at: "09:00:00").carryOverToToday().isEmpty, "a second process later the same day, such as the MCP helper")
        #expect(try tuesday.show(task.id).commitments.filter { $0.localDay == "2026-11-03" }.count == 1)
    }

    @Test func aTaskTakenOffTodayIsNotPutBackThatDayOrTheNext() throws {
        let monday = try store(day: 0)
        let task = try nextAction(monday, "Sort the photos")
        _ = try monday.commitToday(task.id)
        let tuesday = try store(day: 1)
        try tuesday.carryOverToToday()
        _ = try tuesday.uncommitToday(task.id)
        #expect(try tuesday.carryOverToToday().isEmpty)
        #expect(try committedIds(tuesday).isEmpty)
        let wednesday = try store(day: 2)
        #expect(try wednesday.carryOverToToday().isEmpty, "Tuesday's withdrawal ended the run")
        #expect(try committedIds(wednesday).isEmpty)
    }

    @Test func theDayTurnsAtLocalMidnightNotUTC() throws {
        let monday = try store(day: 0)
        let task = try nextAction(monday, "Send the invoice")
        _ = try monday.commitToday(task.id)
        // 14:59Z is 23:59 in Seoul; 15:00Z is midnight.
        #expect(try store(day: 0, at: "14:59:00").carryOverToToday().isEmpty)
        let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
        // At 15:00Z it is already Tuesday in Seoul but still Monday morning in Los Angeles, where the 2026-11-02 row is not yet in the past.
        #expect(try store(day: 0, at: "15:00:00", zone: losAngeles).carryOverToToday().isEmpty)
        #expect(try store(day: 0, at: "15:00:00").carryOverToToday().map(\.id) == [task.id])
        #expect(try store(day: 0, at: "15:00:00").show(task.id).commitments.map(\.localDay) == ["2026-11-02", "2026-11-03"])
    }

    /// The app and the MCP helper are separate processes with their own connections. Each carry runs in an IMMEDIATE transaction under the store's busy timeout,
    /// so the second waits for the first, sees its rows in `touched`, and commits nothing.
    @Test func twoProcessesCarryingAtOnceCommitEachTaskOnce() async throws {
        let monday = try store(day: 0)
        let words = ["Plumber", "Invoice", "Passport", "Bakery", "Dentist", "Garage", "Insurance", "Lease", "Taxes", "Visa", "Laptop", "Garden", "Gym", "Library", "Bank", "Florist", "Mechanic", "Tailor", "Vet", "Pharmacy"]
        let tasks = try words.map { try nextAction(monday, "Call the \($0.lowercased())") }
        for task in tasks { _ = try monday.commitToday(task.id) }
        let app = try store(day: 1), helper = try store(day: 1)
        async let fromApp = Task.detached { try app.carryOverToToday().map(\.id) }.value
        async let fromHelper = Task.detached { try helper.carryOverToToday().map(\.id) }.value
        let (a, b) = try await (fromApp, fromHelper)
        #expect(a.count + b.count == tasks.count, "every task is committed by exactly one of them")
        #expect(Set(a + b) == Set(tasks.map(\.id)))
        let rows = try await app.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM commitments WHERE local_day = '2026-11-03'")!
        }
        #expect(rows == tasks.count)
        // Both stamp sync clocks through LekonStore's own connection: every new row has its three groups, dirty for the next push.
        let stamped = try await app.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_clocks WHERE tbl = 'commitments' AND row_id LIKE '%|2026-11-03' AND dirty = 1")!
        }
        #expect(stamped == tasks.count * 3)
    }
}
