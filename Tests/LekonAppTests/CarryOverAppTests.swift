import Foundation
import Testing
import LekonAgent
@testable import LekonCore
@testable import LekonApp

private final class Clock: @unchecked Sendable { var now: Date; init(_ now: Date) { self.now = now } }

/// The Mac side of decision 0004 as amended: Today, the notch's poll and the morning window all see carried tasks.
@MainActor
@Suite struct CarryOverAppTests {
    private let seoul = TimeZone(identifier: "Asia/Seoul")!
    /// Monday 2026-11-02, 10:00 in Seoul.
    private let monday = ISO8601DateFormatter().date(from: "2026-11-02T01:00:00Z")!

    private func defaults() -> UserDefaults {
        let suite = "lekon-carry-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    /// An app whose store has `titles` committed on Monday, with the clock still on Monday.
    private func app(committing titles: [String], url: URL = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-carry-app-\(UUID().uuidString)/db.sqlite")) throws -> (AppModel, Clock, [LekonTask]) {
        let clock = Clock(monday)
        let app = AppModel(databaseURL: url, now: { clock.now }, timeZone: seoul)
        let store = try app.database()
        let tasks = try titles.map { try store.clarify(try store.capture(Capture(title: $0)).id, as: Clarification(disposition: .nextAction)) }
        for task in tasks { _ = try store.commitToday(task.id) }
        return (app, clock, tasks)
    }

    @Test func theNotchPollCarriesOverWhenTheDayTurnsAndOnlyOnce() throws {
        let (app, clock, tasks) = try app(committing: ["Draft the brief"])
        app.refreshToday()
        #expect(app.carried.isEmpty)
        clock.now = monday.addingTimeInterval(86400)
        app.refreshToday()
        #expect(app.today?.committed.map(\.id) == [tasks[0].id], "the poll that crosses midnight puts the task back on Today")
        #expect(app.today?.remaining == 1, "the notch counts it")
        #expect(app.carried[tasks[0].id]?.since == "2026-11-02")
        _ = try app.database().uncommitToday(tasks[0].id)
        app.refreshToday()
        app.reload()
        #expect(app.today?.committed.isEmpty == true, "a task taken off Today stays off")
    }

    @Test func launchCarriesOverBeforeTheFirstLoad() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-carry-app-\(UUID().uuidString)/db.sqlite")
        let (first, clock, tasks) = try app(committing: ["Plan the offsite", "Call the bank"], url: url)
        _ = try first.database().complete(tasks[1].id)
        clock.now = monday.addingTimeInterval(3 * 86400)
        // A fresh model on the same database is a relaunch on Thursday.
        let relaunched = AppModel(databaseURL: url, now: { clock.now }, timeZone: seoul)
        relaunched.reload()
        #expect(relaunched.today?.committed.map(\.id) == [tasks[0].id])
        #expect(Set(relaunched.carried.keys) == [tasks[0].id])
        #expect(CarriedFlag.text(try #require(relaunched.carried[tasks[0].id]), now: clock.now, timeZone: seoul) == "Carried since Mon")
    }

    @Test func theFlagNamesTheFirstDayAndCountsFromTheThird() {
        let task = LekonTask(id: "t", title: "Write", status: .nextAction, tags: [], source: "tests", createdAt: monday, updatedAt: monday)
        let wednesday = monday.addingTimeInterval(2 * 86400)
        #expect(CarriedFlag.text(CarriedTask(task: task, since: "2026-11-02", day: 2), now: wednesday, timeZone: seoul) == "Carried since Mon")
        #expect(CarriedFlag.text(CarriedTask(task: task, since: "2026-11-02", day: 3), now: wednesday, timeZone: seoul) == "Carried since Mon · 3rd day")
        #expect(CarriedFlag.text(CarriedTask(task: task, since: "2026-11-02", day: 11), now: monday.addingTimeInterval(10 * 86400), timeZone: seoul) == "Carried since Nov 2 · 11th day")
    }

    @Test func theMorningWindowListsWhatCarriedOverWithNothingToAdd() throws {
        let (app, clock, tasks) = try app(committing: ["Draft the brief", "Sort the photos"])
        clock.now = monday.addingTimeInterval(86400)
        let morning = MorningModel(app: app, journal: MorningJournal(defaults: defaults()), now: { clock.now })
        morning.load()
        #expect(Set(morning.carried.map(\.task.id)) == Set(tasks.map(\.id)), "load carries over itself, before the main window has polled")
        #expect(morning.offeredIDs.isEmpty, "carried tasks wait for no decision")
        #expect(morning.counts.left == 0)
        #expect(morning.hasAnything, "the note alone is worth opening the window for")
        #expect(MorningView.carriedTitle(2) == "2 tasks carried over to Today")
        #expect(MorningView.carriedTitle(1) == "1 task carried over to Today")

        _ = try app.database().uncommitToday(tasks[1].id)
        morning.load()
        #expect(morning.carried.map(\.task.id) == [tasks[0].id], "a task taken off Today drops out of the note")
    }

    @Test func theMorningAgentSeesCarriedTasksAsOnTodayAndNeverRepicksOneTakenOff() throws {
        let (app, clock, tasks) = try app(committing: ["Draft the brief", "Sort the photos"])
        clock.now = monday.addingTimeInterval(86400)
        app.reload()
        let store = try app.database()
        _ = try store.uncommitToday(tasks[1].id)
        let request = try MorningRequest(store: store, now: clock.now, timeZone: seoul)
        #expect(request.onToday.map(\.id) == [tasks[0].id])
        #expect(!request.candidates.contains { $0.id == tasks[1].id })
        let message = request.message
        #expect(message.contains("\"carried_days\":1"))
        #expect(!message.contains("\"carried\":"))
    }
}
