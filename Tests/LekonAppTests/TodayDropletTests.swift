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

/// A 14-inch MacBook Pro's screen: a notch in the middle of the top edge, under a 37 pt menu bar.
private let notched = DropletScreen(id: "built-in", size: CGSize(width: 1512, height: 982), menuBar: 37, notch: 656...856)

@Suite struct DropletDragTests {
    /// A press on the bead of a top droplet centred at `center`.
    private func press(edge: DropletEdge = .top, center: CGFloat = 400, screen: DropletScreen = notched) -> (DropletDrag, CGPoint) {
        let start = screen.point(along: center, depth: DropletDrag.beadDepth, edge: edge)
        return (DropletDrag(edge: edge, center: center, start: start, screen: screen), start)
    }

    @Test func aPressBecomesADragAfterAFewPoints() {
        #expect(DropletDrag.threshold == 4)
        #expect(!DropletDrag.isDrag(from: .zero, to: CGPoint(x: 2, y: 2)))
        #expect(DropletDrag.isDrag(from: .zero, to: CGPoint(x: 3, y: 3)))
        var (drag, start) = press()
        let small = drag.move(to: CGPoint(x: start.x + 3, y: start.y), screen: notched)
        #expect(!small); #expect(!drag.moved)
        let enough = drag.move(to: CGPoint(x: start.x + 4, y: start.y), screen: notched)
        #expect(enough)
        // Once a drag, always a drag: coming back to the start does not make it a click again.
        let back = drag.move(to: start, screen: notched)
        #expect(back); #expect(drag.moved)
    }

    @Test func nearItsEdgeTheBeadSlidesAlongItAndFurtherInItLifts() {
        var (drag, start) = press()
        drag.move(to: CGPoint(x: start.x + 120, y: start.y + 20), screen: notched)
        #expect(!drag.detached)
        #expect(drag.slide(for: CGPoint(x: start.x + 120, y: start.y + 20), screen: notched) == 520)
        // The bead stays on the screen while it slides, however far the pointer goes.
        #expect(drag.slide(for: CGPoint(x: -300, y: start.y), screen: notched) == notched.dragRange(.top).lowerBound)
        #expect(notched.dragRange(.top).lowerBound == 8 + 15 + 7.5)
        drag.move(to: CGPoint(x: start.x, y: start.y + 60), screen: notched)
        #expect(drag.detached)
        // Back near the edge, it hangs from it again.
        drag.move(to: CGPoint(x: start.x, y: start.y + 10), screen: notched)
        #expect(!drag.detached)
    }

    @Test func aReleaseInsideTheScreenSnapsToTheNearestSupportedEdge() {
        func drop(at p: CGPoint) -> DropletPlacement {
            var (drag, _) = press()
            drag.move(to: p, screen: notched)
            #expect(drag.detached)
            return drag.drop(at: p, screen: notched).placement
        }
        // The bead's centre is where the pointer pressed it, so these are bead positions too.
        #expect(drop(at: CGPoint(x: 60, y: 500)).edge == .left)
        #expect(drop(at: CGPoint(x: 1450, y: 500)).edge == .right)
        #expect(drop(at: CGPoint(x: 1000, y: 120)).edge == .top)
        // The bottom is not an edge: near it, the nearer of the others wins.
        #expect(drop(at: CGPoint(x: 700, y: 960)).edge == .left)
        #expect(drop(at: CGPoint(x: 1300, y: 960)).edge == .right)
        // On the new edge it keeps the pointer's place along it.
        let left = drop(at: CGPoint(x: 60, y: 500))
        #expect(abs(left.position - 500.0 / 982) < 0.001)
    }

    @Test func aDragThatNeverLeftItsEdgeStaysOnIt() {
        var (drag, start) = press()
        // Into the top-left corner, but no deeper than the slide band: still the top edge.
        let p = CGPoint(x: 2, y: start.y + 30)
        drag.move(to: p, screen: notched)
        let (placement, center) = drag.drop(at: p, screen: notched)
        #expect(placement.edge == .top)
        #expect(center == notched.restingCenter(position: 0, edge: .top))
    }

    @Test func itNeverRestsOverTheCameraNotchOrInACorner() {
        let half = TodayDropletLayout.halfReach(edge: .top)
        func slide(to x: CGFloat) -> (DropletPlacement, CGFloat) {
            var (drag, start) = press()
            let p = CGPoint(x: x, y: start.y)
            drag.move(to: p, screen: notched)
            return drag.drop(at: p, screen: notched)
        }
        // Over the notch: pushed to the nearer side, with the whole open panel clear of it.
        let (leftOfNotch, l) = slide(to: 740)
        #expect(l == 656 - 8 - half)
        let (rightOfNotch, r) = slide(to: 780)
        #expect(r == 856 + 8 + half)
        // The saved position is where it rests, so Settings shows it and it comes back to the same spot.
        #expect(abs(notched.restingCenter(position: leftOfNotch.position, edge: .top) - l) < 0.01)
        #expect(abs(notched.restingCenter(position: rightOfNotch.position, edge: .top) - r) < 0.01)
        // In a corner: pushed along the edge until the open panel fits.
        #expect(slide(to: 10).1 == 8 + half)
        #expect(slide(to: 1510).1 == 1512 - 8 - half)
        // A side droplet dropped in a top corner goes below the menu bar.
        var (drag, _) = press()
        let corner = CGPoint(x: 1500, y: 60)
        drag.move(to: corner, screen: notched)
        let (side, c) = drag.drop(at: corner, screen: notched)
        #expect(side.edge == .right)
        #expect(c == 37 + 8 + TodayDropletLayout.halfReach(edge: .right))
    }

    @Test func aScreenWithoutANotchLetsItRestInTheMiddle() {
        let plain = DropletScreen(id: "external", size: CGSize(width: 1920, height: 1080), menuBar: 24, notch: nil)
        var (drag, start) = press(screen: plain)
        let p = CGPoint(x: 960, y: start.y)
        drag.move(to: p, screen: plain)
        #expect(drag.drop(at: p, screen: plain).center == 960)
    }
}

@Suite struct DropletDisplayPlacementTests {
    private func suite() throws -> (UserDefaults, String) {
        let name = "lekon-droplet-tests-\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: name)), name)
    }

    @Test func eachDisplayKeepsItsOwnPlacementAndSettingsShowsTheCurrentOne() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        // A display seen for the first time starts from the placement Settings shows.
        var placed = DropletPlacement.resolve(defaults, display: "A", previous: nil)
        #expect(placed == DropletPlacement())
        #expect(DropletPlacement.saved(defaults, display: "A") == DropletPlacement())

        // A drag on A saves there.
        let onA = DropletPlacement(edge: .left, position: 0.6)
        onA.save(defaults, display: "A")
        placed = DropletPlacement.resolve(defaults, display: "A", previous: ("A", placed))
        #expect(placed == onA)

        // Moving to B: B starts where the droplet was, then keeps its own.
        placed = DropletPlacement.resolve(defaults, display: "B", previous: ("A", placed))
        #expect(placed == onA)
        let onB = DropletPlacement(edge: .right, position: 0.2)
        onB.save(defaults, display: "B")
        #expect(DropletPlacement.load(defaults) == onB)

        // Back on A, A's placement returns, and Settings shows it.
        placed = DropletPlacement.resolve(defaults, display: "A", previous: ("B", onB))
        #expect(placed == onA)
        #expect(DropletPlacement.load(defaults) == onA)
        #expect(DropletPlacement.saved(defaults, display: "B") == onB)
    }

    @Test func aChangeInSettingsIsSavedForTheDisplayItIsOn() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let first = DropletPlacement.resolve(defaults, display: "A", previous: nil)
        // Settings writes the two keys, as its Edge picker and Position slider do.
        defaults.set("right", forKey: DropletPlacement.edgeKey)
        defaults.set(0.8, forKey: DropletPlacement.positionKey)
        let placed = DropletPlacement.resolve(defaults, display: "A", previous: ("A", first))
        #expect(placed == DropletPlacement(edge: .right, position: 0.8))
        #expect(DropletPlacement.saved(defaults, display: "A") == placed)
        // An unreadable entry is no entry.
        defaults.set(["C": ["edge": "bottom", "position": 0.5]], forKey: DropletPlacement.displaysKey)
        #expect(DropletPlacement.saved(defaults, display: "C") == nil)
        #expect(DropletPlacement.saved(defaults, display: "") == nil)
    }
}

@MainActor
@Suite struct DropletDragControllerTests {
    private func makeController(_ defaults: UserDefaults) -> TodayDropletController {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-droplet-\(UUID().uuidString)")
        let model = AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"), suggestionsConfiguration: { _ in
            ProposalEngine.Configuration(binaryOverride: URL(fileURLWithPath: "/nonexistent/claude"), workingDirectory: directory.appendingPathComponent("agent"))
        })
        return TodayDropletController(model: model, capture: QuickCapture(app: model), presents: false, defaults: defaults, reduceMotion: { true })
    }

    private func bead(_ defaults: UserDefaults) -> CGPoint {
        CGPoint(x: notched.restingCenter(position: DropletPlacement.load(defaults).position, edge: .top), y: DropletDrag.beadDepth)
    }

    @Test func hoverNeverOpensTheDropletWhileItIsPressedOrDragged() async throws {
        let name = "lekon-droplet-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let droplet = makeController(defaults)
        let start = bead(defaults)
        droplet.pointerMoved(inside: true)
        droplet.pressBegan(at: start, screen: notched)
        droplet.pressMoved(to: CGPoint(x: start.x + 30, y: start.y))
        droplet.pointerMoved(inside: true)
        try await Task.sleep(for: .milliseconds(250))
        #expect(!droplet.layout.expanded)

        // Dropped under the pointer, it waits for the pointer to leave before hover opens it again.
        droplet.pressEnded(at: CGPoint(x: start.x + 30, y: start.y))
        #expect(!droplet.isPressed)
        droplet.pointerMoved(inside: true)
        try await Task.sleep(for: .milliseconds(250))
        #expect(!droplet.layout.expanded)
        droplet.pointerMoved(inside: false)
        droplet.pointerMoved(inside: true)
        // The 120 ms hover delay, with room for a loaded test run.
        try await Task.sleep(for: .milliseconds(400))
        #expect(droplet.layout.expanded)
    }

    @Test func aClickStillOpensTheBeadAndADragFoldsTheOpenPanel() throws {
        let name = "lekon-droplet-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let droplet = makeController(defaults)
        let start = bead(defaults)
        droplet.pressBegan(at: start, screen: notched)
        droplet.pressMoved(to: CGPoint(x: start.x + 2, y: start.y + 1))
        droplet.pressEnded(at: CGPoint(x: start.x + 2, y: start.y + 1))
        #expect(droplet.layout.expanded)
        // Nothing moved, so nothing was saved.
        #expect(defaults.object(forKey: DropletPlacement.displaysKey) == nil)

        droplet.pressBegan(at: start, screen: notched)
        droplet.pressMoved(to: CGPoint(x: start.x + 10, y: start.y))
        #expect(!droplet.layout.expanded)
    }

    @Test func aDropIsSavedForItsDisplayAndMovesTheDropletToTheNewEdge() throws {
        let name = "lekon-droplet-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let droplet = makeController(defaults)
        let start = bead(defaults)
        let end = CGPoint(x: 1480, y: 500)
        droplet.pressBegan(at: start, screen: notched)
        droplet.pressMoved(to: CGPoint(x: 900, y: 300))
        #expect(droplet.layout.lifted)
        droplet.pressMoved(to: end)
        droplet.pressEnded(at: end)
        #expect(!droplet.layout.lifted)
        #expect(droplet.layout.edge == .right)
        let saved = try #require(DropletPlacement.saved(defaults, display: notched.id))
        #expect(saved.edge == .right)
        #expect(abs(saved.position - 500.0 / 982) < 0.001)
        // Settings > Display reads the same two keys.
        #expect(DropletPlacement.load(defaults) == saved)
    }
}

/// A press, a drag and quick capture at once, and Settings edits before the droplet first shows.
@MainActor
@Suite struct DropletDragRegressionTests {
    private struct Rig {
        var droplet: TodayDropletController
        var capture: QuickCapture
        var defaults: UserDefaults
        var name: String
    }

    /// Holds the planner's answer until the test lets it through, so it arrives at a chosen moment.
    @MainActor final class Gate { var open = true }

    /// The droplet reports quick capture, whose command always needs the user's OK (Run or Cancel), as on the review's reproduction.
    private func rig(reduceMotion: Bool = true, gate: Gate = Gate()) -> Rig {
        let name = "lekon-droplet-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let model = AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"), suggestionsConfiguration: { _ in
            ProposalEngine.Configuration(binaryOverride: URL(fileURLWithPath: "/nonexistent/claude"), workingDirectory: directory.appendingPathComponent("agent"))
        })
        let capture = QuickCapture(app: model, planner: { _ in
            while !gate.open { try await Task.sleep(for: .milliseconds(2)) }
            return CommandPlan(steps: [.archiveProject(id: "awaiting-user-confirmation")])
        }, suggestionsOn: { true }, journal: PendingCaptures(defaults: defaults))
        capture.opensWorkingLine = false
        let droplet = TodayDropletController(model: model, capture: capture, presents: false, defaults: defaults, currentDisplay: { notched.id }, reduceMotion: { reduceMotion })
        droplet.reportsCapture = true
        droplet.setVisible(true)
        return Rig(droplet: droplet, capture: capture, defaults: defaults, name: name)
    }

    private var bead: CGPoint { CGPoint(x: notched.restingCenter(position: DropletPlacement.defaultPosition, edge: .top), y: DropletDrag.beadDepth) }

    private func isConfirming(_ capture: QuickCapture) -> Bool { if case .confirming = capture.notice { true } else { false } }

    @Test func aConfirmationThatOpensDuringThePressComesBackAfterTheDrag() async throws {
        let rig = rig()
        defer { rig.defaults.removePersistentDomain(forName: rig.name) }
        rig.capture.text = "archive old project"
        #expect(rig.capture.submit(plain: false))
        rig.droplet.pressBegan(at: bead, screen: notched)
        await rig.capture.settle()
        #expect(isConfirming(rig.capture)); #expect(rig.droplet.layout.expanded)
        let end = CGPoint(x: bead.x + 80, y: bead.y)
        rig.droplet.pressMoved(to: end)
        #expect(!rig.droplet.layout.expanded, "the drag folds it")
        rig.droplet.pressEnded(at: end)
        #expect(rig.droplet.layout.expanded, "Run and Cancel come back once it lands")
        #expect(rig.droplet.layout.notice == rig.capture.notice)
        // And they stay in reach: hover and the bead's action do not fold a plan waiting for Run.
        rig.droplet.pointerMoved(inside: false)
        rig.droplet.pointerMoved(inside: true)
        try await Task.sleep(for: .milliseconds(400))
        rig.droplet.press()
        #expect(rig.droplet.layout.expanded)
    }

    @Test func aConfirmationThatArrivesMidDragOpensOnLanding() async throws {
        let rig = rig()
        defer { rig.defaults.removePersistentDomain(forName: rig.name) }
        rig.capture.text = "archive old project"
        #expect(rig.capture.submit(plain: false))
        rig.droplet.pressBegan(at: bead, screen: notched)
        let end = CGPoint(x: bead.x + 80, y: bead.y)
        rig.droplet.pressMoved(to: end)
        await rig.capture.settle()
        #expect(isConfirming(rig.capture)); #expect(rig.capture.isOpen)
        #expect(!rig.droplet.layout.expanded, "no panel opens under a dragged bead")
        rig.droplet.pressEnded(at: end)
        #expect(rig.droplet.layout.expanded)
        #expect(rig.droplet.layout.notice == rig.capture.notice)
    }

    @Test func aConfirmationThatArrivesDuringTheFlightOpensOnLanding() async throws {
        let gate = Gate()
        gate.open = false
        let rig = rig(reduceMotion: false, gate: gate)
        defer { rig.defaults.removePersistentDomain(forName: rig.name) }
        // Long enough that the answer surely comes mid-flight, however loaded the test run.
        rig.droplet.flightDuration = 3
        rig.capture.text = "archive old project"
        #expect(rig.capture.submit(plain: false))
        rig.droplet.pressBegan(at: bead, screen: notched)
        let end = CGPoint(x: 60, y: 500)
        rig.droplet.pressMoved(to: end)
        rig.droplet.pressEnded(at: end)
        #expect(rig.droplet.isPressed, "flying to the left edge")
        gate.open = true
        await rig.capture.settle()
        #expect(isConfirming(rig.capture))
        #expect(rig.droplet.isPressed)
        #expect(!rig.droplet.layout.expanded, "no panel opens under a flying bead")
        for _ in 0..<100 where rig.droplet.isPressed { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!rig.droplet.isPressed)
        #expect(rig.droplet.layout.edge == .left)
        #expect(rig.droplet.layout.expanded, "Run and Cancel open once it lands")
        #expect(rig.droplet.layout.notice == rig.capture.notice)
    }

    @Test func aFastReleasePastTheThresholdIsADragNotAClick() {
        let rig = rig()
        defer { rig.defaults.removePersistentDomain(forName: rig.name) }
        rig.droplet.pressBegan(at: bead, screen: notched)
        rig.droplet.pressMoved(to: CGPoint(x: bead.x + 3, y: bead.y))
        rig.droplet.pressEnded(at: CGPoint(x: bead.x + 8, y: bead.y))
        #expect(!rig.droplet.layout.expanded, "the release is eight points from the press")
        #expect(DropletPlacement.saved(rig.defaults, display: notched.id) != nil)
    }

    @Test func theReleasePointDecidesWhetherTheBeadLifted() {
        let rig = rig()
        defer { rig.defaults.removePersistentDomain(forName: rig.name) }
        rig.droplet.pressBegan(at: bead, screen: notched)
        rig.droplet.pressMoved(to: CGPoint(x: 20, y: 40))
        // Released past the lift line, nearest the left edge.
        rig.droplet.pressEnded(at: CGPoint(x: 20, y: 60))
        #expect(rig.droplet.layout.edge == .left)
    }

    @Test func settingsEditedBeforeTheFirstShowArePreserved() async throws {
        let name = "lekon-droplet-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        // Last launch saved this display at left, 0.6.
        DropletPlacement(edge: .left, position: 0.6).save(defaults, display: notched.id)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let model = AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"), suggestionsConfiguration: { _ in
            ProposalEngine.Configuration(binaryOverride: URL(fileURLWithPath: "/nonexistent/claude"), workingDirectory: directory.appendingPathComponent("agent"))
        })
        // This launch the droplet is off, so it never placed itself; Settings > Display picks right, 0.8.
        let droplet = TodayDropletController(model: model, capture: QuickCapture(app: model), presents: false, defaults: defaults, currentDisplay: { notched.id }, reduceMotion: { true })
        defaults.set("right", forKey: DropletPlacement.edgeKey)
        defaults.set(0.8, forKey: DropletPlacement.positionKey)
        try await Task.sleep(for: .milliseconds(50))
        let edited = DropletPlacement(edge: .right, position: 0.8)
        #expect(DropletPlacement.saved(defaults, display: notched.id) == edited)
        // Its first placement keeps the edit, and Settings still shows it.
        #expect(DropletPlacement.resolve(defaults, display: notched.id, previous: nil) == edited)
        #expect(DropletPlacement.load(defaults) == edited)
        _ = droplet
    }

    @Test func withNoEditTheFirstPlacementRestoresTheDisplaysOwn() async throws {
        let name = "lekon-droplet-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let own = DropletPlacement(edge: .left, position: 0.6)
        own.save(defaults, display: notched.id)
        // The droplet was last on another display, so Settings shows that one's placement.
        DropletPlacement(edge: .right, position: 0.2).save(defaults, display: "external")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let model = AppModel(databaseURL: directory.appendingPathComponent("db.sqlite"), suggestionsConfiguration: { _ in
            ProposalEngine.Configuration(binaryOverride: URL(fileURLWithPath: "/nonexistent/claude"), workingDirectory: directory.appendingPathComponent("agent"))
        })
        let droplet = TodayDropletController(model: model, capture: QuickCapture(app: model), presents: false, defaults: defaults, currentDisplay: { notched.id }, reduceMotion: { true })
        try await Task.sleep(for: .milliseconds(50))
        #expect(DropletPlacement.saved(defaults, display: notched.id) == own)
        #expect(DropletPlacement.resolve(defaults, display: notched.id, previous: nil) == own)
        #expect(DropletPlacement.load(defaults) == own)
        _ = droplet
    }
}
