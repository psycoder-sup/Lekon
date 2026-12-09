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
    /// Suggestions at work: a gentle breath, like the notch's turning sun.
    static func pulse(at t: Double) -> Double { sin(t * 4) * 1.1 }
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
            if c > left && c < right {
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
