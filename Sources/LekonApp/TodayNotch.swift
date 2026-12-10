import SwiftUI
import AppKit
import Combine
import LekonCore

/// Shared between the panel and the SwiftUI view, like TodayChipLayout.
@MainActor final class TodayNotchLayout: ObservableObject {
    @Published var expanded = false
    /// The hardware notch, or a stand-in on screens without one.
    @Published var notch = CGSize(width: 180, height: 32)
    /// The Glance panel is open: the notch stays collapsed so the two never show the same list.
    @Published var glanceOpen = false
    @Published var sunHovered = false
    /// Read on expand and on the poll while expanded; the collapsed notch never shows projects.
    @Published var projects = NotchProjects()
    /// The black shape's frame in the hosting view, top-left origin. Drives hover and hit testing.
    var shapeFrame: CGRect = .zero
    /// The sun icon's frame, same coordinates. A click there opens the Glance panel.
    var sunFrame: CGRect = .zero

    /// The sun with some slack around it, clipped to the shape, so the click target isn't a 17 pt square.
    func sunContains(_ point: CGPoint) -> Bool {
        shapeContains(point) && sunFrame.insetBy(dx: -8, dy: -8).contains(point)
    }

    var topRadius: CGFloat { expanded ? 14 : 6 }
    var bottomRadius: CGFloat { expanded ? 24 : 10 }

    /// Whether a point (hosting view, top-left origin) is on the black shape, not just its frame, so the
    /// transparent flares and corners pass the mouse through to the menu bar.
    func shapeContains(_ point: CGPoint) -> Bool {
        guard shapeFrame.contains(point) else { return false }
        // The pointer can rest on the shape's top edge, which the path's fill rule leaves outside.
        let probe = CGPoint(x: point.x, y: max(point.y, shapeFrame.minY + 0.5))
        return NotchShape(topRadius: topRadius, bottomRadius: bottomRadius).path(in: shapeFrame).contains(probe)
    }
}

/// The notch outline: concave flares where it meets the top edge, rounded bottom corners.
struct NotchShape: Shape {
    var topRadius: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topRadius, bottomRadius) }
        set { topRadius = newValue.first; bottomRadius = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.minX + topRadius, y: rect.minY + topRadius), control: CGPoint(x: rect.minX + topRadius, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + topRadius, y: rect.maxY - bottomRadius))
        path.addQuadCurve(to: CGPoint(x: rect.minX + topRadius + bottomRadius, y: rect.maxY), control: CGPoint(x: rect.minX + topRadius, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - topRadius - bottomRadius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - topRadius, y: rect.maxY - bottomRadius), control: CGPoint(x: rect.maxX - topRadius, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - topRadius, y: rect.minY + topRadius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: rect.maxX - topRadius, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

struct TodayNotchView: View {
    /// Least room on each side of the hardware notch for the icon and the counts.
    static let minimumWing: CGFloat = 34
    static let collapsedPadding: CGFloat = 8
    /// Clear space between the hardware notch and the counts.
    static let notchGap: CGFloat = 6
    static let countFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
    static let expandedWidth: CGFloat = 420
    static let maxListHeight: CGFloat = 320
    static let animation = Animation.spring(response: 0.38, dampingFraction: 0.8)
    /// The tallest quick capture notice that can sit above the list: a recalled result's two summary lines and two note lines.
    static let recalledNoticeHeight: CGFloat = 96
    /// The panel never resizes, so window resizing can't fight the expand animation. It has room for a recalled result above a full list.
    static func panelSize(notch: CGSize) -> CGSize { CGSize(width: expandedWidth + 60, height: notch.height + recalledNoticeHeight + NotchProjectSwitcher.height + maxListHeight + 20) }

    @ObservedObject var model: AppModel
    @ObservedObject var layout: TodayNotchLayout
    /// Quick capture reports here: Suggestions at work, a plan waiting for Run, and the result with Undo.
    @ObservedObject var capture: QuickCapture
    /// The notch's default press: closes Glance when it's open, otherwise expands or collapses the list.
    var press: () -> Void
    var toggleGlance: () -> Void
    var refreshProjects: () -> Void = {}
    /// The Done button: folds the notch now.
    var done: () -> Void = {}
    /// A per-Mac view preference, like the notch's display, so it lives in defaults rather than the shared database.
    @AppStorage(NotchFocus.key, store: InstanceScope.current.defaults) private var focusID = ""

    /// Today's remaining tasks over all next actions, numbers only: the list itself would not fit beside the notch.
    static func counts(remaining: Int, nextActions: Int) -> String { "\(remaining)/\(nextActions)" }

    /// Both wings grow together with the counts, so the shape stays centred on the hardware notch and
    /// the counts never slide behind it.
    static func wing(for counts: String) -> CGFloat {
        max(minimumWing, ceil((counts as NSString).size(withAttributes: [.font: countFont]).width) + collapsedPadding + notchGap)
    }

    private var remaining: Int { model.today?.remaining ?? 0 }
    private var counts: String { Self.counts(remaining: remaining, nextActions: model.nextActionCount) }
    private var focus: NotchFocus { NotchFocus(layout.projects, today: model.today, focus: focusID) }
    private var topRadius: CGFloat { layout.topRadius }
    private var bottomRadius: CGFloat { layout.bottomRadius }

    var body: some View {
        let shape = NotchShape(topRadius: topRadius, bottomRadius: bottomRadius)
        VStack(spacing: 0) {
            header
            // Open on its own for a few seconds, or again under the pointer above the list while a result can still be undone.
            if let notice = capture.isOpen ? capture.notice : layout.expanded ? capture.hoverNotice : nil {
                NotchCaptureNotice(notice: notice, capture: capture, done: done)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
            if layout.expanded {
                let focus = focus
                Group {
                    if !layout.projects.projects.isEmpty { NotchProjectSwitcher(focus: focus, selection: $focusID) }
                    TodayTaskList(model: model, maxHeight: Self.maxListHeight, focus: focus, completed: refreshProjects)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
        }
        .frame(width: layout.expanded || capture.isOpen ? Self.expandedWidth : layout.notch.width + Self.wing(for: counts) * 2)
        .animation(Self.animation, value: capture.notice)
        .animation(Self.animation, value: capture.isOpen)
        // The flares sit outside the content, so the content stays between the straight sides.
        .padding(.horizontal, topRadius)
        .background(Color.black, in: shape)
        .clipShape(shape)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { layout.shapeFrame = $0 }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }

    // The middle of the header sits behind the hardware notch, so content stays at the two ends.
    private var header: some View {
        HStack(spacing: 8) {
            NotchSun(working: capture.isWorking, hovered: layout.sunHovered)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { layout.sunFrame = $0 }
            if layout.expanded { Text("Today").font(.headline).transition(.opacity) } else if capture.isOpen { Text("Lekon").font(.headline).transition(.opacity) }
            Spacer(minLength: 0)
            if layout.expanded {
                Text("\(focus.project == nil ? remaining : focus.remaining)").font(Font(Self.countFont)).contentTransition(.numericText())
                Text("left").foregroundStyle(.secondary).transition(.opacity)
            } else {
                Text(counts).font(Font(Self.countFont)).contentTransition(.numericText()).fixedSize()
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .padding(.horizontal, layout.expanded ? 14 : Self.collapsedPadding)
        .frame(height: layout.notch.height)
        .accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton)
        // Hover drives the mouse; assistive tech needs its own route to the same action.
        .accessibilityAction(.default, press)
        .accessibilityAction(named: layout.glanceOpen ? "Close the Glance panel" : "Open the Glance panel", toggleGlance)
        // A folded result comes back for the pointer on hover; assistive tech gets its Undo here.
        .accessibilityActions { if capture.recallable != nil { Button("Undo the last capture") { capture.undo() } } }
        .accessibilityLabel("Today, \(remaining) remaining, \(model.nextActionCount) next actions" + (capture.isWorking ? ", Lekon is working on a capture" : "")).accessibilityHint(layout.expanded ? "Collapse" : "Expand")
    }
}

/// The notch's sun. It turns slowly while Suggestions work on a quick capture or a plan waits for Run; with Reduce Motion it pulses in place instead.
struct NotchSun: View {
    enum Motion: Equatable { case still, spin, pulse }
    /// One turn, in seconds: slow enough to read as busy, not alarming.
    static let period: Double = 4

    static func motion(working: Bool, reduceMotion: Bool) -> Motion {
        guard working else { return .still }
        return reduceMotion ? .pulse : .spin
    }

    /// The angle at a moment of the turn, so a frame can be drawn for any time.
    static func angle(at date: Date) -> Double {
        date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period * 360
    }

    let working: Bool
    var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let motion = Self.motion(working: working, reduceMotion: reduceMotion)
        Group {
            if motion == .spin {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                    sun.rotationEffect(.degrees(Self.angle(at: context.date)))
                }
            } else if motion == .pulse {
                sun.symbolEffect(.pulse, options: .repeating)
            } else {
                sun.rotationEffect(.degrees(hovered ? 30 : 0))
            }
        }
        .animation(.easeInOut(duration: 0.3), value: hovered)
    }

    private var sun: some View { Image(systemName: "sun.max.fill").foregroundStyle(.orange) }
}

/// Quick capture's report under the notch header. The notch is always dark, so it draws in white and the prototype's terracotta.
struct NotchCaptureNotice: View {
    let notice: QuickCaptureNotice
    @ObservedObject var capture: QuickCapture
    var done: () -> Void = {}
    static let shownLines = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch notice {
            case .working(let text):
                HStack(spacing: 8) {
                    Image(systemName: "sparkles").foregroundStyle(.orange).symbolEffect(.pulse, options: .repeating)
                    Text("Working on “\(text)”").lineLimit(1).truncationMode(.middle)
                }
                .accessibilityElement(children: .combine).accessibilityIdentifier("notch.capture.working")
            case .confirming(_, let lines):
                Text("Run this?").font(.headline)
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(lines.prefix(Self.shownLines).enumerated()), id: \.offset) { _, line in Text("· \(line)").lineLimit(1).truncationMode(.middle) }
                    if lines.count > Self.shownLines { Text("and \(lines.count - Self.shownLines) more").foregroundStyle(.secondary) }
                }
                .accessibilityElement(children: .combine).accessibilityIdentifier("notch.capture.plan")
                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel") { capture.cancel() }.buttonStyle(NotchButtonStyle()).accessibilityIdentifier("notch.capture.cancel")
                    Button("Run") { capture.confirm() }.buttonStyle(NotchButtonStyle(prominent: true)).accessibilityIdentifier("notch.capture.run")
                }
            case .done(let result):
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: result.undone ? "arrow.uturn.backward" : "checkmark").foregroundStyle(.orange)
                    Text(result.undone ? "Undone: \(result.summary)" : result.summary).lineLimit(2).foregroundStyle(result.undone ? .secondary : .primary)
                        .accessibilityIdentifier("notch.capture.summary")
                    Spacer(minLength: 4)
                    if result.undo != nil, !result.undone {
                        Button("Undo") { capture.undo() }.buttonStyle(NotchButtonStyle()).accessibilityIdentifier("notch.capture.undo")
                    }
                    doneButton
                }
                if let note = result.note { Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(2).accessibilityIdentifier("notch.capture.note") }
            case .failed(let message):
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(message, systemImage: "exclamationmark.triangle").lineLimit(3).accessibilityIdentifier("notch.capture.failed")
                    Spacer(minLength: 4)
                    doneButton
                }
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14).padding(.top, 2).padding(.bottom, 12)
        .accessibilityElement(children: .contain).accessibilityIdentifier("notch.capture")
    }

    private var doneButton: some View {
        Button(action: done) { Image(systemName: "checkmark") }.buttonStyle(NotchButtonStyle())
            .help("Done").accessibilityLabel("Done").accessibilityIdentifier("notch.capture.done")
    }
}

/// A small capsule for the notch: terracotta for the action, translucent white for the rest.
struct NotchButtonStyle: ButtonStyle {
    var prominent = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 4)
            .background(prominent ? Color(Palette.accentFill) : Color.white.opacity(0.14), in: Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}

private final class TodayNotchHostingView: NSHostingView<TodayNotchView> {
    // The panel never becomes key, so the first click must reach the complete buttons.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class TodayNotchPanel: NSPanel {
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

/// The Today count drawn as an extension of the notch, always on top. Hovering it expands the list;
/// clicking the sun opens the Glance panel.
@MainActor
final class TodayNotchController {
    private let model: AppModel
    let layout = TodayNotchLayout()
    let glance: GlanceController
    let capture: QuickCapture
    private var noticeWatch: AnyCancellable?
    /// The user's choice: the notch is the indicator and "Show Today Chip" is on. Quick capture can bring it up besides, until its notice folds and the sun stops.
    private var wantsVisible = false
    /// Quick capture reports in the notch only while the notch is the chosen indicator; the droplet reports its own, and the floating chip none.
    var reportsCapture = true {
        didSet {
            guard reportsCapture != oldValue else { return }
            if !reportsCapture { releaseHover() }
            noticeChanged(capture.notice, open: capture.isOpen)
        }
    }
    /// The notch told quick capture the pointer is on it, so its notice waits; given back when the notch hides or stops reporting.
    private var holdsHover = false
    /// Done folded the notch under the pointer: the list waits for the pointer to leave before hover opens it again.
    private var holdUntilExit = false
    private var panel: TodayNotchPanel?
    private var timer: Timer?
    private var mouseMonitors: [Any] = []
    private var screenObserver: NSObjectProtocol?
    private var defaultsObserver: NSObjectProtocol?
    /// The display setting the panel was last placed for, so unrelated defaults writes don't move it.
    private var placedFor: String?
    private var collapse: Task<Void, Never>?
    private let loadProjects: @Sendable (LekonStore) throws -> NotchProjects
    /// At most one project read runs; a request during it reruns once it finishes, so the last result is never stale.
    private var projectsLoad: Task<Void, Never>?
    private var projectsRequested = false
    /// Asked first when the sun is clicked; true means the morning window opened instead of Glance.
    var opensMorning: (() -> Bool)?

    /// False in tests: the notch keeps its state but never puts a panel on screen.
    private let presents: Bool
    private var shownWithoutPanel = false

    init(model: AppModel, capture: QuickCapture? = nil, presentsGlance: Bool = true, presents: Bool = true, loadProjects: @escaping @Sendable (LekonStore) throws -> NotchProjects = NotchProjects.load) {
        self.model = model
        self.presents = presents
        self.capture = capture ?? QuickCapture(app: model)
        self.loadProjects = loadProjects
        glance = GlanceController(model: model, presents: presentsGlance)
        glance.onOpenChange { [weak self] open in self?.glanceChanged(open) }
        glance.ownsClicks { [weak self] window in window === self?.panel }
        // Published values arrive before the object changes, so read them from the sink, not from capture.
        // A notice that is already there, such as one recovered at launch, waits for the indicators to be routed and shown.
        noticeWatch = self.capture.$notice.combineLatest(self.capture.$isOpen).dropFirst().sink { [weak self] notice, open in
            MainActor.assumeIsolated { self?.noticeChanged(notice, open: open) }
        }
    }

    /// The user's choice. A notice quick capture still needs keeps the notch up after the choice turns it off.
    func setVisible(_ visible: Bool) {
        wantsVisible = visible
        visible ? show() : showIf(needed: reportsCapture && Self.needsIndicator(capture.notice, open: capture.isOpen))
    }

    var isVisible: Bool { presents ? panel?.isVisible == true : shownWithoutPanel }

    /// An open notice, a line still working, or a plan waiting for Run.
    static func needsIndicator(_ notice: QuickCaptureNotice?, open: Bool) -> Bool {
        if open, notice != nil { return true }
        return switch notice { case .working, .confirming: true; default: false }
    }

    private func showIf(needed: Bool) {
        if wantsVisible || needed { if !isVisible { show() } } else if isVisible { hide() }
    }

    /// A notice shows even when the user keeps the notch off, and the quick list folds away while it is open so the two never stack.
    private func noticeChanged(_ notice: QuickCaptureNotice?, open: Bool) {
        guard reportsCapture else { return showIf(needed: false) }
        if open, layout.expanded { collapse?.cancel(); collapse = nil; withAnimation(TodayNotchView.animation) { layout.expanded = false } }
        showIf(needed: Self.needsIndicator(notice, open: open))
    }

    private func releaseHover() {
        guard holdsHover else { return }
        holdsHover = false
        capture.hover(false, by: self)
    }

    /// The Done button: the notice folds now and does not come back on hover, and so does the list when it was open under a recalled result.
    func done() {
        capture.acknowledge()
        collapse?.cancel(); collapse = nil
        if layout.expanded { withAnimation(TodayNotchView.animation) { layout.expanded = false } }
        holdUntilExit = pointerInside
    }

    func show() {
        guard presents else { shownWithoutPanel = true; return }
        if panel == nil {
            let created = TodayNotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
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
            let view = TodayNotchHostingView(rootView: TodayNotchView(model: model, layout: layout, capture: capture, press: { [weak self] in self?.press() }, toggleGlance: { [weak self] in self?.toggleGlance() }, refreshProjects: { [weak self] in self?.refreshProjects() }, done: { [weak self] in self?.done() }))
            view.sizingOptions = []
            created.contentView = view
            panel = created
            screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.place() }
            }
            // The menu and Settings both write the display setting; the panel follows whichever did.
            defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: InstanceScope.current.defaults, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self, self.placedFor != Self.chosenDisplay { self.place() } }
            }
        }
        place()
        model.refreshToday()
        panel?.orderFrontRegardless()
        installMouseMonitors()
        if timer == nil {
            // Same polling as the floating chip: catches the MCP helper's writes and the midnight rollover.
            timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.model.refreshToday()
                    if self?.layout.expanded == true { self?.refreshProjects() }
                    if self?.glance.isOpen == true { self?.glance.refresh() }
                }
            }
        }
    }

    /// Above the menu bar, which the notch sits in. The droplet uses it too; Glance sits one above.
    static let level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)

    func hide() {
        shownWithoutPanel = false
        releaseHover()
        glance.close()
        timer?.invalidate(); timer = nil
        mouseMonitors.forEach(NSEvent.removeMonitor); mouseMonitors = []
        collapse?.cancel(); collapse = nil
        layout.expanded = false
        panel?.orderOut(nil)
    }

    /// Display chosen in the menu or Settings, by its hardware UUID. Empty means automatic.
    static let displayKey = "todayNotchDisplayUUID"
    static var chosenDisplay: String { InstanceScope.current.defaults.string(forKey: displayKey) ?? "" }

    /// The chosen display when it's connected; otherwise the notched screen, then the main screen. The droplet uses the same display.
    static func indicatorScreen() -> NSScreen? {
        let chosen = chosenDisplay
        return NSScreen.screens.first { !chosen.isEmpty && $0.displayUUID == chosen }
            ?? NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main
    }

    private var screen: NSScreen? { Self.indicatorScreen() }

    /// Centre the panel on the top edge of the chosen screen.
    private func place() {
        placedFor = Self.chosenDisplay
        guard let panel, let screen else { return }
        if screen.safeAreaInsets.top > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            layout.notch = CGSize(width: screen.frame.width - left.width - right.width, height: screen.safeAreaInsets.top)
        } else {
            let menuBar = screen.frame.maxY - screen.visibleFrame.maxY
            layout.notch = CGSize(width: 180, height: menuBar > 0 ? menuBar : 24)
        }
        let size = TodayNotchView.panelSize(notch: layout.notch)
        panel.setFrame(NSRect(x: screen.frame.midX - size.width / 2, y: screen.frame.maxY - size.height, width: size.width, height: size.height), display: true)
        glance.reanchor(on: ScreenGeometry(screen))
    }

    /// Open the Glance panel on the notch's screen, or close it.
    func toggleGlance() { glance.toggle(on: panel?.screen ?? screen) }

    private func glanceChanged(_ open: Bool) {
        layout.glanceOpen = open
        collapse?.cancel(); collapse = nil
        if open, layout.expanded { withAnimation(TodayNotchView.animation) { layout.expanded = false } }
    }

    /// While Glance is open any click on the notch closes it; otherwise only the sun opens it, and the
    /// rest of the notch keeps its buttons.
    private func mouseDown(at point: CGPoint) -> Bool {
        if layout.glanceOpen, layout.shapeContains(point) { toggleGlance(); return true }
        if layout.sunContains(point) {
            if opensMorning?() != true { toggleGlance() }
            return true
        }
        return false
    }

    /// The default accessibility action, the same as a click on the notch.
    func press() { layout.glanceOpen ? toggleGlance() : toggle() }

    /// The quick list never expands while Glance is open; collapsing is always allowed.
    private func toggle() {
        if (layout.glanceOpen || capture.isOpen) && !layout.expanded { return }
        collapse?.cancel(); collapse = nil
        if !layout.expanded { model.refreshToday(); refreshProjects() }
        withAnimation(TodayNotchView.animation) { layout.expanded.toggle() }
    }

    /// Reads off the main actor, so hovering never waits on the database; the notch keeps the last snapshot meanwhile.
    func refreshProjects() {
        guard projectsLoad == nil else { projectsRequested = true; return }
        guard let store = try? model.database() else { return }
        let load = loadProjects
        projectsLoad = Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { try? load(store) }.value
            guard let self else { return }
            self.projectsLoad = nil
            if let loaded, loaded != self.layout.projects { self.layout.projects = loaded }
            if self.projectsRequested { self.projectsRequested = false; self.refreshProjects() }
        }
    }

    // The panel is mostly transparent; outside the notch it ignores the mouse so clicks reach the menu bar.
    private func installMouseMonitors() {
        guard mouseMonitors.isEmpty else { return }
        let update: (NSEvent) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.mouseMoved() } }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: update) { mouseMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: { update($0); return $0 }) { mouseMonitors.append(local) }
        mouseMoved()
    }

    /// Where the last mouse move left the pointer.
    private var pointerInside = false

    private func mouseMoved() {
        guard let panel, let content = panel.contentView else { return }
        let mouse = panel.convertPoint(fromScreen: NSEvent.mouseLocation)
        let point = CGPoint(x: mouse.x, y: content.bounds.height - mouse.y)
        let inside = layout.shapeContains(point)
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
        pointerMoved(inside: inside, onSun: !layout.glanceOpen && layout.sunContains(point))
    }

    /// Expand as soon as the pointer reaches the notch; collapse shortly after it leaves, so a pointer
    /// grazing the edge on the way to a task doesn't snap the list shut. Apart from the panel so tests can move a pointer.
    func pointerMoved(inside: Bool, onSun: Bool = false) {
        pointerInside = inside
        if layout.sunHovered != onSun { layout.sunHovered = onSun }
        if reportsCapture { capture.hover(inside, by: self); holdsHover = inside }
        if holdUntilExit { if inside { return } else { holdUntilExit = false } }
        // Glance shows today's list already, so hovering doesn't expand the notch while it's open. An open quick capture notice holds the notch the same way;
        // a folded one lets the list open as usual, with a result that can still be undone above it.
        if layout.glanceOpen || capture.isOpen { return }
        if inside {
            collapse?.cancel(); collapse = nil
            if !layout.expanded { toggle() }
        } else if layout.expanded, collapse == nil {
            collapse = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, !Task.isCancelled else { return }
                self.collapse = nil
                if self.layout.expanded { self.toggle() }
            }
        }
    }
}

/// Connected displays for the notch's display menu, refreshed when displays are plugged in or out.
@MainActor final class DisplayList: ObservableObject {
    struct Display: Identifiable, Equatable { let id: String; let label: String }
    @Published private(set) var displays: [Display] = []
    private var observer: NSObjectProtocol?

    init() {
        refresh()
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    /// Identical monitors share a name, so repeats get a number to tell them apart in the menu.
    private func refresh() {
        let screens = NSScreen.screens.filter { $0.displayUUID != nil }
        var seen: [String: Int] = [:]
        displays = screens.map { screen in
            let name = screen.localizedName
            let total = screens.filter { $0.localizedName == name }.count
            seen[name, default: 0] += 1
            return Display(id: screen.displayUUID!, label: total > 1 ? "\(name) (\(seen[name]!))" : name)
        }
    }
}

/// The notch's display. The File menu and Settings each show one, and both write the same setting.
struct NotchDisplayPicker: View {
    let title: String
    @ObservedObject var displays: DisplayList
    @AppStorage(TodayNotchController.displayKey, store: InstanceScope.current.defaults) private var chosen = ""

    var body: some View {
        Picker(title, selection: $chosen) {
            Text("Automatic").tag("")
            ForEach(displays.displays) { Text($0.label).tag($0.id) }
            // Keep a disconnected choice visible so the picker still shows what's saved.
            if !chosen.isEmpty && !displays.displays.contains(where: { $0.id == chosen }) {
                Text("Saved display (disconnected)").tag(chosen)
            }
        }
    }
}

extension NSScreen {
    /// Stable across launches and reconnects, unlike the display ID, and unique across identical models.
    var displayUUID: String? {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }
}
