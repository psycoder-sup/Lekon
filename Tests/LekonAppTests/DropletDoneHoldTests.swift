import Foundation
import Testing
import LekonAgent
import LekonCore
@testable import LekonApp

private let screen = DropletScreen(id: "built-in", size: CGSize(width: 1512, height: 982), menuBar: 37, notch: 656...856)

/// Done holds hover over the area the open panel covered; a drag after Done goes back to the drop's own hold on the bead.
@MainActor
@Suite struct DropletDoneHoldTests {
    struct Rig { let droplet: TodayDropletController; let capture: QuickCapture; let defaults: UserDefaults; let name: String }

    private func rig(edge: DropletEdge) -> Rig {
        let name = "lekon-done-hold-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        DropletPlacement(edge: edge, position: 0.5).save(defaults, display: screen.id)
        defaults.set(edge.rawValue, forKey: DropletPlacement.edgeKey)
        defaults.set(0.5, forKey: DropletPlacement.positionKey)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let model = AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"), suggestionsConfiguration: { _ in
            ProposalEngine.Configuration(binaryOverride: URL(fileURLWithPath: "/nonexistent/claude"), workingDirectory: directory.appendingPathComponent("agent"))
        })
        let capture = QuickCapture(app: model, planner: { _ in CommandPlan(steps: [.createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction))]) },
                                   suggestionsOn: { true }, journal: PendingCaptures(defaults: defaults))
        capture.opensWorkingLine = false
        let droplet = TodayDropletController(model: model, capture: capture, presents: false, defaults: defaults, currentDisplay: { screen.id }, reduceMotion: { true })
        droplet.reportsCapture = true
        droplet.setVisible(true)
        droplet.layout.edge = edge
        return Rig(droplet: droplet, capture: capture, defaults: defaults, name: name)
    }

    /// The folded bead's middle in the panel (top-left origin), and a point in the open panel off the bead.
    private func beadPoint(_ layout: TodayDropletLayout) -> CGPoint {
        let r = TodayDropletLayout.hoverRect(outline: .collapsed, expanded: false, edge: layout.edge, panel: layout.panelSize)
        return CGPoint(x: r.midX, y: r.midY)
    }
    private func panelPoint(_ layout: TodayDropletLayout) -> CGPoint {
        let open = TodayDropletLayout.hoverRect(outline: TodayDropletLayout.outline(expanded: true, edge: layout.edge, contentHeight: layout.contentHeight),
                                                expanded: true, edge: layout.edge, panel: layout.panelSize)
        return CGPoint(x: open.midX, y: open.midY)
    }
    /// The left-edge bead on the screen (top-left origin).
    private var leftBeadOnScreen: CGPoint { CGPoint(x: DropletDrag.beadDepth, y: screen.restingCenter(position: 0.5, edge: .left)) }

    private func rest() async throws { try await Task.sleep(for: .milliseconds(400)) }

    /// Drag the left bead up onto the top edge and drop it there.
    private func dragLeftToTop(_ droplet: TodayDropletController) {
        droplet.pressBegan(at: leftBeadOnScreen, screen: screen)
        droplet.pressMoved(to: CGPoint(x: 400, y: 300))
        droplet.pressMoved(to: CGPoint(x: 400, y: 15))
        droplet.pressEnded(at: CGPoint(x: 400, y: 15))
    }

    /// A drop under the pointer waits for the pointer to leave before hover opens the list.
    @Test func aDropWithoutDoneWaitsForThePointerToLeave() async throws {
        let rig = rig(edge: .left)
        defer { rig.defaults.removePersistentDomain(forName: rig.name) }
        rig.droplet.pointerMoved(at: beadPoint(rig.droplet.layout))
        dragLeftToTop(rig.droplet)
        #expect(rig.droplet.layout.edge == .top)
        rig.droplet.pointerMoved(at: beadPoint(rig.droplet.layout))
        try await rest()
        #expect(!rig.droplet.layout.expanded, "dropped under the pointer: stays folded")
    }

    /// Done on a side edge, then a drag onto another edge: the drop still waits for the pointer to leave.
    /// Done's held area was the left edge's panel and must not be read in the top edge's panel.
    @Test func afterDoneADragToAnotherEdgeStillWaitsForThePointerToLeave() async throws {
        let rig = rig(edge: .left)
        defer { rig.defaults.removePersistentDomain(forName: rig.name) }
        rig.capture.text = "buy milk"
        rig.capture.submit(plain: false)
        await rig.capture.settle()
        #expect(rig.droplet.layout.expanded)
        rig.droplet.pointerMoved(at: beadPoint(rig.droplet.layout))
        rig.droplet.done()
        #expect(!rig.droplet.layout.expanded)

        dragLeftToTop(rig.droplet)
        #expect(rig.droplet.layout.edge == .top)
        rig.droplet.pointerMoved(at: beadPoint(rig.droplet.layout))
        try await rest()
        #expect(!rig.droplet.layout.expanded, "dropped under the pointer: stays folded")
    }

    /// Done, then a drag along the same edge: the drop holds only the bead, as a drop without Done does.
    @Test func afterDoneADragAlongTheEdgeHoldsOnlyTheBead() async throws {
        let rig = rig(edge: .left)
        defer { rig.defaults.removePersistentDomain(forName: rig.name) }
        rig.capture.text = "buy milk"
        rig.capture.submit(plain: false)
        await rig.capture.settle()
        let bead = beadPoint(rig.droplet.layout), panel = panelPoint(rig.droplet.layout)
        rig.droplet.pointerMoved(at: bead)
        rig.droplet.done()

        let start = leftBeadOnScreen
        rig.droplet.pressBegan(at: start, screen: screen)
        rig.droplet.pressMoved(to: CGPoint(x: start.x, y: start.y + 120))
        rig.droplet.pressEnded(at: CGPoint(x: start.x, y: start.y + 120))
        #expect(rig.droplet.layout.edge == .left)
        rig.droplet.pointerMoved(at: bead)
        rig.droplet.pointerMoved(at: panel)   // off the bead
        rig.droplet.pointerMoved(at: bead)    // and back
        try await rest()
        #expect(rig.droplet.layout.expanded, "after a plain drop, off the bead and back opens the list")
    }
}
