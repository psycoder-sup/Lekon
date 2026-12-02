import Foundation
import Testing
import LekonAgent
import LekonCore
@testable import LekonApp

private let fakeAgent = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/fake-agent")

private final class TestClock: @unchecked Sendable { var now: Date; init(_ now: Date) { self.now = now } }

@MainActor
@Suite struct MorningTests {
    private let zone = TimeZone(identifier: "Asia/Seoul")!
    private func defaults() -> UserDefaults {
        let suite = "lekon-morning-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
    /// 2026-12-02 at the given Seoul hour, plus whole days.
    private func seoul(_ hour: Int, day: Int = 0) -> Date {
        var components = DateComponents(year: 2026, month: 12, day: 2 + day, hour: hour)
        components.timeZone = zone
        return Calendar(identifier: .gregorian).date(from: components)!
    }

    @Test func theTriggerFiresOnceADayAndNotBeforeTheCutoff() {
        let schedule = MorningSchedule(journal: MorningJournal(defaults: defaults()), dates: DateResolver(timeZone: zone), cutoffHour: 5)
        #expect(!schedule.claim(at: seoul(4)), "an unlock at 4:00 is still the night before")
        #expect(schedule.claim(at: seoul(7)))
        #expect(!schedule.claim(at: seoul(9)), "the second unlock that day stays quiet")
        #expect(!schedule.claim(at: seoul(23)))
        #expect(!schedule.claim(at: seoul(2, day: 1)))
        #expect(schedule.claim(at: seoul(6, day: 1)), "the next morning fires again")
    }

    @Test func journalRecordsExpireAtTheDayRollover() {
        let journal = MorningJournal(defaults: defaults())
        journal.update(day: "2026-12-02") { $0.skipped = ["a"]; $0.picks = [MorningPick(taskId: "b", reason: "Why")]; $0.finished = true }
        #expect(journal.load(day: "2026-12-02").skipped == ["a"])
        #expect(journal.load(day: "2026-12-03") == MorningDay(day: "2026-12-03"))
    }

    @Test func aSkipLastsUntilTheNextDayWithAnInjectedClock() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-morning-\(UUID().uuidString)")
        let app = AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"))
        let store = try app.database()
        let task = try store.clarify(try store.capture(Capture(title: "Book the plumber")).id, as: Clarification(disposition: .nextAction))
        let clock = TestClock(Date())
        let model = MorningModel(app: app, journal: MorningJournal(defaults: defaults()), now: { clock.now })
        model.load()
        model.skip(task.id)
        #expect(model.state(of: task.id) == .skipped)
        model.load()
        #expect(model.state(of: task.id) == .skipped, "reopening the same day keeps the skip")
        clock.now = clock.now.addingTimeInterval(86400)
        model.load()
        #expect(model.state(of: task.id) == .pending)
    }

    @Test func addingCommitsThroughTheStoreAndUndoWithdrawsIt() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-morning-\(UUID().uuidString)")
        let app = AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"))
        let store = try app.database()
        let task = try store.clarify(try store.capture(Capture(title: "Book the plumber")).id, as: Clarification(disposition: .nextAction))
        let model = MorningModel(app: app, journal: MorningJournal(defaults: defaults()))
        model.load()
        model.add(task.id)
        #expect(try store.today().committed.map(\.id) == [task.id])
        #expect(model.state(of: task.id) == .added)
        model.undoAdd(task.id)
        #expect(try store.today().committed.isEmpty)
        #expect(model.state(of: task.id) == .pending)
    }

    @Test func withSuggestionsOffThePicksSayHowToTurnThemOn() async throws {
        let app = AppModel(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("lekon-morning-\(UUID().uuidString)/db.sqlite"))
        await app.suggestions.apply(SuggestionsPreferences(choice: .off, pathOverride: nil, maxWorkers: 1))
        let model = MorningModel(app: app, journal: MorningJournal(defaults: defaults()))
        model.load()
        guard case .unavailable(let text) = model.picks else { Issue.record("expected unavailable, got \(model.picks)"); return }
        #expect(text.contains("Settings"))
    }

    /// Launch order: the engine starts in a task scheduled just before the first morning check, so the check must wait rather than report Off.
    @Test func atLaunchThePicksWaitForTheEngineInsteadOfReportingOff() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-morning-\(UUID().uuidString)")
        let work = directory.appendingPathComponent("agent")
        let app = AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"), suggestionsConfiguration: { _ in
            var configuration = ProposalEngine.Configuration(binaryOverride: fakeAgent, workingDirectory: work)
            configuration.environment.merge(["FAKE_AGENT_LOG": directory.appendingPathComponent("fake-agent.log").path]) { $1 }
            return configuration
        })
        let store = try app.database()
        _ = try store.clarify(try store.capture(Capture(title: "Book the plumber")).id, as: Clarification(disposition: .nextAction))
        let runtime = app.suggestions
        Task { await runtime.apply(SuggestionsPreferences(choice: .claudeCode, pathOverride: nil, maxWorkers: 1)) }
        let model = MorningModel(app: app, journal: MorningJournal(defaults: defaults()))
        model.load()
        guard case .waiting = model.picks else { Issue.record("expected waiting at launch, got \(model.picks)"); return }
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline { if case .waiting = model.picks { try await Task.sleep(for: .milliseconds(50)) } else { break } }
        guard case .ready(let picks) = model.picks else { Issue.record("expected picks from the started engine, got \(model.picks)"); await runtime.shutdown(); return }
        #expect(picks.map(\.reason) == ["Quick, and it has waited."])
        await runtime.shutdown()
    }
}
