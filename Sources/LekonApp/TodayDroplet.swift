import SwiftUI
import AppKit
import Combine
import LekonCore

/// The droplet's shape: the edge-local outline drawn on whichever edge it hangs from. TodayDropletLayout's tween moves half width, depth and corner radius together.
struct DropletShape: Shape {
    var outline: DropletOutline
    var edge: DropletEdge
    /// The bead breathing or bumping; drawn on top of the animated outline, never animated itself.
    var swell: CGFloat = 0
    /// Dragged off its edge: a round bead with no fillets, until it lands.
    var lifted = false

    func path(in rect: CGRect) -> Path {
        let along = DropletFrame.alongAcross(rect.size, edge: edge).along
        var transform = DropletFrame.transform(edge: edge, in: rect.size).concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY))
        let local: CGPath = if lifted {
            CGPath(ellipseIn: CGRect(x: along / 2 - DropletOutline.radius, y: TodayDropletLayout.liftedDepth - DropletOutline.radius, width: 2 * DropletOutline.radius, height: 2 * DropletOutline.radius), transform: nil)
        } else {
            outline.swelling(by: swell).path(center: along / 2)
        }
        return Path(local.copy(using: &transform) ?? local)
    }
}

/// Shared between the panel and the SwiftUI view, like TodayNotchLayout.
@MainActor final class TodayDropletLayout: ObservableObject {
    @Published var expanded = false
    @Published var edge: DropletEdge = .top
    /// The expanded content's measured height; the panel grows to it, and follows it while open.
    @Published var contentHeight: CGFloat = 160 {
        didSet { if expanded, contentHeight != oldValue { retarget(duration: DropletEasing.openDuration) } }
    }
    /// The shape on screen moves by this tween, not by SwiftUI animation, so a new target always starts from the current shape.
    @Published private(set) var tween = DropletTween.still(.collapsed)
    /// No overshoot, breathing or bump.
    var reduceMotion = false
    private var settle: Task<Void, Never>?
    /// When the last new task arrived, for the bead's one bump.
    @Published var bumpedAt: Date?
    /// Changes every time the panel opens, so the list's failure from the last opening is gone.
    @Published var openings = 0
    /// Set while the panel is open on a quick capture notice instead of Today's list. Kept through the close, so the notice fades out as it was.
    @Published var notice: QuickCaptureNotice?
    /// The bead is being dragged off its edge, or flying back to one.
    @Published var lifted = false
    /// The Glance panel is open: the droplet stays folded, as the notch does, so the two never show the same list.
    @Published var glanceOpen = false
    @Published var sunHovered = false

    nonisolated static let contentWidth: CGFloat = 300
    /// Room for a recalled quick capture result, with its note, above a full list.
    nonisolated static let maxContentHeight: CGFloat = 480
    static let maxListHeight: CGFloat = 300
    /// Room around the expanded droplet inside the panel for the overshoot and the bump.
    nonisolated static let margin: CGFloat = 24
    /// Where a lifted bead is centred in the panel, from its edge, so the whole circle shows.
    nonisolated static let liftedDepth: CGFloat = DropletOutline.radius + 9
    /// The header row of the open panel, where a press can drag the droplet.
    static let headerHeight: CGFloat = 40
    /// The leading end of the header row the sun's click takes: the content's 2 pt and the header's 16 pt of padding, the 17 pt sun, and slack up to the title.
    static let sunTargetWidth: CGFloat = 42

    /// The expanded content's top-left corner in the panel.
    static func contentOrigin(edge: DropletEdge, panel size: CGSize, height: CGFloat) -> CGPoint {
        let along = DropletFrame.alongAcross(size, edge: edge).along
        return switch edge {
        case .top: CGPoint(x: along / 2 - contentWidth / 2, y: 0)
        case .left: CGPoint(x: 0, y: along / 2 - height / 2)
        case .right: CGPoint(x: size.width - contentWidth, y: along / 2 - height / 2)
        }
    }

    /// The panel's frame on a screen (AppKit coordinates) with its middle `center` along the edge. `inset` moves it into the screen, or past the edge when negative.
    static func panelFrame(edge: DropletEdge, center: CGFloat, inset: CGFloat = 0, screen frame: CGRect) -> CGRect {
        let size = panelSize(edge: edge)
        let origin: CGPoint = switch edge {
        case .top: CGPoint(x: frame.minX + center - size.width / 2, y: frame.maxY - size.height - inset)
        case .left: CGPoint(x: frame.minX + inset, y: frame.maxY - center - size.height / 2)
        case .right: CGPoint(x: frame.maxX - size.width - inset, y: frame.maxY - center - size.height / 2)
        }
        return CGRect(origin: origin, size: size)
    }

    /// The panel never resizes, so window resizing can't fight the animation.
    nonisolated static func panelSize(edge: DropletEdge) -> CGSize {
        let along = contentWidthAlong(edge: edge, height: maxContentHeight) + 2 * DropletOutline.fillet + 2 * margin
        let across = (edge == .top ? maxContentHeight : contentWidth) + margin
        return edge == .top ? CGSize(width: along, height: across) : CGSize(width: across, height: along)
    }

    /// Along the edge, the content is its width on the top edge and its height on a side edge.
    nonisolated static func contentWidthAlong(edge: DropletEdge, height: CGFloat) -> CGFloat { edge == .top ? contentWidth : height }

    static func outline(expanded: Bool, edge: DropletEdge, contentHeight: CGFloat) -> DropletOutline {
        guard expanded else { return .collapsed }
        let height = min(maxContentHeight, max(DropletOutline.collapsed.depth, contentHeight))
        return edge == .top ? .expanded(along: contentWidth, across: height) : .expanded(along: height, across: contentWidth)
    }

    /// The widest the droplet gets along the edge from its middle, fillets included, for placing it on the screen.
    nonisolated static func halfReach(edge: DropletEdge) -> CGFloat { contentWidthAlong(edge: edge, height: maxContentHeight) / 2 + DropletOutline.fillet }

    var panelSize: CGSize { Self.panelSize(edge: edge) }

    func presented(at date: Date) -> DropletOutline { tween.value(at: date) }

    /// Open or close on the approved curve: 375 ms open, 0.85 of that to close.
    func setExpanded(_ open: Bool, at date: Date = Date()) {
        guard expanded != open else { return }
        expanded = open
        retarget(duration: open ? DropletEasing.openDuration : DropletEasing.closeDuration, at: date)
    }

    /// Jump to the target with no motion, for an edge change.
    func snap() { settle?.cancel(); tween = .still(outline) }

    private func retarget(duration: Double, at date: Date = Date()) {
        let target = outline
        guard target != tween.to else { return }
        tween = DropletTween(from: presented(at: date), to: target, start: date, duration: duration, overshoot: reduceMotion ? 0 : DropletEasing.overshoot)
        // One more render once it lands, so the view's timeline can pause.
        settle?.cancel()
        settle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration + 0.02))
            guard !Task.isCancelled else { return }
            self?.objectWillChange.send()
        }
    }
    var outline: DropletOutline { Self.outline(expanded: expanded, edge: edge, contentHeight: contentHeight) }

    /// Whether a point (hosting view, top-left origin) is on the shape itself, so the clear rest of the panel passes clicks through.
    func shapeContains(_ point: CGPoint) -> Bool {
        let size = panelSize
        // A point on the screen edge itself sits on the path's boundary, which the fill rule leaves outside.
        let probe: CGPoint = switch edge {
        case .top: CGPoint(x: point.x, y: max(point.y, 0.5))
        case .left: CGPoint(x: max(point.x, 0.5), y: point.y)
        case .right: CGPoint(x: min(point.x, size.width - 0.5), y: point.y)
        }
        return DropletShape(outline: outline, edge: edge, lifted: lifted).path(in: CGRect(origin: .zero, size: size)).contains(probe)
    }

    /// Whether a point is on the open panel's header row, so a press there can drag. Only its sun is a button.
    func headerContains(_ point: CGPoint) -> Bool { headerRect?.contains(point) == true }

    /// Whether a point is on the open panel's sun, with slack around it as on the notch, so the click target isn't a 17 pt square.
    func sunContains(_ point: CGPoint) -> Bool {
        guard let header = headerRect else { return false }
        return CGRect(x: header.minX, y: header.minY, width: Self.sunTargetWidth, height: header.height).contains(point)
    }

    /// The open panel's header row (top-left origin); nil while the droplet is a bead.
    private var headerRect: CGRect? {
        guard expanded else { return nil }
        let origin = Self.contentOrigin(edge: edge, panel: panelSize, height: min(Self.maxContentHeight, contentHeight))
        return CGRect(x: origin.x, y: origin.y, width: Self.contentWidth, height: Self.headerHeight)
    }

    /// Hover reaches a little past the small bead, and past the open panel's edges, so a pointer near it counts.
    func hoverContains(_ point: CGPoint) -> Bool { hoverArea.contains(point) }

    /// Where hover reaches now, in the panel (top-left origin).
    var hoverArea: CGRect { Self.hoverRect(outline: outline, expanded: expanded, edge: edge, panel: panelSize) }

    static func hoverRect(outline: DropletOutline, expanded: Bool, edge: DropletEdge, panel: CGSize) -> CGRect {
        let c = DropletFrame.alongAcross(panel, edge: edge).along / 2
        let half = expanded ? outline.halfWidth + DropletOutline.fillet : max(23, outline.halfWidth + DropletOutline.fillet)
        let depth = expanded ? outline.reach + 8 : max(36, outline.reach + 14)
        return DropletFrame.rect(a: (c - half)...(c + half), d: 0...depth, edge: edge, in: panel)
    }
}

/// A Today indicator that hangs from a screen edge as a small black bead with today's count, and opens on hover into a panel with Today's list.
struct TodayDropletView: View {
    static let ivory = Color(hex: 0xF1E7D6)
    static let countFont = Font.system(size: max(9, DropletOutline.radius * 0.85), weight: .semibold, design: .rounded).monospacedDigit()

    @ObservedObject var model: AppModel
    @ObservedObject var layout: TodayDropletLayout
    @ObservedObject var capture: QuickCapture
    var press: () -> Void
    /// The Done button: folds the notice, or the list under a recalled one, now.
    var done: () -> Void = {}
    /// The sun's action: opens the Glance panel, as the notch's sun does.
    var toggleGlance: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var remaining: Int { model.today?.remaining ?? 0 }

    /// Today's remaining count in the bead; three digits would not fit inside it.
    static func beadCount(_ remaining: Int) -> String { remaining > 99 ? "99+" : "\(remaining)" }

    private var lively: Bool {
        if layout.tween.isRunning(at: Date()) { return true }
        guard !reduceMotion, !layout.expanded else { return false }
        if let bumped = layout.bumpedAt { return Date().timeIntervalSince(bumped) < DropletEasing.bumpDuration }
        return false
    }

    private func swell(at date: Date) -> CGFloat {
        guard !reduceMotion, !layout.expanded else { return 0 }
        guard let bumped = layout.bumpedAt else { return 0 }
        return CGFloat(DropletEasing.bump(at: date.timeIntervalSince(bumped)))
    }

    var body: some View {
        let size = layout.panelSize, edge = layout.edge
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !lively)) { context in
            let shape = DropletShape(outline: layout.presented(at: context.date), edge: edge, swell: swell(at: context.date), lifted: layout.lifted)
            ZStack(alignment: .topLeading) {
                Color.clear
                bead(size: size)
                content(size: size)
            }
            .frame(width: size.width, height: size.height)
            .background(Color.black, in: shape)
            .clipShape(shape)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("droplet")
    }

    /// Today's count, centred in the round part of the bead, and only while it is one. While Suggestions work on a quick capture the sun takes its place and turns.
    private func bead(size: CGSize) -> some View {
        let along = DropletFrame.alongAcross(size, edge: layout.edge).along
        let collapsed = DropletOutline.collapsed
        let depth = layout.lifted ? TodayDropletLayout.liftedDepth : max(collapsed.depth - DropletOutline.radius * 0.95, collapsed.depth / 2)
        let center = DropletFrame.point(a: along / 2, d: depth, edge: layout.edge, in: size)
        let count = Self.beadCount(remaining)
        return Group {
            if Self.beadShowsSun(capture) {
                NotchSun(working: true).font(.system(size: 13)).accessibilityIdentifier("droplet.bead.sun")
            } else {
                Text(count)
                    .font(count.count > 2 ? .system(size: 9, weight: .semibold, design: .rounded) : Self.countFont)
                    .foregroundStyle(Self.ivory)
                    .contentTransition(.numericText())
            }
        }
            .fixedSize()
            .position(center)
            .opacity(layout.expanded ? 0 : 1)
            .animation(.easeOut(duration: layout.expanded ? 0.08 : 0.18).delay(layout.expanded ? 0 : DropletEasing.closeDuration * 0.6), value: layout.expanded)
            .accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, press)
            .accessibilityLabel("Today, \(remaining) remaining, \(model.nextActionCount) next actions" + (capture.isWorking ? ", Lekon is working on a capture" : ""))
            .accessibilityHint(layout.glanceOpen ? "Close the Glance panel" : layout.expanded ? "Collapse" : "Expand")
            // A folded result comes back for the pointer on hover; assistive tech gets its Undo here, as on the notch.
            .accessibilityActions { if capture.recallable != nil { Button("Undo the last capture") { capture.undo() } } }
            .accessibilityIdentifier("droplet.bead")
    }

    /// A working line stays folded in the bead; a plan waiting for Run opens the panel instead.
    static func beadShowsSun(_ capture: QuickCapture) -> Bool {
        if case .working = capture.notice { !capture.isOpen } else { false }
    }

    /// The expanded panel: the same counts and list the notch shows, and how to capture. Laid out at its full size all along so its height is known before it opens.
    private func content(size: CGSize) -> some View {
        let width = TodayDropletLayout.contentWidth
        let height = min(TodayDropletLayout.maxContentHeight, layout.contentHeight)
        let origin = TodayDropletLayout.contentOrigin(edge: layout.edge, panel: size, height: height)
        return Group {
            if let notice = layout.notice { noticePanel(notice) } else { todayPanel }
        }
        .padding(.horizontal, 2)
        .foregroundStyle(Self.ivory)
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { layout.contentHeight = $0 }
        .frame(width: width, height: height, alignment: .top)
        .offset(x: origin.x, y: origin.y)
        .opacity(layout.expanded ? 1 : 0)
        .animation(.easeOut(duration: layout.expanded ? 0.18 : 0.1).delay(layout.expanded ? DropletEasing.openDuration * 0.45 : 0), value: layout.expanded)
        .allowsHitTesting(layout.expanded)
        .accessibilityHidden(!layout.expanded)
    }

    private var headerPadding: CGFloat { layout.edge == .top ? 6 : 0 }
    private var glanceActionName: String { layout.glanceOpen ? "Close the Glance panel" : "Open the Glance panel" }

    /// Quick capture's result, Run or Cancel, or error, in the same words and buttons as the notch.
    private func noticePanel(_ notice: QuickCaptureNotice) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                NotchSun(working: capture.isWorking, hovered: layout.sunHovered)
                Text("Lekon").font(.headline)
                Spacer(minLength: 0)
            }
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 16).padding(.top, headerPadding)
            .frame(height: 40)
            .accessibilityElement(children: .combine)
            .accessibilityAction(named: glanceActionName, toggleGlance)
            NotchCaptureNotice(notice: notice, capture: capture, done: done)
                .padding(.horizontal, 2).padding(.bottom, 2)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("droplet.capture")
    }

    /// Today's counts and list, with the line still working or the result that can still be undone above them.
    private var todayPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                NotchSun(working: capture.isWorking, hovered: layout.sunHovered)
                Text("Today").font(.headline)
                Spacer(minLength: 0)
                Text("\(remaining)").font(Font(TodayNotchView.countFont)).contentTransition(.numericText())
                Text("left").foregroundStyle(.secondary)
                Text("\(model.nextActionCount)").font(Font(TodayNotchView.countFont)).contentTransition(.numericText()).padding(.leading, 4)
                Text("next").foregroundStyle(.secondary)
            }
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 16).padding(.top, headerPadding)
            .frame(height: 40)
            .accessibilityElement(children: .combine)
            // The pointer clicks the sun; assistive tech gets the same action on the header.
            .accessibilityAction(named: glanceActionName, toggleGlance)
            .accessibilityIdentifier("droplet.header")
            if let recalled = capture.hoverNotice {
                NotchCaptureNotice(notice: recalled, capture: capture, done: done)
                    .padding(.top, 10)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 10).padding(.bottom, 6)
                    .accessibilityIdentifier("droplet.recalled")
            }
            TodayTaskList(model: model, maxHeight: TodayDropletLayout.maxListHeight)
                .id(layout.openings)
            Text("⇧⌘L to capture").font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 16).padding(.bottom, 14)
                .accessibilityIdentifier("droplet.hint")
        }
    }
}

private final class TodayDropletHostingView: NSHostingView<TodayDropletView> {
    // The panel never becomes key, so the first click must reach the complete buttons.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class TodayDropletPanel: NSPanel {
    /// Takes a mouse-down (hosting view, top-left origin) before SwiftUI does; true when handled.
    var mouseDown: (CGPoint) -> Bool = { _ in false }
    /// The drag and the release of a press that mouseDown took. They go to this window even when the pointer leaves it.
    var mouseDragged: () -> Void = {}
    var mouseUp: () -> Void = {}
    private var pressing = false
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            if let content = contentView, mouseDown(CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)) { pressing = true; return }
        case .leftMouseDragged where pressing:
            return mouseDragged()
        case .leftMouseUp where pressing:
            pressing = false
            return mouseUp()
        default: break
        }
        super.sendEvent(event)
    }
}

/// The droplet indicator: a non-activating panel on the edge of the notch's display. Hover opens it after a short pause and closes it a moment after the pointer leaves.
@MainActor
final class TodayDropletController {
    private let model: AppModel
    let layout = TodayDropletLayout()
    let capture: QuickCapture
    private var panel: TodayDropletPanel?
    private var timer: Timer?
    private var mouseMonitors: [Any] = []
    private var screenObserver: NSObjectProtocol?
    private var defaultsObserver: NSObjectProtocol?
    private var watches: Set<AnyCancellable> = []
    /// What the panel was last placed for, so unrelated defaults writes don't move it.
    private var placedFor: Placed?
    private struct Placed: Equatable {
        /// The UUID of the display it is on, which keys its saved placement.
        var display: String
        /// The display setting, which may be Automatic.
        var chosen: String
        var placement: DropletPlacement
    }
    private let defaults: UserDefaults
    /// The UUID of the display the droplet shows on.
    private let currentDisplay: () -> String
    /// The placement Settings showed when last looked at, so an edit before the first placement can be told from no edit.
    private var settingsSeen = DropletPlacement()
    /// The press on the bead, or on the open panel's header, from mouse-down to mouse-up.
    private var drag: DropletDrag?
    private var dragScreen: DropletScreen?
    /// The release's move to where the droplet rests.
    private var flight: Task<Void, Never>?
    /// The approved 375 ms; a test stretches it to catch something arriving mid-flight.
    var flightDuration = DropletEasing.openDuration
    /// A press, a drag or a landing is going on, so hover leaves the droplet alone.
    var isPressed: Bool { drag != nil || flight != nil }
    /// The press has become a drag, or the release's flight is under way.
    private var isDragging: Bool { drag?.moved == true || flight != nil }
    private var pending: Task<Void, Never>?
    private var bumpEnd: Task<Void, Never>?
    private var arrivals: DropletArrivals?
    private let presents: Bool
    private var shownWithoutPanel = false
    private let reduceMotion: () -> Bool
    /// Quick capture reports here while the droplet is the chosen indicator.
    var reportsCapture = false {
        didSet {
            guard reportsCapture != oldValue else { return }
            if !reportsCapture { releaseHover() }
            noticeChanged(capture.notice, open: capture.isOpen)
        }
    }
    /// The user's choice: the droplet is the indicator and "Show Today Chip" is on. Quick capture can bring it up besides, until its notice folds and the sun stops.
    private var wantsVisible = false
    /// The droplet told quick capture the pointer is on it, so its notice waits; given back when the droplet hides or stops reporting.
    private var holdsHover = false
    /// Done folded the panel under the pointer: hover waits for the pointer to leave before it opens the list.
    private var holdUntilExit = false
    /// The open panel's hover area when Done folded it. The hold lasts until the pointer leaves all of it, not just the bead, which on a side edge sits under Done.
    private var heldArea: CGRect?
    /// Where the last mouse move left the pointer.
    private var pointerInside = false
    /// The Glance panel the notch's sun opens; the droplet's sun opens the same one. Nil until shared.
    private(set) var glance: GlanceController?
    /// Asked first when the sun is clicked, as on the notch; true means the morning window opened instead of Glance.
    private var opensMorning: () -> Bool = { false }
    /// The press began on the open panel's sun, so a release without a drag opens Glance.
    private var pressOnSun = false

    init(model: AppModel, capture: QuickCapture, presents: Bool = true, defaults: UserDefaults = InstanceScope.current.defaults,
         currentDisplay: @escaping () -> String = { TodayNotchController.indicatorScreen()?.displayUUID ?? "" },
         reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }) {
        self.model = model
        self.capture = capture
        self.presents = presents
        self.defaults = defaults
        self.currentDisplay = currentDisplay
        self.reduceMotion = reduceMotion
        let shown = DropletPlacement.load(defaults)
        layout.edge = shown.edge
        settingsSeen = shown
        // Settings and the menu write the edge, the position and the display; the panel follows whichever did.
        // Watched from the start, so an edit made while the droplet has never shown still goes to its display.
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.defaultsChanged() }
        }
        model.$today.combineLatest(model.$nextActionCount).sink { [weak self] today, next in
            MainActor.assumeIsolated { self?.countsChanged(today: today, nextActions: next) }
        }.store(in: &watches)
        // Published values arrive before the object changes, so read them from the sink, not from capture.
        capture.$notice.combineLatest(capture.$isOpen).sink { [weak self] notice, open in
            MainActor.assumeIsolated { self?.noticeChanged(notice, open: open) }
        }.store(in: &watches)
    }

    var isVisible: Bool { presents ? panel?.isVisible == true : shownWithoutPanel }

    /// Share the notch's Glance panel, so the droplet's sun opens the same one, after the same morning check.
    func share(_ glance: GlanceController, opensMorning: @escaping () -> Bool) {
        self.glance = glance
        self.opensMorning = opensMorning
        glance.onOpenChange { [weak self] open in self?.glanceChanged(open) }
        glance.ownsClicks { [weak self] window in window === self?.panel }
    }

    /// The sun's click, as on the notch: the morning window when it waits, otherwise Glance opens on the droplet's display, or closes.
    func toggleGlance() {
        guard let glance else { return }
        if !glance.isOpen, opensMorning() { return }
        glance.toggle(on: TodayNotchController.indicatorScreen())
    }

    /// Glance shows today's list already, so the list folds when it opens and hover leaves it shut meanwhile. An open quick capture notice stays.
    private func glanceChanged(_ open: Bool) {
        layout.glanceOpen = open
        pending?.cancel(); pending = nil
        if open, layout.expanded, layout.notice == nil { setPanel(false) }
    }

    /// The user's choice. A notice quick capture still needs keeps the droplet up after the choice turns it off.
    func setVisible(_ visible: Bool) {
        wantsVisible = visible
        visible ? show() : showIf(needed: reportsCapture && TodayNotchController.needsIndicator(capture.notice, open: capture.isOpen))
    }

    private func showIf(needed: Bool) {
        if wantsVisible || needed { if !isVisible { show() } } else if isVisible { hide() }
    }

    /// An open result, plan or error opens the panel on it, over the list if that was open; the working line stays in the bead.
    /// Like the notch, a droplet the user keeps off comes up while quick capture needs it.
    private func noticeChanged(_ notice: QuickCaptureNotice?, open: Bool) {
        guard reportsCapture else { return showIf(needed: false) }
        // While the bead is dragged or flying it has no panel to open; it replays the latest notice once it lands.
        if isDragging { return }
        if open, let notice {
            pending?.cancel(); pending = nil
            showIf(needed: true)
            layout.notice = notice
            setPanel(true)
        } else {
            if layout.notice != nil, layout.expanded { setPanel(false) }
            showIf(needed: TodayNotchController.needsIndicator(notice, open: open))
        }
    }

    private func releaseHover() {
        guard holdsHover else { return }
        holdsHover = false
        capture.hover(false, by: self)
    }

    /// The Done button: the notice folds now and does not come back on hover, and so does the list when it was open under a recalled result.
    func done() {
        let openArea = layout.expanded ? layout.hoverArea : nil
        capture.acknowledge()
        pending?.cancel(); pending = nil
        if layout.expanded { setPanel(false) }
        holdUntilExit = pointerInside
        heldArea = pointerInside ? openArea : nil
    }

    func show() {
        guard presents else { shownWithoutPanel = true; return }
        if panel == nil {
            let created = TodayDropletPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            // Above the menu bar, which a top droplet hangs over, like the notch; below Glance, which can open beside it on the right.
            created.level = Self.level
            created.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            created.hidesOnDeactivate = false
            created.isReleasedWhenClosed = false
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = false
            created.acceptsMouseMovedEvents = true
            created.ignoresMouseEvents = true
            created.mouseDown = { [weak self] point in self?.mouseDown(at: point) ?? false }
            created.mouseDragged = { [weak self] in if let self, let point = self.pointerOnScreen() { self.pressMoved(to: point) } }
            created.mouseUp = { [weak self] in if let self, let point = self.pointerOnScreen() { self.pressEnded(at: point) } }
            let view = TodayDropletHostingView(rootView: TodayDropletView(model: model, layout: layout, capture: capture, press: { [weak self] in self?.press() },
                                                                          done: { [weak self] in self?.done() }, toggleGlance: { [weak self] in self?.toggleGlance() }))
            view.sizingOptions = []
            created.contentView = view
            panel = created
            screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.place() }
            }
        }
        place()
        model.refreshToday()
        panel?.orderFrontRegardless()
        installMouseMonitors()
        if timer == nil {
            // Same polling as the notch: catches the MCP helper's writes and the midnight rollover.
            timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.model.refreshToday()
                    // The notch is hidden while the droplet shows, so the droplet keeps an open Glance current.
                    if self?.glance?.isOpen == true { self?.glance?.refresh() }
                }
            }
        }
    }

    /// The panel's window level, the notch's.
    static let level = TodayNotchController.level

    /// Like the notch, a hidden droplet closes the Glance panel its sun opened: no indicator would own it, and nothing would refresh it.
    func hide() {
        shownWithoutPanel = false
        releaseHover()
        glance?.close()
        timer?.invalidate(); timer = nil
        mouseMonitors.forEach(NSEvent.removeMonitor); mouseMonitors = []
        pending?.cancel(); pending = nil
        drag = nil; dragScreen = nil; pressOnSun = false
        flight?.cancel(); flight = nil
        layout.lifted = false
        layout.expanded = false
        layout.snap()
        panel?.orderOut(nil)
    }

    /// Once placed, the panel follows a change of placement or display. Before that, an edit in Settings is saved for the display it will show on,
    /// so the first placement shows it instead of that display's older entry; with no edit, the first placement restores the display's own.
    private func defaultsChanged() {
        let shown = DropletPlacement.load(defaults)
        defer { settingsSeen = shown }
        if let placed = placedFor {
            if placed.placement != shown || placed.chosen != TodayNotchController.chosenDisplay { place() }
        } else if shown != settingsSeen {
            shown.save(defaults, display: currentDisplay())
        }
    }

    /// Put the panel on its edge of the notch's display, at the position saved for that display.
    private func place() {
        guard !isPressed else { return }
        let screen = TodayNotchController.indicatorScreen()
        let display = currentDisplay()
        let placement = DropletPlacement.resolve(defaults, display: display, previous: placedFor.map { ($0.display, $0.placement) })
        placedFor = Placed(display: display, chosen: TodayNotchController.chosenDisplay, placement: placement)
        if layout.edge != placement.edge {
            pending?.cancel(); pending = nil
            // An open notice moves to the new edge still open, so Run or Cancel stays in reach; the list folds.
            layout.expanded = layout.expanded && layout.notice != nil
            layout.edge = placement.edge
            heldArea = nil
            layout.snap()
        }
        guard let panel, let screen else { return }
        let metrics = Self.metrics(screen)
        let center = metrics.restingCenter(position: placement.position, edge: placement.edge)
        panel.setFrame(TodayDropletLayout.panelFrame(edge: placement.edge, center: center, screen: screen.frame), display: true)
        glance?.reanchor(on: ScreenGeometry(screen))
        // The panel moved under a pointer that may not: read where the pointer is now, so a hold from the old place does not stay.
        if !mouseMonitors.isEmpty { mouseMoved() }
    }

    /// The droplet's display as the placement rules see it: its size, the menu bar, and the camera notch if it has one.
    static func metrics(_ screen: NSScreen) -> DropletScreen {
        let frame = screen.frame
        var notch: ClosedRange<CGFloat>?
        if screen.safeAreaInsets.top > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            notch = left.width...(frame.width - right.width)
        }
        return DropletScreen(id: screen.displayUUID ?? "", size: frame.size, menuBar: max(screen.safeAreaInsets.top, frame.maxY - screen.visibleFrame.maxY), notch: notch)
    }

    /// The pointer on the droplet's display, top-left origin.
    private func pointerOnScreen() -> CGPoint? {
        guard let frame = TodayNotchController.indicatorScreen()?.frame else { return nil }
        let mouse = NSEvent.mouseLocation
        return CGPoint(x: mouse.x - frame.minX, y: frame.maxY - mouse.y)
    }

    /// A press on the closed bead, or on the open panel's header, may become a drag. A click on the bead still opens it, and one on the sun opens Glance, on release.
    /// The list's buttons and an open quick capture notice keep their clicks; the notice's header does not drag, so its sun opens Glance at once.
    private func mouseDown(at point: CGPoint) -> Bool {
        if flight != nil { return true }
        let onSun = layout.sunContains(point)
        let noticeOpen = reportsCapture && capture.isOpen
        if onSun, noticeOpen { toggleGlance(); return true }
        let onBead = !layout.expanded && layout.shapeContains(point)
        let onHeader = layout.headerContains(point) && !noticeOpen
        guard onBead || onHeader, let screen = TodayNotchController.indicatorScreen(), let pointer = pointerOnScreen() else { return false }
        pressBegan(at: pointer, screen: Self.metrics(screen), onSun: onSun)
        return true
    }

    /// The press begins, at a point on the droplet's display (top-left origin), on the open panel's sun or not. Hover waits until it ends.
    func pressBegan(at point: CGPoint, screen: DropletScreen, onSun: Bool = false) {
        pressOnSun = onSun
        pending?.cancel(); pending = nil
        // Done's held area belongs to the panel where Done was pressed; after a drag the drop's own hold, on the bead, decides.
        heldArea = nil
        let center = screen.restingCenter(position: DropletPlacement.load(defaults).position, edge: layout.edge)
        drag = DropletDrag(edge: layout.edge, center: center, start: point, screen: screen)
        dragScreen = screen
    }

    /// Past a few points the press is a drag: the open panel folds, and the bead slides along its edge or, further in, follows the pointer.
    func pressMoved(to point: CGPoint) {
        guard var press = drag, let screen = dragScreen else { return }
        let started = !press.moved
        guard press.move(to: point, screen: screen) else { return }
        drag = press
        if started, layout.expanded { setPanel(false) }
        if layout.lifted != press.detached { layout.lifted = press.detached }
        guard let panel, let frame = TodayNotchController.indicatorScreen()?.frame else { return }
        panel.setFrame(Self.dragFrame(press, pointer: point, screen: screen, frame: frame), display: true)
    }

    /// Where the panel is while dragged: on its edge at the slide position, or a lifted bead under the pointer.
    private static func dragFrame(_ press: DropletDrag, pointer: CGPoint, screen: DropletScreen, frame: CGRect) -> CGRect {
        guard press.detached else { return TodayDropletLayout.panelFrame(edge: press.edge, center: press.slide(for: pointer, screen: screen), screen: frame) }
        let bead = press.bead(for: pointer)
        return TodayDropletLayout.panelFrame(edge: press.edge, center: screen.along(bead, edge: press.edge),
                                             inset: screen.depth(bead, edge: press.edge) - TodayDropletLayout.liftedDepth, screen: frame)
    }

    /// A release without a drag is a click: on the sun it opens Glance, and while Glance is open any click closes it, as on the notch; otherwise it opens the closed bead. After a drag the droplet goes to where it rests, saved for this display,
    /// on the approved curve, and hover waits for the pointer to leave before it opens the list.
    func pressEnded(at point: CGPoint) {
        // The release is a move too: past the threshold it is a drag, past the lift line the bead has left its edge.
        pressMoved(to: point)
        guard let press = drag, let screen = dragScreen else { return }
        let onSun = pressOnSun
        drag = nil; dragScreen = nil; pressOnSun = false
        guard press.moved else {
            if onSun || layout.glanceOpen { toggleGlance() } else if !layout.expanded { setExpanded(true) }
            return
        }
        let (placement, center) = press.drop(at: point, screen: screen)
        placedFor = Placed(display: screen.id, chosen: TodayNotchController.chosenDisplay, placement: placement)
        placement.save(defaults, display: screen.id)
        holdUntilExit = true
        guard !reduceMotion() else { return land(placement) }
        // The panel's path, when there is a panel; the flight's timing holds either way, so a notice waits for the landing.
        var path: (from: CGRect, to: CGRect)?
        if let panel, let frame = TodayNotchController.indicatorScreen()?.frame {
            if press.detached {
                // The lifted bead keeps its place on the screen while the panel turns to the new edge, then flies in until its round end sits where the hanging bead's does.
                let bead = press.bead(for: point)
                layout.edge = placement.edge
                layout.snap()
                path = (TodayDropletLayout.panelFrame(edge: placement.edge, center: screen.along(bead, edge: placement.edge),
                                                      inset: screen.depth(bead, edge: placement.edge) - TodayDropletLayout.liftedDepth, screen: frame),
                        TodayDropletLayout.panelFrame(edge: placement.edge, center: center, inset: DropletDrag.beadDepth - TodayDropletLayout.liftedDepth, screen: frame))
            } else {
                path = (panel.frame, TodayDropletLayout.panelFrame(edge: placement.edge, center: center, screen: frame))
            }
            if let path { panel.setFrame(path.from, display: true) }
        }
        let start = Date()
        flight = Task { [weak self] in
            while !Task.isCancelled {
                let t = Date().timeIntervalSince(start) / (self?.flightDuration ?? DropletEasing.openDuration)
                guard t < 1 else { break }
                if let path, let panel = self?.panel {
                    let e = CGFloat(DropletEasing.ease(t))
                    panel.setFrameOrigin(CGPoint(x: path.from.minX + (path.to.minX - path.from.minX) * e, y: path.from.minY + (path.to.minY - path.from.minY) * e))
                }
                try? await Task.sleep(for: .milliseconds(8))
            }
            guard let self, !Task.isCancelled else { return }
            self.flight = nil
            self.land(placement)
        }
    }

    /// The droplet hangs from its edge again, where it was saved.
    private func land(_ placement: DropletPlacement) {
        layout.lifted = false
        if layout.edge != placement.edge { layout.edge = placement.edge; layout.snap(); heldArea = nil }
        place()
        // A result, plan or error that came during the drag, or one the drag folded, opens now; one that went meanwhile stays shut.
        noticeChanged(capture.notice, open: capture.isOpen)
    }

    /// The default accessibility action, the same as a click. On an open notice it is Done; a plan waiting for Run stays.
    func press() {
        // While Glance is open the press closes it instead of opening the list beside it, as on the notch.
        if layout.glanceOpen { return toggleGlance() }
        guard layout.expanded, layout.notice != nil, capture.isOpen else { return setExpanded(!layout.expanded) }
        if case .confirming = capture.notice { return }
        done()
    }

    /// Open on Today's list, or close. An open quick capture notice keeps the list shut, as in the notch.
    func setExpanded(_ open: Bool) {
        pending?.cancel(); pending = nil
        if open, reportsCapture, capture.isOpen { return }
        // Glance shows today's list already; the list stays shut while it is open, as on the notch.
        if open, layout.glanceOpen { return }
        if open { layout.notice = nil }
        setPanel(open)
    }

    private func setPanel(_ open: Bool) {
        guard layout.expanded != open else { return }
        if open { model.refreshToday(); layout.openings += 1 }
        layout.reduceMotion = reduceMotion()
        layout.setExpanded(open)
    }

    /// Open after the pointer rests on the bead for a moment, close a little after it leaves. Apart from the panel so tests can move a pointer.
    /// An open notice waits while the pointer is on it, as in the notch, and the list does not open over it.
    /// `held` is whether the pointer is still where the panel was when Done folded it; without that area, the hold ends when the pointer leaves the droplet.
    func pointerMoved(inside: Bool, held: Bool? = nil) {
        pointerInside = inside
        if isPressed { pending?.cancel(); pending = nil; return }
        if reportsCapture { capture.hover(inside, by: self); holdsHover = inside }
        if holdUntilExit {
            if held ?? inside { pending?.cancel(); pending = nil; return }
            holdUntilExit = false; heldArea = nil
        }
        if reportsCapture, capture.isOpen { pending?.cancel(); pending = nil; return }
        if layout.glanceOpen { pending?.cancel(); pending = nil; return }
        let showingList = layout.expanded && layout.notice == nil
        if inside == showingList { pending?.cancel(); pending = nil; return }
        guard pending == nil else { return }
        let delay = inside ? DropletEasing.hoverOpenDelay : DropletEasing.hoverCloseDelay
        pending = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            self.setExpanded(inside)
        }
    }

    /// The bead grows a little and settles back, once. Reduce Motion skips it.
    func bump() {
        guard !reduceMotion() else { return }
        layout.bumpedAt = Date()
        bumpEnd?.cancel()
        // Let the timeline pause once the bump is over.
        bumpEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(DropletEasing.bumpDuration + 0.05))
            guard let self, !Task.isCancelled else { return }
            self.layout.bumpedAt = nil
        }
    }

    private func countsChanged(today: TodaySnapshot?, nextActions: Int) {
        guard let today else { return }
        let now = DropletArrivals(day: today.day, today: Set((today.must + today.committed).map(\.id)), nextActions: nextActions)
        if now.hasNew(since: arrivals) { bump() }
        arrivals = now
    }

    // The panel is mostly transparent; outside the shape it ignores the mouse so clicks reach what's behind it.
    private func installMouseMonitors() {
        guard mouseMonitors.isEmpty else { return }
        let update: (NSEvent) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.mouseMoved() } }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: update) { mouseMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: { update($0); return $0 }) { mouseMonitors.append(local) }
        mouseMoved()
    }

    private func mouseMoved() {
        guard let panel, let content = panel.contentView else { return }
        let mouse = panel.convertPoint(fromScreen: NSEvent.mouseLocation)
        let point = CGPoint(x: mouse.x, y: content.bounds.height - mouse.y)
        // A press keeps the mouse; hover and pass-through wait until it ends.
        if !isPressed {
            let onShape = layout.shapeContains(point)
            if panel.ignoresMouseEvents == onShape { panel.ignoresMouseEvents = !onShape }
        }
        let onSun = !layout.glanceOpen && layout.sunContains(point)
        if layout.sunHovered != onSun { layout.sunHovered = onSun }
        pointerMoved(at: point)
    }

    /// The pointer at a point in the panel (top-left origin). Apart from the mouse so tests can move a pointer over the real geometry.
    func pointerMoved(at point: CGPoint) {
        pointerMoved(inside: layout.hoverContains(point), held: heldArea.map { $0.contains(point) })
    }
}

/// The three Today indicators. One shows at a time, chosen in the File menu or Settings; "Show Today Chip" hides whichever it is.
@MainActor
final class TodayIndicators {
    static let showKey = "showTodayChip"
    let chip: TodayChipController
    let notch: TodayNotchController
    let droplet: TodayDropletController
    private var applied: (Bool, TodayIndicatorStyle)?
    private var observer: NSObjectProtocol?

    init(chip: TodayChipController, notch: TodayNotchController, droplet: TodayDropletController) {
        self.chip = chip; self.notch = notch; self.droplet = droplet
        // One Glance panel: the droplet's sun opens the one the notch's sun does.
        droplet.share(notch.glance, opensMorning: { [weak notch] in notch?.opensMorning?() ?? false })
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: InstanceScope.current.defaults, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.apply() }
        }
    }

    /// Only a change of the setting reaches the controllers: re-hiding the notch would drop a quick capture notice it is showing.
    func apply() {
        let defaults = InstanceScope.current.defaults
        let show = defaults.object(forKey: Self.showKey) as? Bool ?? true
        let style = TodayIndicatorStyle.load(defaults)
        if let applied, applied == (show, style) { return }
        applied = (show, style)
        Self.route(style, notch: notch, droplet: droplet)
        chip.setVisible(show && style == .floating)
        notch.setVisible(show && style == .notch)
        droplet.setVisible(show && style == .droplet)
    }

    /// Quick capture reports in the chosen indicator, even while "Show Today Chip" hides it: the notch or the droplet.
    /// The floating chip has no room for it, so with the chip nothing comes up.
    static func route(_ style: TodayIndicatorStyle, notch: TodayNotchController, droplet: TodayDropletController) {
        // The departing indicator lets go first, so it never takes back what the incoming one has just taken, such as the pointer's hold.
        if style != .notch { notch.reportsCapture = false }
        if style != .droplet { droplet.reportsCapture = false }
        // The droplet keeps the working line in its bead; the notch opens on it for a few seconds. Set before the droplet reports, so it never opens on it.
        droplet.capture.opensWorkingLine = style != .droplet
        notch.reportsCapture = style == .notch
        droplet.reportsCapture = style == .droplet
    }
}

/// The droplet's edge and position, in Settings.
struct DropletPlacementPicker: View {
    @AppStorage(DropletPlacement.edgeKey, store: InstanceScope.current.defaults) private var edge = DropletEdge.top.rawValue
    @AppStorage(DropletPlacement.positionKey, store: InstanceScope.current.defaults) private var position = DropletPlacement.defaultPosition

    var body: some View {
        Picker("Edge", selection: $edge) {
            ForEach(DropletEdge.allCases) { Text($0.label).tag($0.rawValue) }
        }
        .accessibilityIdentifier("display.droplet.edge")
        LabeledContent(edge == DropletEdge.top.rawValue ? "Position from left" : "Position from top") {
            Slider(value: Binding(get: { position }, set: { position = DropletPlacement.clampPosition($0) }), in: 0...1)
                .accessibilityIdentifier("display.droplet.position")
        }
    }
}
