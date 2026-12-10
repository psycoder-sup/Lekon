import AppKit
import Combine
import Foundation
import Testing
import LekonCore
@testable import LekonApp

@MainActor private final class ChronologicalTimers {
    struct Entry { let id: UUID; let due: Date; let fire: @MainActor () -> Void }
    var now = Date(timeIntervalSinceReferenceDate: 1000)
    var entries: [Entry] = []
    var timer: NoticeTimer { { [unowned self] seconds, fire in
        let id = UUID()
        entries.append(Entry(id: id, due: now.addingTimeInterval(seconds), fire: fire))
        return { [weak self] in self?.entries.removeAll { $0.id == id } }
    } }
    var delays: [Double] { entries.map { $0.due.timeIntervalSince(now) }.sorted() }
    func advance(_ seconds: Double) {
        let target = now.addingTimeInterval(seconds)
        var iterations = 0
        while let next = entries.filter({ $0.due <= target }).min(by: { $0.due < $1.due }) {
            iterations += 1
            precondition(iterations < 100)
            entries.removeAll { $0.id == next.id }
            now = next.due
            next.fire()
        }
        now = target
    }
}

/// Review findings: a hover hold that outlives its indicator, or its place on the screen.
@MainActor
@Suite(.serialized) struct QuickCaptureHoverOwnerTests {
    private func model() -> AppModel {
        AppModel(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("lekon-hover-\(UUID().uuidString)/db.sqlite"))
    }
    private func journal() -> PendingCaptures {
        PendingCaptures(defaults: UserDefaults(suiteName: "lekon-hover-journal-\(UUID().uuidString)")!)
    }
    private func capture(_ model: AppModel, _ clock: ChronologicalTimers, plan: CommandPlan? = nil) -> QuickCapture {
        QuickCapture(app: model, planner: { _ in plan ?? CommandPlan(steps: [.capture(title: "independent", notes: nil)]) }, suggestionsOn: { true }, journal: journal(), timer: clock.timer, now: { clock.now })
    }

    @Test func aDisposedDropletDoesNotHoldTheNextIndicatorsNotices() async throws {
        let model = model(), clock = ChronologicalTimers(), capture = capture(model, clock)
        let next = TodayNotchController(model: model, capture: capture, presentsGlance: false, presents: false)
        next.reportsCapture = false
        var outgoing: TodayDropletController? = TodayDropletController(model: model, capture: capture, presents: false)
        outgoing?.reportsCapture = true
        capture.opensWorkingLine = false
        outgoing?.setVisible(true)
        capture.text = "dispose hovered droplet"
        capture.submit(plain: false)
        await capture.settle()
        outgoing?.pointerMoved(inside: true)
        #expect(clock.delays.isEmpty)
        weak var disposed = outgoing
        outgoing = nil
        #expect(disposed == nil, "The departing controller really deallocated")
        next.reportsCapture = true
        next.setVisible(true)
        next.pointerMoved(inside: true)
        next.pointerMoved(inside: false)
        #expect(clock.delays == [2.5], "Leaving the live indicator must release the last live hold")
        clock.advance(1000)
        #expect(capture.notice == nil, "A dead controller must not hold every later notice forever")
    }

    @Test func aDisposedNotchDoesNotHoldTheNextIndicatorsNotices() async throws {
        let model = model(), clock = ChronologicalTimers(), capture = capture(model, clock)
        let next = TodayDropletController(model: model, capture: capture, presents: false)
        var outgoing: TodayNotchController? = TodayNotchController(model: model, capture: capture, presentsGlance: false, presents: false)
        outgoing?.setVisible(true)
        capture.text = "dispose hovered notch"
        capture.submit(plain: false)
        await capture.settle()
        outgoing?.pointerMoved(inside: true)
        #expect(clock.delays.isEmpty)
        weak var disposed = outgoing
        outgoing = nil
        #expect(disposed == nil, "The departing controller really deallocated")
        next.reportsCapture = true
        next.setVisible(true)
        next.pointerMoved(inside: true)
        next.pointerMoved(inside: false)
        #expect(clock.delays == [2.5], "Leaving the live indicator must release the last live hold")
        clock.advance(1000)
        #expect(capture.notice == nil, "A dead controller must not hold every later notice forever")
    }

    @Test func movingAHoveredResultAwayFromThePointerLetsItFold() async throws {
        let model = model(), clock = ChronologicalTimers(), capture = capture(model, clock)
        let defaults = InstanceScope.current.defaults
        let old = defaults.object(forKey: DropletPlacement.edgeKey)
        defaults.set(DropletEdge.top.rawValue, forKey: DropletPlacement.edgeKey)
        let droplet = TodayDropletController(model: model, capture: capture)
        capture.opensWorkingLine = false
        droplet.reportsCapture = true
        droplet.setVisible(true)
        defer {
            droplet.hide()
            if let old { defaults.set(old, forKey: DropletPlacement.edgeKey) } else { defaults.removeObject(forKey: DropletPlacement.edgeKey) }
        }
        capture.text = "move hovered result"
        capture.submit(plain: false)
        await capture.settle()
        droplet.pointerMoved(inside: true)
        #expect(clock.delays.isEmpty)
        let screen = try #require(TodayNotchController.indicatorScreen())
        let mouse = NSEvent.mouseLocation
        #expect(screen.frame.width > 700)
        // Choose a side opposite the current pointer. Do not move the user's pointer.
        let edge: DropletEdge = mouse.x > screen.frame.midX ? .left : .right
        defaults.set(edge.rawValue, forKey: DropletPlacement.edgeKey)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
        #expect(droplet.layout.edge == edge)
        let panelOrigin: CGPoint = edge == .left
            ? CGPoint(x: screen.frame.minX, y: 0)
            : CGPoint(x: screen.frame.maxX - droplet.layout.panelSize.width, y: 0)
        let localX = mouse.x - panelOrigin.x
        #expect(edge == .left ? localX > 308 : localX < droplet.layout.panelSize.width - 308)
        #expect(clock.delays == [2.5], "The moved panel is away from the stationary pointer")
        clock.advance(2.5)
        #expect(!capture.isOpen, "Moving the indicator away must release the old hover hold")
    }
}
