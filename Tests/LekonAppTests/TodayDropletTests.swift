import Foundation
import CoreGraphics
import Testing
import LekonAgent
import LekonCore
@testable import LekonApp

@Suite struct DropletEasingTests {
    @Test func theOvershootConstantPeaksAtFourPercent() {
        let s = DropletEasing.overshoot
        #expect(abs(s - 1.04) < 0.01)
        let peak = (0...2000).map { DropletEasing.ease(Double($0) / 2000) }.max()!
        #expect(abs(peak - 1.04) < 0.0005)
    }

    @Test func theCurveStartsSoftEndsOnTargetAndOnlyReduceMotionLosesTheOvershoot() {
        #expect(DropletEasing.ease(0) == 0)
        #expect(abs(DropletEasing.ease(1) - 1) < 1e-12)
        // A soft start: smoothstep under the back curve leaves the first moment flat, where back alone leaps.
        #expect(DropletEasing.ease(0.01) < 0.01)
        #expect(DropletEasing.ease(0.05) < DropletEasing.back(0.05, s: DropletEasing.overshoot) / 4)
        // Reduce Motion never passes the target.
        let reduced = (0...1000).map { DropletEasing.ease(Double($0) / 1000, s: 0) }
        #expect(reduced.allSatisfy { $0 <= 1 + 1e-12 })
        #expect(zip(reduced, reduced.dropFirst()).allSatisfy { $0 <= $1 + 1e-12 })
        // Out of range clamps.
        #expect(DropletEasing.ease(-1) == 0); #expect(abs(DropletEasing.ease(2) - 1) < 1e-12)
    }

    @Test func backConstantMatchesThePrototypesSearch() {
        #expect(DropletEasing.backConstant(forPeakOvershoot: 0) < 1e-6)
        // The well-known easeOutBack constant overshoots by about 10%.
        #expect(abs(DropletEasing.backConstant(forPeakOvershoot: 0.1) - 1.70158) < 0.01)
    }

    @Test func timingIsTheApprovedOne() {
        #expect(DropletEasing.openDuration == 0.375)
        #expect(abs(DropletEasing.closeDuration - 0.31875) < 1e-9)
        #expect(DropletEasing.hoverOpenDelay == .milliseconds(120))
        #expect(DropletEasing.hoverCloseDelay == .milliseconds(260))
    }

    @Test func theBumpGrowsOnceAndReturnsWithoutWobble() {
        let samples = (0...70).map { DropletEasing.bump(at: Double($0) / 100) }
        #expect(samples.first == 0)
        #expect(samples.allSatisfy { $0 >= 0 })
        #expect(DropletEasing.bump(at: DropletEasing.bumpDuration) == 0)
        #expect(DropletEasing.bump(at: -0.1) == 0)
        let peak = samples.indices.max { samples[$0] < samples[$1] }!
        #expect(zip(samples[..<peak], samples[1...peak]).allSatisfy { $0 <= $1 })
        #expect(zip(samples[peak...], samples[(peak + 1)...]).allSatisfy { $0 >= $1 })
    }
}

@Suite struct DropletOutlineTests {
    @Test func theCollapsedBeadIsRadiusFifteenWithHalfRadiusFillets() {
        let bead = DropletOutline.collapsed
        #expect(DropletOutline.radius == 15); #expect(DropletOutline.fillet == 7.5)
        #expect(bead.halfWidth == 15); #expect(bead.cornerRadius == 15)
        #expect(bead.depth == 22.5); #expect(bead.reach == 22.5)
    }

    @Test func theCollapsedPathIsEdgeFilletSideHalfCircleSideFillet() {
        let path = DropletOutline.collapsed.path(center: 100)
        let box = path.boundingBoxOfPath
        // Fillets reach f past the bead on each side, along the edge; the bead hangs f + r deep.
        #expect(abs(box.minX - (100 - 15 - 7.5)) < 0.01); #expect(abs(box.maxX - (100 + 15 + 7.5)) < 0.01)
        #expect(abs(box.minY) < 0.01); #expect(abs(box.maxY - 22.5) < 0.01)
        // The round end: the bead's centre and points on its circle are inside, the corners beside it are not.
        #expect(path.contains(CGPoint(x: 100, y: 7.5)))
        #expect(path.contains(CGPoint(x: 100, y: 22)))
        #expect(!path.contains(CGPoint(x: 86, y: 21)))
        #expect(!path.contains(CGPoint(x: 114, y: 21)))
        // The fillets are concave: just past the side at the edge is inside, a fillet radius out and down is not.
        #expect(path.contains(CGPoint(x: 84, y: 0.5)))
        #expect(!path.contains(CGPoint(x: 84, y: 6.5)))
        #expect(!path.contains(CGPoint(x: 116, y: 6.5)))
    }

    @Test func theExpandedPathHasTheSameFilletsAndEighteenPointCorners() {
        let panel = DropletOutline.expanded(along: 300, across: 200)
        #expect(panel.halfWidth == 150); #expect(panel.depth == 200); #expect(panel.cornerRadius == 18)
        let path = panel.path(center: 200)
        let box = path.boundingBoxOfPath
        #expect(abs(box.minX - (50 - 7.5)) < 0.01); #expect(abs(box.maxX - (350 + 7.5)) < 0.01)
        #expect(abs(box.maxY - 200) < 0.01)
        // Rounded end corners: the corner point itself is outside, the corner's inner arc is inside.
        #expect(!path.contains(CGPoint(x: 50.5, y: 199.5)))
        #expect(path.contains(CGPoint(x: 50 + 18, y: 199)))
        #expect(path.contains(CGPoint(x: 51, y: 182)))
    }

    @Test func theCornerNeverExceedsTheHalfWidthAndTheSideNeverShortensPastTheFillet() {
        let thin = DropletOutline(halfWidth: 4, depth: 5, cornerRadius: 18)
        #expect(thin.reach == 7.5 + 4)
        let box = thin.path(center: 50).boundingBoxOfPath
        #expect(abs(box.maxY - 11.5) < 0.01)
    }

    @Test func swellingGrowsDepthAndHalfAsMuchWidth() {
        let bead = DropletOutline.collapsed.swelling(by: 4)
        #expect(bead.depth == 26.5); #expect(bead.halfWidth == 17); #expect(bead.cornerRadius == 15)
        #expect(DropletOutline.collapsed.swelling(by: 0) == .collapsed)
        #expect(DropletOutline.collapsed.swelling(by: -100).depth == 4)
    }

    @Test func sideEdgesAreTheTopEdgeTurned() {
        let size = CGSize(width: 100, height: 300)
        #expect(DropletFrame.point(a: 150, d: 10, edge: .top, in: size) == CGPoint(x: 150, y: 10))
        #expect(DropletFrame.point(a: 150, d: 10, edge: .left, in: size) == CGPoint(x: 10, y: 150))
        #expect(DropletFrame.point(a: 150, d: 10, edge: .right, in: size) == CGPoint(x: 90, y: 150))
        let shape = DropletShape(outline: .collapsed, edge: .right)
        let box = shape.path(in: CGRect(origin: .zero, size: size)).boundingRect
        // The bead hugs the right edge, f + r deep, centred along it.
        #expect(abs(box.maxX - 100) < 0.01); #expect(abs(box.minX - (100 - 22.5)) < 0.01)
        #expect(abs(box.midY - 150) < 0.01)
        let left = DropletShape(outline: .collapsed, edge: .left).path(in: CGRect(origin: .zero, size: size)).boundingRect
        #expect(abs(left.minX) < 0.01); #expect(abs(left.maxX - 22.5) < 0.01)
    }

    @Test func theTweenMovesHalfWidthDepthAndCornerTogetherOnTheCurve() {
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        let open = DropletOutline.expanded(along: 300, across: 200)
        let tween = DropletTween(from: .collapsed, to: open, start: start, duration: DropletEasing.openDuration, overshoot: DropletEasing.overshoot)
        #expect(tween.value(at: start) == .collapsed)
        let mid = tween.value(at: start.addingTimeInterval(DropletEasing.openDuration / 2))
        let e = CGFloat(DropletEasing.ease(0.5))
        #expect(abs(mid.halfWidth - (15 + 135 * e)) < 1e-9)
        #expect(abs(mid.depth - (22.5 + 177.5 * e)) < 1e-9)
        #expect(abs(mid.cornerRadius - (15 + 3 * e)) < 1e-9)
        // Past the target near the end, then exactly on it.
        #expect(tween.value(at: start.addingTimeInterval(DropletEasing.openDuration * 0.8)).halfWidth > 150)
        #expect(tween.value(at: start.addingTimeInterval(DropletEasing.openDuration)) == open)
        #expect(!tween.isRunning(at: start.addingTimeInterval(1)))
        // Closing dips below the bead before settling on it.
        let close = DropletTween(from: open, to: .collapsed, start: start, duration: DropletEasing.closeDuration, overshoot: DropletEasing.overshoot)
        let dip = (1...99).map { close.value(at: start.addingTimeInterval(DropletEasing.closeDuration * Double($0) / 100)).halfWidth }.min()!
        #expect(dip < 15)
    }
}

@MainActor
@Suite struct DropletLayoutTests {
    @Test func expandedSizeFollowsTheContentAndTheEdge() {
        #expect(TodayDropletLayout.outline(expanded: false, edge: .top, contentHeight: 240) == .collapsed)
        #expect(TodayDropletLayout.outline(expanded: true, edge: .top, contentHeight: 240) == .expanded(along: 300, across: 240))
        #expect(TodayDropletLayout.outline(expanded: true, edge: .left, contentHeight: 240) == .expanded(along: 240, across: 300))
        // Capped at the panel's room.
        #expect(TodayDropletLayout.outline(expanded: true, edge: .top, contentHeight: 5000).depth == TodayDropletLayout.maxContentHeight)
    }

    @Test func thePanelHasRoomForTheOvershootOnEveryEdge() {
        for edge in DropletEdge.allCases {
            let size = TodayDropletLayout.panelSize(edge: edge)
            let (along, across) = DropletFrame.alongAcross(size, edge: edge)
            let widest = TodayDropletLayout.outline(expanded: true, edge: edge, contentHeight: .infinity)
            let peak = DropletEasing.ease(0.7) // past the target, near the peak
            #expect(peak > 1)
            #expect((widest.halfWidth * 1.04 + DropletOutline.fillet) * 2 <= along)
            #expect(widest.depth * 1.04 <= across)
        }
    }

    @Test func clicksOnTheBeadHitAndClicksBesideItPassThrough() {
        let layout = TodayDropletLayout()
        let size = layout.panelSize, c = size.width / 2
        #expect(layout.shapeContains(CGPoint(x: c, y: 0)))
        #expect(layout.shapeContains(CGPoint(x: c, y: 20)))
        #expect(!layout.shapeContains(CGPoint(x: c + 40, y: 5)))
        #expect(!layout.shapeContains(CGPoint(x: c, y: 40)))
        // Hover reaches a little further than the bead.
        #expect(layout.hoverContains(CGPoint(x: c + 20, y: 30)))
        #expect(!layout.hoverContains(CGPoint(x: c, y: 60)))
        layout.expanded = true; layout.contentHeight = 200
        #expect(layout.shapeContains(CGPoint(x: c + 140, y: 150)))
        #expect(layout.hoverContains(CGPoint(x: c, y: 205)))

        layout.expanded = false; layout.edge = .right
        let side = layout.panelSize
        #expect(layout.shapeContains(CGPoint(x: side.width - 1, y: side.height / 2)))
        #expect(!layout.shapeContains(CGPoint(x: 10, y: side.height / 2)))
    }

    @Test func theBeadCountFitsTheBead() {
        #expect(TodayDropletView.beadCount(0) == "0")
        #expect(TodayDropletView.beadCount(42) == "42")
        #expect(TodayDropletView.beadCount(140) == "99+")
    }
}

@Suite struct DropletPlacementTests {
    @Test func positionIsAFractionAlongTheEdgeKeptOnScreen() {
        let c = DropletScreenPlacement.center(position: 0.3, edge: .top, edgeLength: 1000, halfReach: 157.5, menuBar: 24)
        #expect(c == 300)
        #expect(DropletScreenPlacement.center(position: 0, edge: .top, edgeLength: 1000, halfReach: 157.5, menuBar: 24) == 8 + 157.5)
        #expect(DropletScreenPlacement.center(position: 1, edge: .top, edgeLength: 1000, halfReach: 157.5, menuBar: 24) == 1000 - 8 - 157.5)
        // A side droplet stays below the menu bar.
        #expect(DropletScreenPlacement.center(position: 0, edge: .left, edgeLength: 900, halfReach: 100, menuBar: 24) == 132)
        // An edge too short for the droplet centres it.
        #expect(DropletScreenPlacement.center(position: 0.1, edge: .top, edgeLength: 200, halfReach: 157.5, menuBar: 24) == 100)
    }

    @Test func aTopDropletKeepsClearOfTheCameraNotch() {
        let notch: ClosedRange<CGFloat> = 656...856
        // Default spot on a 1512 pt notched screen is already clear.
        let def = DropletScreenPlacement.center(position: DropletPlacement.defaultPosition, edge: .top, edgeLength: 1512, halfReach: 157.5, menuBar: 37, notch: notch)
        #expect(def == 1512 * 0.3)
        #expect(def + 157.5 <= notch.lowerBound)
        // Asked for the middle, it moves to the nearer side.
        let left = DropletScreenPlacement.center(position: 0.48, edge: .top, edgeLength: 1512, halfReach: 157.5, menuBar: 37, notch: notch)
        #expect(left == notch.lowerBound - 8 - 157.5)
        let right = DropletScreenPlacement.center(position: 0.55, edge: .top, edgeLength: 1512, halfReach: 157.5, menuBar: 37, notch: notch)
        #expect(right == notch.upperBound + 8 + 157.5)
        // Side edges ignore the notch.
        #expect(DropletScreenPlacement.center(position: 0.5, edge: .left, edgeLength: 982, halfReach: 100, menuBar: 37, notch: notch) == 491)
    }

    @Test func settingsDefaultToTheNotchAndATopDropletAThirdAlong() throws {
        let suite = "lekon-droplet-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(TodayIndicatorStyle.load(defaults) == .notch)
        #expect(DropletPlacement.load(defaults) == DropletPlacement(edge: .top, position: 0.3))

        defaults.set("droplet", forKey: TodayIndicatorStyle.key)
        defaults.set("right", forKey: DropletPlacement.edgeKey)
        defaults.set(0.75, forKey: DropletPlacement.positionKey)
        #expect(TodayIndicatorStyle.load(defaults) == .droplet)
        #expect(DropletPlacement.load(defaults) == DropletPlacement(edge: .right, position: 0.75))

        // The values older builds stored still read the same; unknown ones fall back.
        defaults.set("floating", forKey: TodayIndicatorStyle.key)
        #expect(TodayIndicatorStyle.load(defaults) == .floating)
        defaults.set("bubble", forKey: TodayIndicatorStyle.key)
        defaults.set("bottom", forKey: DropletPlacement.edgeKey)
        defaults.set(4.0, forKey: DropletPlacement.positionKey)
        #expect(TodayIndicatorStyle.load(defaults) == .notch)
        #expect(DropletPlacement.load(defaults) == DropletPlacement(edge: .top, position: 1))
        #expect(DropletPlacement.clampPosition(.nan) == DropletPlacement.defaultPosition)
    }

    @Test func aNewTaskOnTheSameDayBumpsTheBead() {
        let base = DropletArrivals(day: "2026-12-08", today: ["a"], nextActions: 3)
        #expect(!base.hasNew(since: nil))
        #expect(!base.hasNew(since: base))
        #expect(DropletArrivals(day: "2026-12-08", today: ["a", "b"], nextActions: 3).hasNew(since: base))
        #expect(DropletArrivals(day: "2026-12-08", today: ["a"], nextActions: 4).hasNew(since: base))
        // Completing or removing is not an arrival, and neither is the day rolling over.
        #expect(!DropletArrivals(day: "2026-12-08", today: [], nextActions: 2).hasNew(since: base))
        #expect(!DropletArrivals(day: "2026-12-09", today: ["x", "y"], nextActions: 9).hasNew(since: base))
    }
}

@MainActor
@Suite struct DropletControllerTests {
    private func makeController(reduceMotion: Bool = false) -> TodayDropletController {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-droplet-\(UUID().uuidString)")
        let model = AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"), suggestionsConfiguration: { _ in
            ProposalEngine.Configuration(binaryOverride: URL(fileURLWithPath: "/nonexistent/claude"), workingDirectory: directory.appendingPathComponent("agent"))
        })
        return TodayDropletController(model: model, capture: QuickCapture(app: model), presents: false, reduceMotion: { reduceMotion })
    }

    @Test func hoverOpensAfterAPauseAndClosesAMomentAfterLeaving() async throws {
        let droplet = makeController()
        droplet.pointerMoved(inside: true)
        #expect(!droplet.layout.expanded)
        try await Task.sleep(for: .milliseconds(60))
        #expect(!droplet.layout.expanded)
        try await Task.sleep(for: .milliseconds(200))
        #expect(droplet.layout.expanded)

        droplet.pointerMoved(inside: false)
        try await Task.sleep(for: .milliseconds(120))
        #expect(droplet.layout.expanded)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!droplet.layout.expanded)
    }

    @Test func aPointerThatOnlyGrazesTheBeadNeverOpensIt() async throws {
        let droplet = makeController()
        droplet.pointerMoved(inside: true)
        try await Task.sleep(for: .milliseconds(40))
        droplet.pointerMoved(inside: false)
        try await Task.sleep(for: .milliseconds(250))
        #expect(!droplet.layout.expanded)
    }

    @Test func pressTogglesAndReduceMotionSkipsTheBump() {
        let droplet = makeController()
        let openings = droplet.layout.openings
        droplet.press()
        #expect(droplet.layout.expanded); #expect(droplet.layout.openings == openings + 1)
        // A close started mid-open begins from the shape on screen, not from the open target.
        let now = Date()
        let shown = droplet.layout.presented(at: now)
        droplet.press()
        #expect(!droplet.layout.expanded)
        #expect(droplet.layout.tween.to == .collapsed)
        #expect(abs(droplet.layout.tween.from.depth - shown.depth) < 5)
        droplet.bump()
        #expect(droplet.layout.bumpedAt != nil)

        let still = makeController(reduceMotion: true)
        still.bump()
        #expect(still.layout.bumpedAt == nil)
    }
}
