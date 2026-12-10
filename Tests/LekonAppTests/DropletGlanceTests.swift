import Foundation
import AppKit
import Testing
import LekonAgent
import LekonCore
@testable import LekonApp

/// The sun in the open droplet's header opens the Glance panel, as the notch's sun does, without taking the header's drag or the bead's click.
@MainActor
@Suite struct DropletGlanceTests {
    private let screen = DropletScreen(id: "built-in", size: CGSize(width: 1512, height: 982), menuBar: 37, notch: 656...856)

    /// The sun's middle in the panel (top-left origin): past the content's 2 pt and the header's 16 pt padding, half the 17 pt symbol in.
    private func sun(_ layout: TodayDropletLayout) -> CGPoint {
        let origin = TodayDropletLayout.contentOrigin(edge: layout.edge, panel: layout.panelSize, height: min(TodayDropletLayout.maxContentHeight, layout.contentHeight))
        let padding: CGFloat = layout.edge == .top ? 6 : 0
        return CGPoint(x: origin.x + 2 + 16 + 8.5, y: origin.y + (TodayDropletLayout.headerHeight + padding) / 2)
    }

    @Test(arguments: DropletEdge.allCases)
    func theSunIsAClickTargetInTheOpenHeaderOnEveryEdge(edge: DropletEdge) {
        let layout = TodayDropletLayout()
        layout.edge = edge
        let point = sun(layout)
        #expect(!layout.sunContains(point), "a bead has no sun to click")
        layout.setExpanded(true)
        #expect(layout.sunContains(point))
        #expect(layout.headerContains(point), "a press on the sun can still drag")
        #expect(layout.shapeContains(point), "the sun is on the droplet, where the panel takes the mouse")
        // Some slack around the 17 pt symbol, as on the notch, but the title and the counts are not the sun.
        #expect(layout.sunContains(CGPoint(x: point.x - 10, y: point.y + 12)))
        #expect(!layout.sunContains(CGPoint(x: point.x + 40, y: point.y)), "the title")
        #expect(!layout.sunContains(CGPoint(x: point.x, y: point.y + TodayDropletLayout.headerHeight)), "the list under the header")
    }

    private struct Rig {
        var droplet: TodayDropletController
        var glance: GlanceController
        var defaults: UserDefaults
        var name: String
        var morning: Morning
    }

    @MainActor final class Morning { var waiting = false; var asked = 0 }

    private func rig() -> Rig {
        let name = "lekon-droplet-glance-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let model = AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"), suggestionsConfiguration: { _ in
            ProposalEngine.Configuration(binaryOverride: URL(fileURLWithPath: "/nonexistent/claude"), workingDirectory: directory.appendingPathComponent("agent"))
        })
        let capture = QuickCapture(app: model, journal: PendingCaptures(defaults: defaults))
        let notch = TodayNotchController(model: model, capture: capture, presentsGlance: false, presents: false)
        let screenID = screen.id
        let droplet = TodayDropletController(model: model, capture: capture, presents: false, defaults: defaults, currentDisplay: { screenID }, reduceMotion: { true })
        let morning = Morning()
        droplet.share(notch.glance, opensMorning: { morning.asked += 1; return morning.waiting })
        droplet.reportsCapture = true
        droplet.setVisible(true)
        return Rig(droplet: droplet, glance: notch.glance, defaults: defaults, name: name, morning: morning)
    }

    /// The press point on the display, which the press and release are measured in; only the distance between them matters here.
    private var pressPoint: CGPoint { CGPoint(x: screen.restingCenter(position: DropletPlacement.defaultPosition, edge: .top), y: 40) }

    @Test func aClickOnTheSunOpensGlanceAndFoldsTheDroplet() async throws {
        guard !NSScreen.screens.isEmpty else { return }
        let rig = rig()
        defer { rig.defaults.removePersistentDomain(forName: rig.name); rig.glance.close() }
        rig.droplet.setExpanded(true)
        rig.droplet.pressBegan(at: pressPoint, screen: screen, onSun: true)
        rig.droplet.pressEnded(at: pressPoint)
        #expect(rig.glance.isOpen)
        #expect(rig.droplet.layout.glanceOpen)
        #expect(!rig.droplet.layout.expanded, "Glance shows today's list already")
        #expect(rig.morning.asked == 1)
        #expect(DropletPlacement.saved(rig.defaults, display: screen.id) == nil, "a click is not a drag")

        // Hover leaves it folded while Glance is open, as on the notch.
        rig.droplet.pointerMoved(inside: false)
        rig.droplet.pointerMoved(inside: true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!rig.droplet.layout.expanded)

        // Any click on the droplet closes Glance, and does not open the list too.
        rig.droplet.pressBegan(at: pressPoint, screen: screen)
        rig.droplet.pressEnded(at: pressPoint)
        #expect(!rig.glance.isOpen)
        #expect(!rig.droplet.layout.glanceOpen)
        #expect(!rig.droplet.layout.expanded)

        // With Glance closed the bead's click opens the list again.
        rig.droplet.pressBegan(at: pressPoint, screen: screen)
        rig.droplet.pressEnded(at: pressPoint)
        #expect(rig.droplet.layout.expanded)
    }

    @Test func aPressOnTheSunThatMovesIsADrag() {
        guard !NSScreen.screens.isEmpty else { return }
        let rig = rig()
        defer { rig.defaults.removePersistentDomain(forName: rig.name); rig.glance.close() }
        rig.droplet.setExpanded(true)
        rig.droplet.pressBegan(at: pressPoint, screen: screen, onSun: true)
        let end = CGPoint(x: pressPoint.x + 80, y: pressPoint.y)
        rig.droplet.pressMoved(to: end)
        #expect(!rig.droplet.layout.expanded, "the drag folds it")
        rig.droplet.pressEnded(at: end)
        #expect(!rig.glance.isOpen)
        #expect(DropletPlacement.saved(rig.defaults, display: screen.id) != nil)
    }

    @Test func aWaitingMorningOpensInsteadOfGlance() {
        guard !NSScreen.screens.isEmpty else { return }
        let rig = rig()
        defer { rig.defaults.removePersistentDomain(forName: rig.name); rig.glance.close() }
        rig.morning.waiting = true
        rig.droplet.setExpanded(true)
        rig.droplet.pressBegan(at: pressPoint, screen: screen, onSun: true)
        rig.droplet.pressEnded(at: pressPoint)
        #expect(rig.morning.asked == 1)
        #expect(!rig.glance.isOpen)
        #expect(rig.droplet.layout.expanded)
    }

    @Test func theSunsActionTogglesGlanceAndFoldsTheList() {
        guard !NSScreen.screens.isEmpty else { return }
        let rig = rig()
        defer { rig.defaults.removePersistentDomain(forName: rig.name); rig.glance.close() }
        rig.droplet.setExpanded(true)
        rig.droplet.toggleGlance()
        #expect(rig.glance.isOpen)
        #expect(!rig.droplet.layout.expanded)
        rig.droplet.toggleGlance()
        #expect(!rig.glance.isOpen)
        #expect(!rig.droplet.layout.glanceOpen)
    }

    /// Review of #40, finding 1: hiding the droplet closes the Glance panel its sun opened, as hiding the notch does.
    @Test func hidingTheDropletClosesGlance() {
        guard !NSScreen.screens.isEmpty else { return }
        let rig = rig()
        defer { rig.defaults.removePersistentDomain(forName: rig.name); rig.glance.close() }
        rig.droplet.toggleGlance()
        #expect(rig.glance.isOpen)
        rig.droplet.setVisible(false)
        #expect(!rig.droplet.isVisible)
        #expect(!rig.glance.isOpen)
        #expect(!rig.droplet.layout.glanceOpen)
    }

    /// Review of #40, finding 2: the bead's accessibility press closes an open Glance instead of opening the list beside it, as on the notch.
    @Test func theAccessibilityPressClosesGlanceInsteadOfExpanding() {
        guard !NSScreen.screens.isEmpty else { return }
        let rig = rig()
        defer { rig.defaults.removePersistentDomain(forName: rig.name); rig.glance.close() }
        rig.droplet.toggleGlance()
        #expect(rig.glance.isOpen)
        rig.droplet.setExpanded(true)
        #expect(!rig.droplet.layout.expanded, "the list stays shut while Glance is open")
        rig.droplet.press()
        #expect(!rig.glance.isOpen)
        #expect(!rig.droplet.layout.expanded)
        // With Glance closed the press is the old toggle again.
        rig.droplet.press()
        #expect(rig.droplet.layout.expanded)
    }

    /// Review of #40, finding 3: on the right edge the bead, and an open quick capture notice, overlap Glance's sheet, so Glance must be the window on top.
    @Test func glanceSitsAboveADropletThatOverlapsItsSheet() throws {
        let display = ScreenGeometry(frame: NSRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: NSRect(x: 0, y: 70, width: 1512, height: 874), safeTop: 38)
        let glanceFrame = GlanceController.frame(on: display)
        let sheet = NSRect(x: glanceFrame.maxX - GlanceView.edgeInset - GlanceView.width, y: glanceFrame.minY + GlanceView.shadowMargin,
                           width: GlanceView.width, height: glanceFrame.height - GlanceView.shadowMargin)
        let center = screen.restingCenter(position: 0.5, edge: .right)
        let panel = TodayDropletLayout.panelFrame(edge: .right, center: center, screen: display.frame)
        // The bead reaches 22.5 pt in from the right edge; the sheet starts 10 pt in.
        let bead = NSRect(x: display.frame.maxX - DropletOutline.collapsed.reach, y: panel.midY - DropletOutline.radius, width: DropletOutline.collapsed.reach, height: 2 * DropletOutline.radius)
        #expect(bead.intersects(sheet))
        // An open notice, 300 pt wide, covers most of the sheet.
        let notice = NSRect(x: display.frame.maxX - TodayDropletLayout.contentWidth, y: panel.midY - 80, width: TodayDropletLayout.contentWidth, height: 160)
        #expect(notice.intersection(sheet).width > 250)
        // So Glance is above both indicators, and the click in the overlap reaches the sheet.
        #expect(GlanceController.level.rawValue > TodayDropletController.level.rawValue)
        #expect(GlanceController.level.rawValue > TodayNotchController.level.rawValue)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-glance-level-\(UUID().uuidString)")
        let model = AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"), suggestionsConfiguration: { _ in
            ProposalEngine.Configuration(binaryOverride: URL(fileURLWithPath: "/nonexistent/claude"), workingDirectory: directory.appendingPathComponent("agent"))
        })
        let glance = GlanceController(model: model, presents: false)
        glance.open(on: display)
        defer { glance.close() }
        #expect(glance.panelLevel == GlanceController.level)
    }
}
