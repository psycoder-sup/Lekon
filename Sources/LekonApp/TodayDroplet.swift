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

    func path(in rect: CGRect) -> Path {
        let along = DropletFrame.alongAcross(rect.size, edge: edge).along
        var transform = DropletFrame.transform(edge: edge, in: rect.size).concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY))
        let local = outline.swelling(by: swell).path(center: along / 2)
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

    static let contentWidth: CGFloat = 300
    static let maxContentHeight: CGFloat = 420
    static let maxListHeight: CGFloat = 300
    /// Room around the expanded droplet inside the panel for the overshoot and the bump.
    static let margin: CGFloat = 24

    /// The panel never resizes, so window resizing can't fight the animation.
    static func panelSize(edge: DropletEdge) -> CGSize {
        let along = contentWidthAlong(edge: edge, height: maxContentHeight) + 2 * DropletOutline.fillet + 2 * margin
        let across = (edge == .top ? maxContentHeight : contentWidth) + margin
        return edge == .top ? CGSize(width: along, height: across) : CGSize(width: across, height: along)
    }

    /// Along the edge, the content is its width on the top edge and its height on a side edge.
    static func contentWidthAlong(edge: DropletEdge, height: CGFloat) -> CGFloat { edge == .top ? contentWidth : height }

    static func outline(expanded: Bool, edge: DropletEdge, contentHeight: CGFloat) -> DropletOutline {
        guard expanded else { return .collapsed }
        let height = min(maxContentHeight, max(DropletOutline.collapsed.depth, contentHeight))
        return edge == .top ? .expanded(along: contentWidth, across: height) : .expanded(along: height, across: contentWidth)
    }

    /// The widest the droplet gets along the edge from its middle, fillets included, for placing it on the screen.
    static func halfReach(edge: DropletEdge) -> CGFloat { contentWidthAlong(edge: edge, height: maxContentHeight) / 2 + DropletOutline.fillet }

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
        return DropletShape(outline: outline, edge: edge).path(in: CGRect(origin: .zero, size: size)).contains(probe)
    }

    /// Hover reaches a little past the small bead, and past the open panel's edges, so a pointer near it counts.
    func hoverContains(_ point: CGPoint) -> Bool {
        Self.hoverRect(outline: outline, expanded: expanded, edge: edge, panel: panelSize).contains(point)
    }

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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var remaining: Int { model.today?.remaining ?? 0 }

    /// Today's remaining count in the bead; three digits would not fit inside it.
    static func beadCount(_ remaining: Int) -> String { remaining > 99 ? "99+" : "\(remaining)" }

    private var lively: Bool {
        if layout.tween.isRunning(at: Date()) { return true }
        guard !reduceMotion, !layout.expanded else { return false }
        if capture.isWorking { return true }
        if let bumped = layout.bumpedAt { return Date().timeIntervalSince(bumped) < DropletEasing.bumpDuration }
        return false
    }

    private func swell(at date: Date) -> CGFloat {
        guard !reduceMotion, !layout.expanded else { return 0 }
        var amount = capture.isWorking ? DropletEasing.pulse(at: date.timeIntervalSinceReferenceDate) : 0
        if let bumped = layout.bumpedAt { amount += DropletEasing.bump(at: date.timeIntervalSince(bumped)) }
        return CGFloat(amount)
    }

    var body: some View {
        let size = layout.panelSize, edge = layout.edge
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !lively)) { context in
            let shape = DropletShape(outline: layout.presented(at: context.date), edge: edge, swell: swell(at: context.date))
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

    /// Today's count, centred in the round part of the bead, and only while it is one.
    private func bead(size: CGSize) -> some View {
        let along = DropletFrame.alongAcross(size, edge: layout.edge).along
        let collapsed = DropletOutline.collapsed
        let center = DropletFrame.point(a: along / 2, d: max(collapsed.depth - DropletOutline.radius * 0.95, collapsed.depth / 2), edge: layout.edge, in: size)
        let count = Self.beadCount(remaining)
        return Text(count)
            .font(count.count > 2 ? .system(size: 9, weight: .semibold, design: .rounded) : Self.countFont)
            .foregroundStyle(Self.ivory)
            .contentTransition(.numericText())
            .fixedSize()
            .position(center)
            .opacity(layout.expanded ? 0 : 1)
            .animation(.easeOut(duration: layout.expanded ? 0.08 : 0.18).delay(layout.expanded ? 0 : DropletEasing.closeDuration * 0.6), value: layout.expanded)
            .accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, press)
            .accessibilityLabel("Today, \(remaining) remaining, \(model.nextActionCount) next actions" + (capture.isWorking ? ", Lekon is working on a capture" : ""))
            .accessibilityHint(layout.expanded ? "Collapse" : "Expand")
            .accessibilityIdentifier("droplet.bead")
    }

    /// The expanded panel: the same counts and list the notch shows, and how to capture. Laid out at its full size all along so its height is known before it opens.
    private func content(size: CGSize) -> some View {
        let along = DropletFrame.alongAcross(size, edge: layout.edge).along
        let width = TodayDropletLayout.contentWidth
        let height = min(TodayDropletLayout.maxContentHeight, layout.contentHeight)
        let origin: CGPoint = switch layout.edge {
        case .top: CGPoint(x: along / 2 - width / 2, y: 0)
        case .left: CGPoint(x: 0, y: along / 2 - height / 2)
        case .right: CGPoint(x: size.width - width, y: along / 2 - height / 2)
        }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                NotchSun(working: capture.isWorking)
                Text("Today").font(.headline)
                Spacer(minLength: 0)
                Text("\(remaining)").font(Font(TodayNotchView.countFont)).contentTransition(.numericText())
                Text("left").foregroundStyle(.secondary)
                Text("\(model.nextActionCount)").font(Font(TodayNotchView.countFont)).contentTransition(.numericText()).padding(.leading, 4)
                Text("next").foregroundStyle(.secondary)
            }
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 16).padding(.top, layout.edge == .top ? 6 : 0)
            .frame(height: 40)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("droplet.header")
            TodayTaskList(model: model, maxHeight: TodayDropletLayout.maxListHeight)
                .id(layout.openings)
            Text("⇧⌘L to capture").font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 16).padding(.bottom, 14)
                .accessibilityIdentifier("droplet.hint")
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
}

private final class TodayDropletHostingView: NSHostingView<TodayDropletView> {
    // The panel never becomes key, so the first click must reach the complete buttons.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class TodayDropletPanel: NSPanel {
    /// Takes a mouse-down (hosting view, top-left origin) before SwiftUI does; true when handled.
    var mouseDown: (CGPoint) -> Bool = { _ in false }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, let content = contentView,
           mouseDown(CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)) { return }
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
    /// The placement and display the panel was last placed for, so unrelated defaults writes don't move it.
    private var placedFor: (DropletPlacement, String)?
    private var pending: Task<Void, Never>?
    private var bumpEnd: Task<Void, Never>?
    private var arrivals: DropletArrivals?
    private let presents: Bool
    private var shownWithoutPanel = false
    private let reduceMotion: () -> Bool

    init(model: AppModel, capture: QuickCapture, presents: Bool = true, reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }) {
        self.model = model
        self.capture = capture
        self.presents = presents
        self.reduceMotion = reduceMotion
        layout.edge = DropletPlacement.load(InstanceScope.current.defaults).edge
        model.$today.combineLatest(model.$nextActionCount).sink { [weak self] today, next in
            MainActor.assumeIsolated { self?.countsChanged(today: today, nextActions: next) }
        }.store(in: &watches)
        capture.$notice.sink { [weak self] notice in
            MainActor.assumeIsolated { if case .done(let result) = notice, !result.undone { self?.bump() } }
        }.store(in: &watches)
    }

    var isVisible: Bool { presents ? panel?.isVisible == true : shownWithoutPanel }

    func setVisible(_ visible: Bool) { visible ? show() : hide() }

    func show() {
        guard presents else { shownWithoutPanel = true; return }
        if panel == nil {
            let created = TodayDropletPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            // Above the menu bar, which a top droplet hangs over, like the notch.
            created.level = .init(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
            created.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            created.hidesOnDeactivate = false
            created.isReleasedWhenClosed = false
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = false
            created.acceptsMouseMovedEvents = true
            created.ignoresMouseEvents = true
            created.mouseDown = { [weak self] point in self?.mouseDown(at: point) ?? false }
            let view = TodayDropletHostingView(rootView: TodayDropletView(model: model, layout: layout, capture: capture, press: { [weak self] in self?.press() }))
            view.sizingOptions = []
            created.contentView = view
            panel = created
            screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.place() }
            }
            // Settings and the menu write the edge, the position and the display; the panel follows whichever did.
            defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: InstanceScope.current.defaults, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let placed = self.placedFor else { return }
                    if placed.0 != DropletPlacement.load(InstanceScope.current.defaults) || placed.1 != TodayNotchController.chosenDisplay { self.place() }
                }
            }
        }
        place()
        model.refreshToday()
        panel?.orderFrontRegardless()
        installMouseMonitors()
        if timer == nil {
            // Same polling as the notch: catches the MCP helper's writes and the midnight rollover.
            timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.refreshToday() }
            }
        }
    }

    func hide() {
        shownWithoutPanel = false
        timer?.invalidate(); timer = nil
        mouseMonitors.forEach(NSEvent.removeMonitor); mouseMonitors = []
        pending?.cancel(); pending = nil
        layout.expanded = false
        layout.snap()
        panel?.orderOut(nil)
    }

    /// Put the panel on its edge of the notch's display, at the saved position.
    private func place() {
        let placement = DropletPlacement.load(InstanceScope.current.defaults)
        placedFor = (placement, TodayNotchController.chosenDisplay)
        if layout.edge != placement.edge {
            pending?.cancel(); pending = nil
            layout.expanded = false
            layout.edge = placement.edge
            layout.snap()
        }
        guard let panel, let screen = TodayNotchController.indicatorScreen() else { return }
        let frame = screen.frame
        let menuBar = max(screen.safeAreaInsets.top, frame.maxY - screen.visibleFrame.maxY)
        var notch: ClosedRange<CGFloat>?
        if screen.safeAreaInsets.top > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            notch = left.width...(frame.width - right.width)
        }
        let edge = placement.edge
        let center = DropletScreenPlacement.center(position: placement.position, edge: edge, edgeLength: edge == .top ? frame.width : frame.height,
                                                   halfReach: TodayDropletLayout.halfReach(edge: edge), menuBar: menuBar, notch: notch)
        let size = TodayDropletLayout.panelSize(edge: edge)
        let origin: CGPoint = switch edge {
        case .top: CGPoint(x: frame.minX + center - size.width / 2, y: frame.maxY - size.height)
        case .left: CGPoint(x: frame.minX, y: frame.maxY - center - size.height / 2)
        case .right: CGPoint(x: frame.maxX - size.width, y: frame.maxY - center - size.height / 2)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    /// A click on the closed bead opens it at once; on the open panel the list's buttons take it.
    private func mouseDown(at point: CGPoint) -> Bool {
        guard !layout.expanded, layout.shapeContains(point) else { return false }
        setExpanded(true)
        return true
    }

    /// The default accessibility action, the same as a click.
    func press() { setExpanded(!layout.expanded) }

    func setExpanded(_ open: Bool) {
        pending?.cancel(); pending = nil
        guard layout.expanded != open else { return }
        if open { model.refreshToday(); layout.openings += 1 }
        layout.reduceMotion = reduceMotion()
        layout.setExpanded(open)
    }

    /// Open after the pointer rests on the bead for a moment, close a little after it leaves. Apart from the panel so tests can move a pointer.
    func pointerMoved(inside: Bool) {
        if inside == layout.expanded { pending?.cancel(); pending = nil; return }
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
        let onShape = layout.shapeContains(point)
        if panel.ignoresMouseEvents == onShape { panel.ignoresMouseEvents = !onShape }
        pointerMoved(inside: layout.hoverContains(point))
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
        chip.setVisible(show && style == .floating)
        notch.setVisible(show && style == .notch)
        droplet.setVisible(show && style == .droplet)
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
