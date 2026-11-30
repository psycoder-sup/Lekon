import Foundation
import Testing
import LekonAgent
import LekonCore
@testable import LekonApp

@MainActor
@Suite struct TodayNotchTests {
    @Test func theCollapsedNotchShowsTodayOverNextActionsAsNumbersOnly() {
        #expect(TodayNotchView.counts(remaining: 3, nextActions: 12) == "3/12")
        #expect(TodayNotchView.counts(remaining: 0, nextActions: 0) == "0/0")
    }

    @Test func theWingsGrowWithTheCountsAndNeverShrinkBelowTheMinimum() {
        #expect(TodayNotchView.wing(for: "") == TodayNotchView.minimumWing)
        let short = TodayNotchView.wing(for: "3/12"), long = TodayNotchView.wing(for: "128/1024")
        #expect(short >= TodayNotchView.minimumWing); #expect(long > short)
        // The counts keep clear of the hardware notch on one side and the shape's edge on the other.
        let width = ceil(("128/1024" as NSString).size(withAttributes: [.font: TodayNotchView.countFont]).width)
        #expect(long >= width + TodayNotchView.collapsedPadding + TodayNotchView.notchGap)
    }

    /// The notch only polls `refreshToday`, so that poll has to carry the next-action count as well,
    /// including writes the MCP helper makes through its own connection.
    @Test func thePollPicksUpNextActionsFiledOutsideTheModel() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-notch-\(UUID().uuidString)")
        let url = directory.appendingPathComponent("db.sqlite")
        // No agent can start, whatever the Suggestions setting on this machine says.
        let model = AppModel(databaseURL: url, suggestionsConfiguration: { _ in
            ProposalEngine.Configuration(binaryOverride: URL(fileURLWithPath: "/nonexistent/claude"), workingDirectory: directory.appendingPathComponent("agent"))
        })
        model.reload()
        #expect(model.nextActionCount == 0)

        let helper = try LekonStore.open(databaseURL: url, origin: "tests")
        let first = try helper.capture(Capture(title: "Call the bakery")), second = try helper.capture(Capture(title: "Book the venue"))
        _ = try helper.clarify(first.id, as: Clarification(disposition: .nextAction))
        _ = try helper.clarify(second.id, as: Clarification(disposition: .nextAction))
        _ = try helper.capture(Capture(title: "still in the inbox"))
        model.refreshToday()
        #expect(model.nextActionCount == 2)
        #expect(model.today?.remaining == 0)

        // Committing to today moves a task into the first number without taking it out of the second.
        _ = try helper.commitToday(first.id)
        model.refreshToday()
        #expect(model.today?.remaining == 1); #expect(model.nextActionCount == 2)

        _ = try helper.complete(first.id)
        model.refreshToday()
        #expect(model.today?.remaining == 0); #expect(model.nextActionCount == 1)

        // A full reload counts from the loaded tasks and must agree with the poll.
        model.reload()
        #expect(model.nextActionCount == model.tasks.count { $0.status == .nextAction })
        #expect(model.nextActionCount == 1)
    }
}
