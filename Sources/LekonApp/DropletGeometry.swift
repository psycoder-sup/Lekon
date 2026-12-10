import Foundation
import CoreGraphics

/// The screen edge the droplet hangs from.
enum DropletEdge: String, CaseIterable, Identifiable, Sendable {
    case top, left, right
    var id: String { rawValue }
    var label: String { switch self { case .top: "Top"; case .left: "Left"; case .right: "Right" } }
}

/// Which Today indicator shows. One at a time: two indicators would show the same numbers twice, and the notch and a top droplet would share the edge.
/// The raw values are the ones the "Today Chip Style" setting already stores, so a Mac that never chose keeps the notch.
enum TodayIndicatorStyle: String, CaseIterable, Identifiable, Sendable {
    case notch, floating, droplet
    var id: String { rawValue }
    var label: String { switch self { case .notch: "Notch"; case .floating: "Floating"; case .droplet: "Droplet" } }

    static let key = "todayChipStyle"
    static let defaultStyle = TodayIndicatorStyle.notch

    /// A missing or unknown value is the notch, the style every Mac had before the others.
    init(stored: String?) { self = stored.flatMap(TodayIndicatorStyle.init(rawValue:)) ?? Self.defaultStyle }

    static func load(_ defaults: UserDefaults) -> TodayIndicatorStyle { TodayIndicatorStyle(stored: defaults.string(forKey: key)) }
}

/// The droplet's edge and position along it, per Mac, next to the notch's display setting.
struct DropletPlacement: Equatable, Sendable {
    static let edgeKey = "todayDropletEdge"
    static let positionKey = "todayDropletPosition"
    /// About a third from the left of the top edge: clear of the notch, which sits in the middle.
    static let defaultPosition = 0.3

    var edge: DropletEdge = .top
    /// 0 is the left end of the top edge, or the top end of a side edge; 1 is the other end.
    var position = DropletPlacement.defaultPosition

    static func clampPosition(_ value: Double) -> Double { value.isFinite ? min(1, max(0, value)) : defaultPosition }

    static func load(_ defaults: UserDefaults) -> DropletPlacement {
        let edge = defaults.string(forKey: edgeKey).flatMap(DropletEdge.init(rawValue:)) ?? .top
        let position = defaults.object(forKey: positionKey) == nil ? defaultPosition : clampPosition(defaults.double(forKey: positionKey))
        return DropletPlacement(edge: edge, position: position)
    }

    /// Each display's own placement, by display UUID. The two keys above always hold the placement on the display the droplet is on now, which is what Settings shows.
    static let displaysKey = "todayDropletDisplays"

    /// The placement saved for this display, or nil when it has none.
    static func saved(_ defaults: UserDefaults, display: String) -> DropletPlacement? {
        guard !display.isEmpty, let entry = defaults.dictionary(forKey: displaysKey)?[display] as? [String: Any],
              let edge = (entry["edge"] as? String).flatMap(DropletEdge.init(rawValue:)), let position = entry["position"] as? Double else { return nil }
        return DropletPlacement(edge: edge, position: clampPosition(position))
    }

    /// Saves this placement for the display and as the one Settings shows. Writes only what changed, since every write wakes the defaults observers.
    func save(_ defaults: UserDefaults, display: String) {
        if defaults.string(forKey: Self.edgeKey) != edge.rawValue { defaults.set(edge.rawValue, forKey: Self.edgeKey) }
        if defaults.object(forKey: Self.positionKey) as? Double != position { defaults.set(position, forKey: Self.positionKey) }
        guard !display.isEmpty, Self.saved(defaults, display: display) != self else { return }
        var all = defaults.dictionary(forKey: Self.displaysKey) ?? [:]
        all[display] = ["edge": edge.rawValue, "position": position]
        defaults.set(all, forKey: Self.displaysKey)
    }

    /// The placement for the display the droplet is about to be placed on. `previous` is the display it was last placed on and the placement it had there.
    /// On the same display, a change to the two keys came from Settings, so the display keeps it. On another display, that display's own placement comes back,
    /// and a display seen for the first time starts from where the droplet was. Either way the keys and the display's entry agree afterwards.
    static func resolve(_ defaults: UserDefaults, display: String, previous: (display: String, placement: DropletPlacement)?) -> DropletPlacement {
        let shown = load(defaults)
        let placement = previous?.display == display ? shown : saved(defaults, display: display) ?? shown
        placement.save(defaults, display: display)
        return placement
    }
}

/// The owner's approved motion: a soft start, then a slight overshoot that settles back, on open and on close.
enum DropletEasing {
    static let openDuration: Double = 0.375
    static let closeDuration: Double = openDuration * 0.85
    static let hoverOpenDelay: Duration = .milliseconds(120)
    static let hoverCloseDelay: Duration = .milliseconds(260)
    static let peakOvershoot = 0.04
    /// The back constant whose peak overshoot is 4%, about 1.04.
    static let overshoot = backConstant(forPeakOvershoot: peakOvershoot)

    static func smoothstep(_ x: Double) -> Double { x * x * (3 - 2 * x) }

    /// Ease-out back: 1 + (s+1)(u-1)³ + s(u-1)². s = 0 has no overshoot.
    static func back(_ u: Double, s: Double) -> Double {
        let v = u - 1
        return 1 + (s + 1) * v * v * v + s * v * v
    }

    /// Progress at x in 0...1. Reduce Motion passes s = 0.
    static func ease(_ x: Double, s: Double = overshoot) -> Double {
        let clamped = min(1, max(0, x))
        return back(smoothstep(clamped), s: s)
    }

    /// The peak of back(u) - 1 is 4s³ / 27(s+1)², which grows with s, so bisection finds the s for a peak.
    static func backConstant(forPeakOvershoot peak: Double) -> Double {
        var lo = 0.0, hi = 4.0
        for _ in 0..<60 {
            let s = (lo + hi) / 2
            if 4 * s * s * s / (27 * (s + 1) * (s + 1)) < peak { lo = s } else { hi = s }
        }
        return lo
    }

    /// A new task: the bead grows a little and returns, once, with no wobble. `t` is seconds since it arrived.
    static let bumpDuration: Double = 0.7
    static func bump(at t: Double) -> Double { t >= 0 && t < bumpDuration ? sin(t / bumpDuration * .pi) * 4 : 0 }
}

/// The droplet's outline, in a frame where `a` runs along the edge and `d` goes into the screen (the edge is d = 0).
struct DropletOutline: Equatable, Sendable {
    /// Half the width along the edge, before the fillets.
    var halfWidth: CGFloat
    /// How far into the screen the shape reaches.
    var depth: CGFloat
    /// The end corners. Equal to the half width, the end is a half circle: the bead.
    var cornerRadius: CGFloat

    static let radius: CGFloat = 15
    static let fillet: CGFloat = radius * 0.5
    static let expandedCornerRadius: CGFloat = 18
    static let collapsed = DropletOutline(halfWidth: radius, depth: fillet + radius, cornerRadius: radius)

    static func expanded(along: CGFloat, across: CGFloat) -> DropletOutline {
        DropletOutline(halfWidth: along / 2, depth: across, cornerRadius: expandedCornerRadius)
    }

    /// The bead breathing or bumping: deeper by `amount`, wider by half of it.
    func swelling(by amount: CGFloat) -> DropletOutline {
        guard amount != 0 else { return self }
        return DropletOutline(halfWidth: max(4, halfWidth + amount * 0.5), depth: max(4, depth + amount), cornerRadius: cornerRadius)
    }

    /// Edge, concave fillet, straight side, end corner, end, end corner, straight side, concave fillet, edge.
    /// `center` is the middle along the edge; the path starts and ends on d = 0.
    func path(center c: CGFloat, fillet f: CGFloat = DropletOutline.fillet) -> CGMutablePath {
        let hw = max(0, halfWidth)
        let rc = max(0, min(cornerRadius, hw))
        let s = max(f, depth - rc)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: c - hw - f, y: 0))
        if f > 0 { path.addArc(tangent1End: CGPoint(x: c - hw, y: 0), tangent2End: CGPoint(x: c - hw, y: f), radius: f) }
        path.addLine(to: CGPoint(x: c - hw, y: s))
        if rc > 0 { path.addArc(tangent1End: CGPoint(x: c - hw, y: s + rc), tangent2End: CGPoint(x: c + hw, y: s + rc), radius: rc) }
        path.addLine(to: CGPoint(x: c + hw - rc, y: s + rc))
        if rc > 0 { path.addArc(tangent1End: CGPoint(x: c + hw, y: s + rc), tangent2End: CGPoint(x: c + hw, y: f), radius: rc) }
        path.addLine(to: CGPoint(x: c + hw, y: f))
        if f > 0 { path.addArc(tangent1End: CGPoint(x: c + hw, y: 0), tangent2End: CGPoint(x: c + hw + f, y: 0), radius: f) }
        path.closeSubpath()
        return path
    }

    /// How far the shape reaches into the screen: the straight side never gets shorter than the fillet.
    var reach: CGFloat { max(DropletOutline.fillet + min(cornerRadius, halfWidth), depth) }
}

/// Maps the edge-local frame to a view's top-left-origin coordinates for each edge.
enum DropletFrame {
    static func transform(edge: DropletEdge, in size: CGSize) -> CGAffineTransform {
        switch edge {
        case .top: .identity
        // (a, d) -> (d, a)
        case .left: CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        // (a, d) -> (width - d, a)
        case .right: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: size.width, ty: 0)
        }
    }

    static func point(a: CGFloat, d: CGFloat, edge: DropletEdge, in size: CGSize) -> CGPoint {
        CGPoint(x: a, y: d).applying(transform(edge: edge, in: size))
    }

    /// A local rectangle, a along the edge and d into the screen, in view coordinates.
    static func rect(a: ClosedRange<CGFloat>, d: ClosedRange<CGFloat>, edge: DropletEdge, in size: CGSize) -> CGRect {
        CGRect(x: a.lowerBound, y: d.lowerBound, width: a.upperBound - a.lowerBound, height: d.upperBound - d.lowerBound)
            .applying(transform(edge: edge, in: size))
    }

    /// The length of the panel along the edge, and its depth into the screen.
    static func alongAcross(_ size: CGSize, edge: DropletEdge) -> (along: CGFloat, across: CGFloat) {
        edge == .top ? (size.width, size.height) : (size.height, size.width)
    }
}

/// Where the droplet sits on a screen: a pure function of the screen, so it can be tested without one.
struct DropletScreenPlacement: Equatable {
    /// The droplet's middle along the edge, from the left end of the top edge or the top end of a side edge.
    var center: CGFloat

    /// Room kept at each end of the edge.
    static let endInset: CGFloat = 8

    /// `halfReach` is the widest the droplet gets along the edge from its middle, fillets included. A side droplet stays below
    /// the menu bar; a top droplet keeps clear of the camera notch (`notch`, as an x range from the screen's left), on the side it is nearer.
    static func center(position: Double, edge: DropletEdge, edgeLength: CGFloat, halfReach: CGFloat, menuBar: CGFloat, notch: ClosedRange<CGFloat>? = nil) -> CGFloat {
        let lo = (edge == .top ? endInset : menuBar + endInset) + halfReach
        let hi = edgeLength - endInset - halfReach
        guard lo <= hi else { return edgeLength / 2 }
        var c = min(hi, max(lo, edgeLength * CGFloat(DropletPlacement.clampPosition(position))))
        if edge == .top, let notch {
            let gap: CGFloat = 8
            let left = notch.lowerBound - gap - halfReach, right = notch.upperBound + gap + halfReach
            // Half a point of slack, so a saved position that rests right beside the notch reads back on the same side.
            if c > left + 0.5 && c < right - 0.5 {
                let leftFits = left >= lo, rightFits = right <= hi
                if leftFits && (!rightFits || c - left <= right - c) { c = left } else if rightFits { c = right }
            }
        }
        return c
    }
}

/// When the bead says a new task arrived: one more on Today, or more next actions, on the same day.
struct DropletArrivals: Equatable {
    var day: String
    var today: Set<String>
    var nextActions: Int

    func hasNew(since old: DropletArrivals?) -> Bool {
        guard let old, old.day == day else { return false }
        return !today.subtracting(old.today).isEmpty || nextActions > old.nextActions
    }
}

/// One move of the outline, as in the prototype: from wherever it is now to the target, on the approved curve. A new target starts a new tween from the current shape.
struct DropletTween: Equatable {
    var from: DropletOutline
    var to: DropletOutline
    var start: Date
    var duration: Double
    var overshoot: Double

    static func still(_ outline: DropletOutline) -> DropletTween {
        DropletTween(from: outline, to: outline, start: .distantPast, duration: 0, overshoot: 0)
    }

    func isRunning(at date: Date) -> Bool { duration > 0 && date.timeIntervalSince(start) < duration }

    func value(at date: Date) -> DropletOutline {
        guard isRunning(at: date) else { return to }
        let e = CGFloat(DropletEasing.ease(max(0, date.timeIntervalSince(start)) / duration, s: overshoot))
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * e }
        return DropletOutline(halfWidth: mix(from.halfWidth, to.halfWidth), depth: mix(from.depth, to.depth), cornerRadius: mix(from.cornerRadius, to.cornerRadius))
    }
}

/// The droplet's display, in a frame with a top-left origin, for placing and dragging it without a real screen.
struct DropletScreen: Equatable {
    /// The display's UUID, which keys its saved placement. Empty when unknown.
    var id: String
    var size: CGSize
    var menuBar: CGFloat
    /// The camera notch, as an x range from the screen's left.
    var notch: ClosedRange<CGFloat>?

    func edgeLength(_ edge: DropletEdge) -> CGFloat { edge == .top ? size.width : size.height }

    /// How far along the edge a point is: from the left on the top edge, from the top on a side edge.
    func along(_ p: CGPoint, edge: DropletEdge) -> CGFloat { edge == .top ? p.x : p.y }

    /// How far into the screen a point is from the edge.
    func depth(_ p: CGPoint, edge: DropletEdge) -> CGFloat {
        switch edge { case .top: p.y; case .left: p.x; case .right: size.width - p.x }
    }

    /// The point `along` the edge and `depth` into the screen.
    func point(along a: CGFloat, depth d: CGFloat, edge: DropletEdge) -> CGPoint {
        switch edge { case .top: CGPoint(x: a, y: d); case .left: CGPoint(x: d, y: a); case .right: CGPoint(x: size.width - d, y: a) }
    }

    /// Where the droplet rests for a saved position: clear of the corners, the menu bar and the camera notch.
    func restingCenter(position: Double, edge: DropletEdge) -> CGFloat {
        DropletScreenPlacement.center(position: position, edge: edge, edgeLength: edgeLength(edge), halfReach: TodayDropletLayout.halfReach(edge: edge), menuBar: menuBar, notch: notch)
    }

    /// While it is dragged the bead itself stays on the screen; where it may rest is decided on release.
    func dragRange(_ edge: DropletEdge) -> ClosedRange<CGFloat> {
        let half = DropletOutline.collapsed.halfWidth + DropletOutline.fillet
        let lo = (edge == .top ? 0 : menuBar) + DropletScreenPlacement.endInset + half
        let hi = edgeLength(edge) - DropletScreenPlacement.endInset - half
        return lo <= hi ? lo...hi : (edgeLength(edge) / 2)...(edgeLength(edge) / 2)
    }

    /// The nearest edge the droplet can hang from. The bottom is not one, so a point near it goes to the nearer of the others.
    func nearestEdge(to p: CGPoint) -> DropletEdge {
        DropletEdge.allCases.min { depth(p, edge: $0) < depth(p, edge: $1) } ?? .top
    }
}

/// One press on the droplet, from mouse-down to mouse-up, in the screen's top-left frame. Pure, so the rules can be tested without a pointer.
struct DropletDrag: Equatable {
    /// A press that moves this far is a drag, not a click.
    static let threshold: CGFloat = 4
    /// Past this far into the screen the bead leaves its edge and follows the pointer; nearer, it slides along the edge.
    static let detachDepth: CGFloat = 44
    /// Where the round part of the hanging bead is centred, from the edge.
    static let beadDepth: CGFloat = DropletOutline.collapsed.depth - DropletOutline.radius

    var edge: DropletEdge
    var start: CGPoint
    /// The pointer's offset from the bead's centre at the press, so the bead does not jump under it.
    var grab: CGVector
    private(set) var moved = false
    /// The bead has left its edge and follows the pointer freely, until the release snaps it to an edge.
    private(set) var detached = false

    /// `center` is the droplet's middle along `edge` when the press began.
    init(edge: DropletEdge, center: CGFloat, start: CGPoint, screen: DropletScreen) {
        self.edge = edge
        self.start = start
        let bead = screen.point(along: center, depth: Self.beadDepth, edge: edge)
        grab = CGVector(dx: start.x - bead.x, dy: start.y - bead.y)
    }

    static func isDrag(from a: CGPoint, to b: CGPoint) -> Bool { hypot(b.x - a.x, b.y - a.y) >= threshold }

    /// Where the bead's centre is for a pointer at `p`.
    func bead(for p: CGPoint) -> CGPoint { CGPoint(x: p.x - grab.dx, y: p.y - grab.dy) }

    /// Records a move. Returns true once the press has become a drag.
    @discardableResult
    mutating func move(to p: CGPoint, screen: DropletScreen) -> Bool {
        if !moved, Self.isDrag(from: start, to: p) { moved = true }
        guard moved else { return false }
        detached = screen.depth(bead(for: p), edge: edge) > Self.detachDepth
        return true
    }

    /// The droplet's middle along its own edge while it slides there.
    func slide(for p: CGPoint, screen: DropletScreen) -> CGFloat {
        let range = screen.dragRange(edge)
        return min(range.upperBound, max(range.lowerBound, screen.along(bead(for: p), edge: edge)))
    }

    /// Where it rests after a release at `p`: on its own edge if it never left it, otherwise on the nearest edge, pushed clear of the notch and the corners.
    func drop(at p: CGPoint, screen: DropletScreen) -> (placement: DropletPlacement, center: CGFloat) {
        let bead = bead(for: p)
        let target = detached ? screen.nearestEdge(to: bead) : edge
        let length = screen.edgeLength(target)
        let along = min(length, max(0, screen.along(bead, edge: target)))
        let center = screen.restingCenter(position: length > 0 ? Double(along / length) : DropletPlacement.defaultPosition, edge: target)
        return (DropletPlacement(edge: target, position: length > 0 ? DropletPlacement.clampPosition(Double(center / length)) : DropletPlacement.defaultPosition), center)
    }
}
