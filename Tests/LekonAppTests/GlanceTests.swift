import Foundation
import AppKit
import Testing
import LekonAgent
import LekonCore
@testable import LekonApp

@MainActor
@Suite struct GlanceTests {
    private func store() throws -> LekonStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-glance-\(UUID().uuidString)").appendingPathComponent("db.sqlite")
        return try LekonStore.open(databaseURL: url, origin: "tests")
    }

    @Test func theStatusPutsMustFirstUntilEveryMustTaskIsDone() throws {
        let store = try store()
        let due = try store.capture(Capture(title: "Send the lease")), chosen = try store.capture(Capture(title: "Review the PR"))
        _ = try store.clarify(due.id, as: Clarification(disposition: .nextAction, due: "today"))
        _ = try store.clarify(chosen.id, as: Clarification(disposition: .nextAction))
        _ = try store.commitToday(chosen.id)
        var today = try store.today()
        #expect(GlanceText.status(must: today.must, committed: today.committed) == .mustFirst)

        _ = try store.complete(due.id)
        today = try store.today()
        #expect(GlanceText.status(must: today.must, committed: today.committed) == .onTrack)

        _ = try store.complete(chosen.id)
        today = try store.today()
        #expect(GlanceText.status(must: today.must, committed: today.committed) == .allClear)
        #expect(GlanceText.status(must: [], committed: []) == .allClear)
    }

    @Test func labelsFollowTheDesign() {
        #expect(GlanceText.remaining(done: 3, total: 5) == "2 left")
        #expect(GlanceText.remaining(done: 5, total: 5) == "done")
        #expect(GlanceText.upNextCount(0) == "")
        #expect(GlanceText.upNextCount(6) == "6 available")
        #expect(GlanceText.meta(project: "Finance", estimateMinutes: 30, contexts: ["computer"]) == "Finance · 30 min · @computer")
        #expect(GlanceText.meta(project: nil, estimateMinutes: nil, contexts: ["@errands"]) == "@errands")
        #expect(GlanceText.meta(project: nil, estimateMinutes: nil, contexts: []) == "")
    }

    @Test func zeroCountsReadAsCalmRatherThanAsInventedStats() {
        let counts = GlanceCounts()
        #expect(GlanceText.suggestions(counts) == "Clear")
        #expect(GlanceText.waiting(counts) == "None over 14 days")
        #expect(GlanceText.projects(counts) == "All have a next action")
        #expect(GlanceText.someday(counts) == "Nothing untouched 30+ days")
        #expect(GlanceText.kept(counts) == "0 of 0 kept")
    }

    @Test func countsComeFromTheStoreAndTheReview() throws {
        let store = try store()
        _ = try store.capture(Capture(title: "unclarified"))
        let waiting = try store.capture(Capture(title: "Hear back from Sam"))
        _ = try store.clarify(waiting.id, as: Clarification(disposition: .waitingFor("Sam")))
        let someday = try store.capture(Capture(title: "Learn the cello"))
        _ = try store.clarify(someday.id, as: Clarification(disposition: .someday))
        _ = try store.saveProject(title: "Empty project")
        let kept = try store.capture(Capture(title: "Call the bank"))
        _ = try store.clarify(kept.id, as: Clarification(disposition: .nextAction))
        _ = try store.commitToday(kept.id)
        _ = try store.complete(kept.id)

        let counts = try GlanceCounts.load(store)
        #expect(counts.inbox == 1)
        #expect(counts.waiting == 1)
        #expect(counts.someday == 1)
        #expect(counts.projects == 1)
        #expect(counts.stalledProjects == 1)
        #expect(counts.committed == 1)
        #expect(counts.kept == 1)
        #expect(counts.recommitted == nil)
        #expect(GlanceText.suggestions(counts) == "To clarify")
    }

    /// The panel sits on the screen's right edge and runs from below the menu bar down to just above the Dock.
    @Test func thePanelHugsTheRightEdgeBelowTheMenuBar() {
        let notched = ScreenGeometry(frame: NSRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: NSRect(x: 0, y: 70, width: 1512, height: 874), safeTop: 38)
        let external = ScreenGeometry(frame: NSRect(x: 1512, y: 0, width: 2560, height: 1440), visibleFrame: NSRect(x: 1512, y: 0, width: 2560, height: 1415))
        for screen in [notched, external] {
            let frame = GlanceController.frame(on: screen)
            #expect(frame.maxX == screen.frame.maxX)
            #expect(frame.maxY <= screen.visibleFrame.maxY)
            #expect(frame.width == GlanceView.width + GlanceView.edgeInset + GlanceView.shadowMargin)
            #expect(frame.minY + GlanceView.shadowMargin == screen.visibleFrame.minY + GlanceView.edgeInset)
        }
    }

    private func model() -> AppModel {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-glance-\(UUID().uuidString)")
        // No agent can start, whatever the Suggestions setting on this machine says.
        return AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"), suggestionsConfiguration: { _ in
            ProposalEngine.Configuration(binaryOverride: URL(fileURLWithPath: "/nonexistent/claude"), workingDirectory: directory.appendingPathComponent("agent"))
        })
    }

    /// A resolution change, a new arrangement or another display chosen in the menu moves an open panel with the notch.
    @Test func anOpenPanelFollowsTheScreenWhenItsGeometryChanges() {
        let glance = GlanceController(model: model(), presents: false)
        let notched = ScreenGeometry(frame: NSRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: NSRect(x: 0, y: 70, width: 1512, height: 874), safeTop: 38)
        glance.open(on: notched)
        #expect(glance.isOpen)
        #expect(glance.panelFrame == GlanceController.frame(on: notched))

        let smaller = ScreenGeometry(frame: NSRect(x: 1512, y: -200, width: 1280, height: 720), visibleFrame: NSRect(x: 1512, y: -200, width: 1280, height: 695))
        glance.reanchor(on: smaller)
        let moved = GlanceController.frame(on: smaller)
        #expect(glance.panelFrame == moved)
        #expect(moved.maxX == smaller.frame.maxX)
        // Less room: the sheet shrinks to stay above the bottom edge instead of keeping the old height.
        #expect(moved.height < GlanceController.frame(on: notched).height)
        #expect(moved.minY + GlanceView.shadowMargin == smaller.visibleFrame.minY + GlanceView.edgeInset)

        // Closed, it stays where it was; the next open places it.
        glance.close()
        glance.reanchor(on: notched)
        #expect(glance.panelFrame == moved)
    }

    /// VoiceOver's two routes: the named action opens Glance, then the default press closes it instead of
    /// expanding the quick list beside it.
    @Test func theDefaultPressClosesGlanceInsteadOfExpandingTheList() {
        guard !NSScreen.screens.isEmpty else { return }
        let notch = TodayNotchController(model: model(), presentsGlance: false)
        notch.toggleGlance()
        #expect(notch.glance.isOpen)
        #expect(notch.layout.glanceOpen)

        notch.press()
        #expect(!notch.glance.isOpen)
        #expect(!notch.layout.glanceOpen)
        #expect(!notch.layout.expanded)

        // With Glance closed the press is the old toggle again.
        notch.press()
        #expect(notch.layout.expanded)
    }
}
