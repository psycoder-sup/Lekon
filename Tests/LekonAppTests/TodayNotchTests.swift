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

    /// Chips count each open project's next actions; focus narrows Today and lists the first three next actions.
    @Test func focusNarrowsTheExpandedNotchToOneProject() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-focus-\(UUID().uuidString)")
        let store = try LekonStore.open(databaseURL: directory.appendingPathComponent("db.sqlite"), origin: "tests")
        func file(_ title: String, _ disposition: Disposition, project: ProjectSelection?) throws -> LekonTask {
            try store.clarify(store.capture(Capture(title: title)).id, as: Clarification(disposition: disposition, project: project, duplicates: .allow))
        }
        let release = try file("Cut the release candidate", .nextAction, project: .create("Lekon 0.2"))
        let lekon = try #require(release.project)
        for title in ["Write the appcast notes", "Fix notch hover", "Record the demo", "Update the install guide"] {
            _ = try file(title, .nextAction, project: .existing(lekon))
        }
        _ = try file("Hear back from the notary", .waitingFor("Apple"), project: .existing(lekon))
        _ = try file("File the return", .waitingFor("accountant"), project: .create("Taxes"))
        _ = try file("Sign the lease", .nextAction, project: nil)
        _ = try store.commitToday(release.id)

        let loaded = try NotchProjects.load(store), today = try store.today()
        let all = NotchFocus(loaded, today: today, focus: "")
        #expect(all.project == nil)
        #expect(all.chips.map(\.nextActions) == [6, 5, 0])
        #expect(all.chips.map(\.stalled) == [false, false, true])

        let focused = NotchFocus(loaded, today: today, focus: lekon)
        #expect(focused.project?.title == "Lekon 0.2")
        #expect(focused.today.map(\.title) == ["Cut the release candidate"])
        #expect(focused.remaining == 1)
        // The committed next action shows under Today only, leaving four: three shown, one more.
        #expect(!focused.next.contains { $0.id == release.id })
        #expect(focused.next.count == NotchFocus.shownNextActions)
        #expect(focused.moreNext == 1)
        #expect(focused.waiting == 1); #expect(focused.scheduled == 0)

        // A focused project that was archived or deleted falls back to All.
        #expect(NotchFocus(loaded, today: today, focus: "gone").project == nil)
    }

    /// The mark comes from the id, so it must not change between launches the way `hashValue` does.
    @Test func aProjectKeepsItsMarkAcrossLaunches() {
        #expect(ProjectMark.slot(for: "") == 12)
        let ids = ["1ec9c64e-778d-46e8-a5cc-f3b86f2d33b1", "443175a6-39d9-41d7-bc14-e1758554d12a"]
        #expect(ProjectMark.slots(for: ids) == ProjectMark.slots(for: ids.reversed()))
    }

    /// These three ids hash to the same slot; the switcher still shows three different marks.
    @Test func openProjectsNeverShareAMark() {
        let ids = ["98bc684c-e02b-44e8-b898-711e8e142935", "c5e7011b-e807-4287-a911-0704f38af1e3", "f113dfe8-d883-44ac-9921-cadc2d2ecc74"]
        #expect(Set(ids.map(ProjectMark.slot)).count == 1)
        #expect(Set(ProjectMark.slots(for: ids).values).count == 3)
        let many = (0..<30).map { "project-\($0)" }
        #expect(Set(ProjectMark.slots(for: many).values).count == ProjectMark.slotCount)
    }
}
