import SwiftUI
import AppKit
import LekonCore

/// Shared between the panel and the SwiftUI view so expanding animates inside SwiftUI instead of
/// rebuilding the root view.
@MainActor final class TodayChipLayout: ObservableObject {
    @Published var expanded = false
    private static let anchorKey = "LekonTodayChipAnchorTrailing"
    /// Grow toward the left, used when the chip sits on the right half of the screen. Persisted next to
    /// the panel frame: the frame alone can't say where the chip sits inside the panel.
    @Published var anchorTrailing = true { didSet { InstanceScope.current.defaults.set(anchorTrailing, forKey: Self.anchorKey) } }
    var savedAnchorTrailing: Bool? { InstanceScope.current.defaults.object(forKey: Self.anchorKey) as? Bool }
    /// The chip's frame in the hosting view, top-left origin. Drives hit testing in the panel.
    var chipFrame: CGRect = .zero { didSet { if chipFrame != oldValue { chipFrameChanged() } } }
    var chipFrameChanged: () -> Void = {}

    /// Whether a point (hosting view, top-left origin) is on the chip's rounded shape, not just its frame,
    /// so clicks beside the capsule's corners still reach what's behind the panel.
    func chipContains(_ point: CGPoint) -> Bool {
        guard chipFrame.contains(point) else { return false }
        let radius = min(expanded ? TodayChipView.expandedRadius : TodayChipView.headerHeight / 2, chipFrame.width / 2, chipFrame.height / 2)
        return CGPath(roundedRect: chipFrame, cornerWidth: radius, cornerHeight: radius, transform: nil).contains(point)
    }
}

struct TodayChipView: View {
    static let headerHeight: CGFloat = 34
    static let expandedWidth: CGFloat = 280
    static let maxListHeight: CGFloat = 360
    static let expandedRadius: CGFloat = 18
    /// Transparent room around the chip inside the panel.
    static let margin: CGFloat = 12
    /// The panel never resizes, so window resizing can't fight the expand animation.
    static let panelSize = CGSize(width: expandedWidth + margin * 2, height: headerHeight + maxListHeight + margin * 2)
    static let animation = Animation.spring(response: 0.42, dampingFraction: 0.82)

    @ObservedObject var model: AppModel
    @ObservedObject var layout: TodayChipLayout
    var toggle: () -> Void

    private var remaining: Int { model.today?.remaining ?? 0 }
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: layout.expanded ? Self.expandedRadius : Self.headerHeight / 2, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if layout.expanded {
                TodayTaskList(model: model, maxHeight: Self.maxListHeight)
                    .transition(.opacity.combined(with: .offset(y: -8)))
            }
        }
        .frame(width: layout.expanded ? Self.expandedWidth : nil, alignment: .leading)
        .fixedSize()
        // Clip so the list is revealed by the growing edge instead of spilling past it.
        .clipShape(shape)
        .modifier(TodayChipSurface(shape: shape))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { layout.chipFrame = $0 }
        .padding(Self.margin)
        .frame(width: Self.panelSize.width, height: Self.panelSize.height, alignment: layout.anchorTrailing ? .topTrailing : .topLeading)
        .ignoresSafeArea()
    }

    // Toggling and dragging the header are handled by TodayChipPanel, so the header has no gesture of its own.
    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "sun.max.fill").foregroundStyle(.orange)
            if layout.expanded {
                Text("Today").font(.headline).transition(.opacity)
                Spacer(minLength: 0)
            }
            Text("\(remaining)").font(.headline).monospacedDigit().contentTransition(.numericText())
            Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
                .rotationEffect(.degrees(layout.expanded ? 180 : 0))
        }
        .padding(.horizontal, 14).frame(height: Self.headerHeight)
        .accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton)
        // Mouse toggling lives in the panel, so assistive tech needs its own route to the same action.
        .accessibilityAction(.default, toggle)
        .accessibilityLabel("Today, \(remaining) remaining").accessibilityHint(layout.expanded ? "Collapse" : "Expand")
    }
}

extension TodaySnapshot {
    /// Must and committed tasks not yet done: the number both chip styles show.
    var remaining: Int { (must + committed).filter { $0.status != .done }.count }
}

/// Today's must and committed tasks with complete buttons, shared by the floating chip and the notch.
/// Inserted only while expanded, so a failure from the last expansion is gone the next time it opens.
struct TodayTaskList: View {
    @ObservedObject var model: AppModel
    var maxHeight: CGFloat
    /// The notch's focused project: narrows Today to it and adds its next actions. Nil shows all of Today.
    var focus: NotchFocus?
    /// After a complete button succeeds, for a view that keeps data the model's reload doesn't refresh.
    var completed: () -> Void = {}
    @State private var listHeight: CGFloat = 0
    // Only chip-initiated failures; background refresh errors stay in MainView.
    @State private var failure: String?

    private var must: [LekonTask] { model.today?.must ?? [] }
    private var committed: [LekonTask] { model.today?.committed ?? [] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                list
                if let failure { Text(failure).font(.caption).foregroundStyle(.red).lineLimit(3).padding([.horizontal, .bottom], 14).frame(maxWidth: .infinity, alignment: .leading) }
            }.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
        }
        .frame(height: min(listHeight, maxHeight)).scrollIndicators(.never)
    }

    @ViewBuilder private var list: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let focus, let project = focus.project {
                if focus.today.isEmpty {
                    Text("Nothing for today in \(project.title).").foregroundStyle(.secondary).padding(.vertical, 6)
                } else {
                    section("Today in \(project.title)", focus.today)
                }
                HStack {
                    Text("NEXT ACTIONS").font(.caption2.bold()).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(focus.waiting) waiting · \(focus.scheduled) scheduled").font(.caption2).foregroundStyle(.secondary)
                }.padding(.top, 4)
                if focus.stalled {
                    Text("No next action").foregroundStyle(ProjectMark.stalledText).padding(.vertical, 2)
                } else if focus.next.isEmpty {
                    Text("No other next actions").foregroundStyle(.secondary).padding(.vertical, 2)
                }
                rows(focus.next)
                if focus.moreNext > 0 {
                    Text("\(focus.moreNext) more in \(project.title)").font(.caption).foregroundStyle(.secondary).padding(.leading, 24)
                }
            } else if must.isEmpty && committed.isEmpty {
                Text("Nothing for today.").foregroundStyle(.secondary).padding(.vertical, 6)
            } else {
                section("Must", must)
                section("Committed", committed)
            }
        }.padding([.horizontal, .bottom], 14).padding(.top, 2).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func section(_ title: String, _ tasks: [LekonTask]) -> some View {
        if !tasks.isEmpty {
            Text(title.uppercased()).font(.caption2.bold()).foregroundStyle(.secondary).padding(.top, 4).lineLimit(1)
            rows(tasks)
        }
    }

    private func rows(_ tasks: [LekonTask]) -> some View {
        ForEach(tasks) { task in
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Button {
                    let done = model.perform { _ = try $0.complete(task.id) }
                    failure = done ? nil : model.error
                    if done { completed() }
                } label: {
                    Image(systemName: task.status == .done ? "checkmark.circle.fill" : "circle")
                }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Complete \(task.title)").disabled(task.status == .done || task.status == .dropped).help("Complete task")
                Text(task.title).strikethrough(task.status == .done).foregroundStyle(task.status == .done ? .secondary : .primary).lineLimit(2)
            }
        }
    }
}

/// Liquid Glass on macOS 26+, left entirely to the system: no custom border, tint, or shadow.
/// Earlier systems keep the previous material look.
private struct TodayChipSurface: ViewModifier {
    let shape: RoundedRectangle
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            GlassEffectContainer { content.glassEffect(.regular.interactive(), in: shape) }
        } else {
            content.background(.regularMaterial, in: shape).overlay(shape.strokeBorder(.separator))
        }
    }
}

private final class TodayChipHostingView: NSHostingView<TodayChipView> {
    // The panel never becomes key, so the first click must reach the complete buttons.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class TodayChipPanel: NSPanel {
    var toggle: () -> Void = {}
    var chipFrame: () -> CGRect = { .zero }
    var chipContains: (CGPoint) -> Bool = { _ in false }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // A click on the header toggles; a drag from it moves the chip. Handled here because a SwiftUI tap
    // gesture would swallow the drag that isMovableByWindowBackground needs.
    override func sendEvent(_ event: NSEvent) {
        guard event.type == .leftMouseDown, let content = contentView else { return super.sendEvent(event) }
        let point = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
        let chip = chipFrame()
        // The transparent rest of the panel normally ignores the mouse; drop any click that slips through.
        guard chipContains(point) else { return }
        guard point.y - chip.minY <= TodayChipView.headerHeight else { return super.sendEvent(event) }
        while let next = nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { return toggle() }
            if hypot(next.locationInWindow.x - event.locationInWindow.x, next.locationInWindow.y - event.locationInWindow.y) > 3 { return performDrag(with: event) }
        }
    }
}

@MainActor
final class TodayChipController {
    private static let autosaveName = "LekonTodayChip"
    private let model: AppModel
    private let layout = TodayChipLayout()
    private var panel: TodayChipPanel?
    private var timer: Timer?
    private var mouseMonitors: [Any] = []
    private var moveObserver: NSObjectProtocol?

    init(model: AppModel) { self.model = model }

    func setVisible(_ visible: Bool) { visible ? show() : hide() }

    func show() {
        if panel == nil {
            let size = TodayChipView.panelSize
            let created = TodayChipPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            created.level = .floating
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            created.hidesOnDeactivate = false
            created.isReleasedWhenClosed = false
            created.isMovableByWindowBackground = true
            created.isOpaque = false
            created.backgroundColor = .clear
            // The window shadow outlines the transparent panel with a dark line; the glass needs no shadow.
            created.hasShadow = false
            created.acceptsMouseMovedEvents = true
            created.toggle = { [weak self] in self?.toggle() }
            created.chipFrame = { [weak self] in self?.layout.chipFrame ?? .zero }
            created.chipContains = { [weak self] in self?.layout.chipContains($0) ?? false }
            let view = TodayChipHostingView(rootView: TodayChipView(model: model, layout: layout) { [weak self] in self?.toggle() })
            view.sizingOptions = []
            created.contentView = view
            if !InstanceScope.current.isolated {
                restoreFrame(of: created)
                created.setFrameAutosaveName(Self.autosaveName)
            }
            panel = created
            layout.chipFrameChanged = { [weak self] in self?.updateMousePassThrough() }
            moveObserver = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: created, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reanchor() }
            }
        }
        model.refreshToday()
        panel?.orderFrontRegardless()
        installMouseMonitors()
        // After the first layout, so the chip's measured width places the anchor flip exactly.
        DispatchQueue.main.async { [weak self] in self?.reanchor() }
        if timer == nil {
            // Polling also rolls the chip over at midnight. GRDB observation would miss the MCP helper's writes.
            timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.refreshToday() }
            }
        }
    }

    func hide() {
        timer?.invalidate(); timer = nil
        mouseMonitors.forEach(NSEvent.removeMonitor); mouseMonitors = []
        panel?.orderOut(nil)
    }

    private func toggle() {
        guard let panel else { return }
        if !layout.expanded {
            model.refreshToday()
            // Make room below before growing, so the expanded chip stays on screen.
            let screen = (panel.screen ?? NSScreen.main)?.visibleFrame ?? panel.frame
            if panel.frame.minY < screen.minY { panel.setFrameOrigin(NSPoint(x: panel.frame.minX, y: screen.minY)) }
        }
        withAnimation(TodayChipView.animation) { layout.expanded.toggle() }
    }

    /// The saved frame may predate the fixed-size panel, when it was the chip itself; keep the chip where it was.
    private func restoreFrame(of panel: TodayChipPanel) {
        let size = TodayChipView.panelSize, margin = TodayChipView.margin
        // force: a non-resizable panel otherwise keeps its current size, hiding a legacy chip-sized frame.
        if panel.setFrameUsingName(Self.autosaveName, force: true) {
            let saved = panel.frame
            if saved.size != size {
                // Anchored leading here; show() re-anchors once the chip has been measured.
                panel.setFrame(NSRect(x: saved.minX - margin, y: saved.maxY + margin - size.height, width: size.width, height: size.height), display: false)
                layout.anchorTrailing = false
            } else {
                layout.anchorTrailing = layout.savedAnchorTrailing ?? (saved.midX > ((panel.screen ?? NSScreen.main)?.visibleFrame.midX ?? saved.midX))
            }
        } else if let screen = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - 16 + margin - size.width, y: screen.maxY - 16 + margin))
            layout.anchorTrailing = true
        }
    }

    /// Grow toward the screen's centre: flip the anchor when the chip crosses the middle, shifting the
    /// panel so the chip itself doesn't jump.
    private func reanchor() {
        guard let panel, let screen = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        let chipWidth = layout.chipFrame.width
        guard chipWidth > 0 else { return }
        let slack = TodayChipView.panelSize.width - TodayChipView.margin * 2 - chipWidth
        let chipMidX = panel.frame.minX + TodayChipView.margin + (layout.anchorTrailing ? slack : 0) + chipWidth / 2
        let wantTrailing = chipMidX > screen.midX
        guard wantTrailing != layout.anchorTrailing else { return }
        layout.anchorTrailing = wantTrailing
        panel.setFrameOrigin(NSPoint(x: panel.frame.minX + (wantTrailing ? -slack : slack), y: panel.frame.minY))
    }

    // The panel is mostly transparent; outside the chip it ignores the mouse so clicks reach what's behind it.
    private func installMouseMonitors() {
        guard mouseMonitors.isEmpty else { return }
        let update: (NSEvent) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.updateMousePassThrough() } }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: update) { mouseMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved], handler: { update($0); return $0 }) { mouseMonitors.append(local) }
        updateMousePassThrough()
    }

    private func updateMousePassThrough() {
        guard let panel, let content = panel.contentView else { return }
        let mouse = panel.convertPoint(fromScreen: NSEvent.mouseLocation)
        let point = CGPoint(x: mouse.x, y: content.bounds.height - mouse.y)
        let ignores = !layout.chipContains(point)
        if panel.ignoresMouseEvents != ignores { panel.ignoresMouseEvents = ignores }
    }
}
