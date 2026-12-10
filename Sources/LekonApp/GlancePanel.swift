import SwiftUI
import AppKit
import LekonCore

/// What the Glance panel shows beyond Today, read when the panel opens and on the notch's poll.
struct GlanceCounts: Equatable, Sendable {
    var inbox = 0
    /// Pending suggestions on inbox tasks.
    var suggestions = 0
    var waiting = 0
    var staleWaiting = 0
    var waitingThresholdDays = 14
    var projects = 0
    var stalledProjects = 0
    var someday = 0
    var staleSomeday = 0
    var somedayThresholdDays = 30
    /// Commitments over the last seven days, from `review().commitmentStats`.
    var committed = 0
    var kept = 0
    /// The task committed on the most of those days, three or more.
    var recommitted: String?
    var recommittedDays = 0

    nonisolated static func load(_ store: LekonStore) throws -> GlanceCounts {
        let review = try store.review()
        let inbox = Set(try store.inboxTasks().map(\.id))
        let top = review.commitmentStats.repeated.max { $0.days < $1.days }
        return GlanceCounts(
            inbox: inbox.count,
            suggestions: try store.pendingProposals().filter { inbox.contains($0.taskId) }.count,
            waiting: try store.count(status: .waitingFor),
            staleWaiting: review.staleWaiting.count,
            waitingThresholdDays: review.waitingThresholdDays,
            projects: try store.projects().count,
            stalledProjects: review.stalledProjects.count,
            someday: try store.count(status: .someday),
            staleSomeday: review.staleSomeday.count,
            somedayThresholdDays: review.somedayThresholdDays,
            committed: review.commitmentStats.total,
            kept: review.commitmentStats.completed,
            recommitted: top?.task.title,
            recommittedDays: top?.days ?? 0
        )
    }
}

/// The words and colours the panel derives from Today, kept apart from the view so they can be tested.
enum GlanceText {
    enum Status: Equatable { case allClear, mustFirst, onTrack }

    static func status(must: [LekonTask], committed: [LekonTask]) -> Status {
        let left = (must + committed).filter { $0.status != .done }
        if left.isEmpty { return .allClear }
        return left.contains { task in must.contains { $0.id == task.id } } ? .mustFirst : .onTrack
    }

    static func word(_ status: Status) -> String {
        switch status { case .allClear: "All clear"; case .mustFirst: "Must first"; case .onTrack: "On track" }
    }

    static func remaining(done: Int, total: Int) -> String { total - done == 0 ? "done" : "\(total - done) left" }

    /// Up next lists every available task in its own scroll area, so the header gives the total.
    static func upNextCount(_ available: Int) -> String { available == 0 ? "" : "\(available) available" }

    /// "Project · 30 min · @context", skipping what the task doesn't have.
    static func meta(project: String?, estimateMinutes: Int?, contexts: [String]) -> String {
        ([project, estimateMinutes.map { "\($0) min" }] + contexts.map { $0.hasPrefix("@") ? $0 : "@\($0)" })
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func suggestions(_ counts: GlanceCounts) -> String {
        counts.suggestions > 0 ? "\(counts.suggestions) suggestion\(counts.suggestions == 1 ? "" : "s") ready" : counts.inbox > 0 ? "To clarify" : "Clear"
    }
    static func waiting(_ counts: GlanceCounts) -> String {
        counts.staleWaiting > 0 ? "\(counts.staleWaiting) over \(counts.waitingThresholdDays) days" : "None over \(counts.waitingThresholdDays) days"
    }
    static func projects(_ counts: GlanceCounts) -> String {
        counts.stalledProjects > 0 ? "\(counts.stalledProjects) with no next action" : "All have a next action"
    }
    static func someday(_ counts: GlanceCounts) -> String {
        counts.staleSomeday > 0 ? "\(counts.staleSomeday) untouched \(counts.somedayThresholdDays)+ days" : "Nothing untouched \(counts.somedayThresholdDays)+ days"
    }
    static func kept(_ counts: GlanceCounts) -> String { "\(counts.kept) of \(counts.committed) kept" }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, opacity: opacity)
    }
}

private extension Color {
    static let glanceAmber = Color(hex: 0xFFB340)
    static let glanceAmberText = Color(hex: 0xFFC266)
    static let glanceSecondary = Color(hex: 0xE5E5EA)
    static let glanceTertiary = Color(hex: 0xD1D1D6)
    static let glanceLink = Color(hex: 0x8EC0FF)
    static let glanceWarning = Color(hex: 0xFFA59E)
    static let glanceGreen = Color(hex: 0x4ADE80)
}

/// What the panel's buttons do outside it: the main window, the capture bar, Settings.
struct GlanceActions {
    /// Bring the main window forward, at a sidebar destination (`MainView.navigate`) when one is given.
    var openMain: (String?) -> Void = { _ in }
    var capture: () -> Void = {}
    var settings: () -> Void = {}
}

@MainActor final class GlanceModel: ObservableObject {
    @Published var shown = false
    @Published var counts = GlanceCounts()
    /// Only panel-initiated failures, like TodayTaskList.
    @Published var failure: String?
}

struct GlanceView: View {
    static let width: CGFloat = 380
    /// Three Up next rows (44 pt plus 6 pt above and below) stay visible however long the today list gets.
    static let upNextMinHeight: CGFloat = 3 * 56
    /// Clear space between the panel and the right edge of the screen.
    static let edgeInset: CGFloat = 10
    /// Transparent room inside the window for the shadow.
    static let shadowMargin: CGFloat = 40
    static let radius: CGFloat = 28
    static let slideIn = Animation.spring(response: 0.42, dampingFraction: 0.86)
    static let slideOutDuration = 0.26

    @ObservedObject var model: AppModel
    @ObservedObject var glance: GlanceModel
    var actions: GlanceActions
    var close: () -> Void

    private var must: [LekonTask] { model.today?.must ?? [] }
    private var committed: [LekonTask] { model.today?.committed ?? [] }
    private var available: [LekonTask] { model.today?.available ?? [] }

    var body: some View {
        sheet
            .frame(width: Self.width)
            .frame(maxHeight: .infinity)
            .shadow(color: .black.opacity(0.28), radius: 25, y: 18)
            // Off past the right edge of the screen when hidden, so it slides in from there.
            .offset(x: glance.shown ? 0 : Self.width + Self.edgeInset + 24)
            .animation(glance.shown ? Self.slideIn : .easeIn(duration: Self.slideOutDuration), value: glance.shown)
            .opacity(glance.shown ? 1 : 0)
            .animation(glance.shown ? .easeOut(duration: 0.18) : .easeIn(duration: 0.2).delay(0.06), value: glance.shown)
            .padding(.trailing, Self.edgeInset)
            .padding([.leading, .bottom], Self.shadowMargin)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .ignoresSafeArea()
            .environment(\.colorScheme, .dark)
    }

    private var sheet: some View {
        VStack(spacing: 14) {
            // Picks the pinned layout when its ideal height (the sections at their minimum) fits; on a screen
            // too short for that, the whole body scrolls as one instead of clipping.
            ViewThatFits(in: .vertical) {
                VStack(spacing: 14) {
                    header.fixedSize(horizontal: false, vertical: true)
                    // Offered the room left after the fixed sections and Up next's minimum, so it scrolls before they clip.
                    todayList(scrolls: true).layoutPriority(1)
                    middle.fixedSize(horizontal: false, vertical: true)
                    upNext(scrolls: true)
                }
                ScrollView {
                    VStack(spacing: 14) {
                        header
                        todayList(scrolls: false)
                        middle
                        upNext(scrolls: false)
                    }
                }
                .scrollIndicators(.never)
            }
            footer.fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 22).padding([.horizontal, .bottom], 14)
        .foregroundStyle(.white)
        .modifier(GlanceSurface())
    }

    @ViewBuilder private var middle: some View {
        Rectangle().fill(.white.opacity(0.14)).frame(height: 1).padding(.horizontal, 8).accessibilityHidden(true)
        tiles
        followThrough
    }

    // MARK: Header

    private var header: some View {
        let list = must + committed
        let done = list.count { $0.status == .done }
        let status = GlanceText.status(must: must, committed: committed)
        return HStack {
            VStack(alignment: .leading, spacing: 3) {
                (Text("Today: ") + Text(GlanceText.word(status)).foregroundStyle(statusColor(status)))
                    .font(.system(size: 22, weight: .bold)).kerning(-0.2)
                Text(Date.now.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                    .font(.system(size: 13)).foregroundStyle(Color.glanceSecondary)
            }
            Spacer(minLength: 8)
            ZStack {
                Circle().stroke(.white.opacity(0.2), lineWidth: 5)
                Circle().trim(from: 0, to: list.isEmpty ? 0 : CGFloat(done) / CGFloat(list.count))
                    .stroke(Color.glanceAmber, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeInOut(duration: 0.4), value: done)
                Text("\(done)/\(list.count)").font(.system(size: 13, weight: .bold)).monospacedDigit()
            }
            .frame(width: 44, height: 44).frame(width: 52, height: 52)
            .accessibilityElement(children: .ignore).accessibilityLabel("\(done) of \(list.count) done today")
        }
        .padding(.horizontal, 6)
    }

    private func statusColor(_ status: GlanceText.Status) -> Color {
        switch status { case .allClear: .glanceGreen; case .mustFirst: .glanceAmberText; case .onTrack: Color(hex: 0xD9F99D) }
    }

    // MARK: Today

    private func todayList(scrolls: Bool) -> some View {
        let list = must + committed
        let done = list.count { $0.status == .done }
        return VStack(spacing: 0) {
            sectionHeader("MUST · COMMITTED", trailing: GlanceText.remaining(done: done, total: list.count))
            if scrolls {
                ViewThatFits(in: .vertical) {
                    todayRows
                    ScrollView { todayRows }.scrollIndicators(.automatic)
                }
                // Asks for one row (or the empty message), so the sheet scrolls whole rather than leave Today a sliver.
                .frame(idealHeight: 66)
            } else {
                todayRows
            }
        }
    }

    @ViewBuilder private var todayRows: some View {
        let list = must + committed
        VStack(spacing: 0) {
            if list.allSatisfy({ $0.status == .done }) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(list.isEmpty ? "Nothing committed for today." : "Everything for today is done.").font(.system(size: 15, weight: .semibold))
                    Text(list.isEmpty ? "Pick from Up next below." : "Pick more from Up next below, or stop here.")
                        .font(.system(size: 13)).foregroundStyle(Color.glanceSecondary).lineSpacing(2)
                }
                .padding(.horizontal, 8).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(must) { taskRow($0, must: true) }
            ForEach(committed) { taskRow($0, must: false) }
            if let failure = glance.failure {
                Text(failure).font(.caption).foregroundStyle(.red).lineLimit(3).padding(8).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func taskRow(_ task: LekonTask, must: Bool) -> some View {
        let done = task.status == .done
        return Button { toggle(task) } label: {
            HStack(alignment: .top, spacing: 10) {
                GlanceCheck(done: done).padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.title).font(.system(size: 14)).lineSpacing(1)
                        .foregroundStyle(done ? Color(hex: 0xC7C7CC) : .white).strikethrough(done)
                        .multilineTextAlignment(.leading)
                    let meta = meta(task)
                    if !meta.isEmpty { Text(meta).font(.system(size: 12)).foregroundStyle(Color.glanceTertiary) }
                }
                Spacer(minLength: 0)
                if must {
                    Text("MUST").font(.system(size: 10, weight: .bold)).kerning(0.5).foregroundStyle(Color.glanceAmberText)
                        .padding(.vertical, 3).padding(.horizontal, 7)
                        .background(Color.glanceAmber.opacity(0.16), in: Capsule())
                }
            }
            .padding(8).frame(minHeight: 44, alignment: .topLeading).frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(GlanceButtonStyle(kind: .row, shape: RoundedRectangle(cornerRadius: 14, style: .continuous)))
        .accessibilityLabel((done ? "Mark not done: " : "Complete: ") + task.title)
        .accessibilityAddTraits(done ? .isSelected : [])
    }

    /// Tapping a done task puts it back among next actions; the store clears today's completion stamp.
    private func toggle(_ task: LekonTask) {
        let done = task.status == .done
        let ok = model.perform { store in
            if done {
                var patch = TaskPatch(); patch.status = .nextAction
                _ = try store.update(task.id, with: patch)
            } else {
                _ = try store.complete(task.id)
            }
        }
        glance.failure = ok ? nil : model.error
        refreshCounts()
    }

    private func meta(_ task: LekonTask) -> String {
        GlanceText.meta(project: task.projectTitle, estimateMinutes: task.estimateMinutes,
                        contexts: task.tags.compactMap { id in model.contexts.first { $0.id == id }?.label })
    }

    private func sectionHeader(_ title: String, trailing: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.system(size: 11, weight: .bold)).kerning(0.6).foregroundStyle(Color.glanceSecondary)
            Spacer()
            Text(trailing).font(.system(size: 12)).foregroundStyle(Color.glanceSecondary)
        }
        .padding(.horizontal, 8).padding(.bottom, 4)
    }

    // MARK: Task lists

    private var tiles: some View {
        let counts = glance.counts
        return Grid(horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow {
                tile("Inbox", symbol: "tray", count: counts.inbox, sub: GlanceText.suggestions(counts),
                     subColor: counts.suggestions > 0 ? .glanceAmberText : .glanceSecondary, action: "Clarify", destination: TaskStatus.inbox.rawValue)
                tile("Waiting for", symbol: "clock", count: counts.waiting, sub: GlanceText.waiting(counts),
                     subColor: counts.staleWaiting > 0 ? .glanceWarning : .glanceSecondary, action: "Follow up", destination: TaskStatus.waitingFor.rawValue)
            }
            GridRow {
                tile("Projects", symbol: "folder", count: counts.projects, sub: GlanceText.projects(counts),
                     subColor: counts.stalledProjects > 0 ? .glanceWarning : .glanceSecondary, action: "Review", destination: "projects")
                tile("Someday", symbol: "cloud", count: counts.someday, sub: GlanceText.someday(counts),
                     subColor: .glanceSecondary, action: "Browse", destination: TaskStatus.someday.rawValue)
            }
        }
    }

    private func tile(_ title: String, symbol: String, count: Int, sub: String, subColor: Color, action: String, destination: String) -> some View {
        Button { close(); actions.openMain(destination) } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Image(systemName: symbol).font(.system(size: 15, weight: .regular)).frame(width: 18, height: 18)
                    Text(title).lineLimit(1)
                    Spacer(minLength: 0)
                    Text("\(count)").monospacedDigit()
                }
                .font(.system(size: 14, weight: .semibold))
                Text(sub).font(.system(size: 12)).foregroundStyle(subColor).lineLimit(1).minimumScaleFactor(0.85)
                Text(action).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.glanceLink)
            }
            .padding(.vertical, 12).padding(.horizontal, 14).frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(GlanceButtonStyle(kind: .fill, shape: RoundedRectangle(cornerRadius: 20, style: .continuous)))
        .accessibilityLabel("\(title), \(count). \(sub). \(action)")
    }

    // MARK: Follow-through

    private var followThrough: some View {
        let counts = glance.counts
        let share = counts.committed == 0 ? 0 : Double(counts.kept) / Double(counts.committed)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Follow-through · 7 days").font(.system(size: 14, weight: .semibold))
                Spacer()
                Text(GlanceText.kept(counts)).font(.system(size: 13)).monospacedDigit().foregroundStyle(Color.glanceSecondary)
            }
            Capsule().fill(.white.opacity(0.18)).frame(height: 6)
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in Capsule().fill(Color.glanceGreen).frame(width: proxy.size.width * share) }
                }
                .clipShape(Capsule())
                .accessibilityElement().accessibilityLabel("\(Int((share * 100).rounded())) percent of commitments kept")
            if let title = counts.recommitted {
                (Text("Recommitted \(counts.recommittedDays) of the last 7 days: ") + Text(title).foregroundStyle(.white).fontWeight(.medium))
                    .font(.system(size: 12)).foregroundStyle(Color.glanceSecondary).lineSpacing(2)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
    }

    // MARK: Up next

    private func upNext(scrolls: Bool) -> some View {
        VStack(spacing: 0) {
            sectionHeader("UP NEXT", trailing: GlanceText.upNextCount(available.count))
            if scrolls {
                ScrollView { LazyVStack(spacing: 0) { upNextRows } }
                    .scrollIndicators(.automatic)
                    .frame(minHeight: Self.upNextMinHeight, idealHeight: Self.upNextMinHeight, maxHeight: .infinity)
            } else {
                upNextRows
            }
        }
    }

    @ViewBuilder private var upNextRows: some View {
        if available.isEmpty {
            Text("No next actions left. Clarify the inbox to add more.").font(.system(size: 13)).foregroundStyle(Color.glanceSecondary)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
        ForEach(available) { task in upNextRow(task) }
    }

    private func upNextRow(_ task: LekonTask) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(task.title).font(.system(size: 14)).lineLimit(1).truncationMode(.tail)
                let meta = meta(task)
                if !meta.isEmpty { Text(meta).font(.system(size: 12)).foregroundStyle(Color.glanceTertiary).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { commit(task) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus").font(.system(size: 11, weight: .heavy))
                    Text("Today")
                }
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.glanceAmberText)
                .padding(.horizontal, 10).frame(height: 32)
            }
            .buttonStyle(GlanceButtonStyle(kind: .quiet, shape: Capsule()))
            .accessibilityLabel("Commit to today: \(task.title)")
        }
        .padding(.vertical, 6).padding(.leading, 8).frame(minHeight: 44)
    }

    private func commit(_ task: LekonTask) {
        glance.failure = model.perform { _ = try $0.commitToday(task.id) } ? nil : model.error
        refreshCounts()
    }

    private func refreshCounts() {
        if let counts = try? GlanceCounts.load(model.database()), counts != glance.counts { glance.counts = counts }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Button { close(); actions.capture() } label: {
                Image(systemName: "plus").font(.system(size: 16, weight: .medium)).frame(width: 40, height: 40)
            }
            .buttonStyle(GlanceButtonStyle(kind: .fill, shape: Circle())).accessibilityLabel("Quick capture")
            Spacer()
            Button { close(); actions.openMain(nil) } label: {
                Text("Open Lekon").font(.system(size: 14, weight: .semibold)).padding(.horizontal, 22).frame(height: 40)
            }
            .buttonStyle(GlanceButtonStyle(kind: .fill, shape: Capsule()))
            Spacer()
            Button { close(); actions.settings() } label: {
                Image(systemName: "gearshape").font(.system(size: 16, weight: .regular)).frame(width: 40, height: 40)
            }
            .buttonStyle(GlanceButtonStyle(kind: .fill, shape: Circle())).accessibilityLabel("Settings")
        }
    }
}

/// The round check from the design: amber when done, an outline otherwise.
private struct GlanceCheck: View {
    var done: Bool
    var body: some View {
        ZStack {
            Circle().fill(done ? Color.glanceAmber : .clear)
            Circle().stroke(done ? Color.glanceAmber : Color.glanceTertiary, lineWidth: 1.35)
            if done {
                Path { path in
                    path.move(to: CGPoint(x: 6.25, y: 10.25))
                    path.addLine(to: CGPoint(x: 8.75, y: 12.75))
                    path.addLine(to: CGPoint(x: 13.75, y: 7.5))
                }
                .stroke(Color(hex: 0x1C1C1E), style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                .frame(width: 20, height: 20)
            }
        }
        .frame(width: 15.8, height: 15.8).frame(width: 20, height: 20)
        .animation(.easeOut(duration: 0.16), value: done)
    }
}

/// Fill, row and quiet buttons from the design, each with its hover and pressed tint.
private struct GlanceButtonStyle<S: Shape>: ButtonStyle {
    enum Kind { case fill, row, quiet }
    var kind: Kind
    var shape: S
    func makeBody(configuration: Configuration) -> some View { StyledLabel(configuration: configuration, kind: kind, shape: shape) }

    private struct StyledLabel: View {
        let configuration: Configuration
        let kind: Kind
        let shape: S
        @State private var hovering = false

        var body: some View {
            configuration.label
                .background(fill, in: shape)
                .contentShape(shape)
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.16), value: hovering)
                .animation(.easeOut(duration: 0.16), value: configuration.isPressed)
        }

        private var fill: Color {
            let pressed = configuration.isPressed
            switch kind {
            case .fill: return .white.opacity(pressed ? 0.17 : hovering ? 0.13 : 0.08)
            case .row: return .white.opacity(pressed || hovering ? 0.08 : 0)
            case .quiet: return Color.glanceAmber.opacity(pressed ? 0.36 : hovering ? 0.26 : 0)
            }
        }
    }
}

/// A dark-tinted glass sheet: Liquid Glass on macOS 26+, a vibrant material before it. The tint, rim and
/// specular light follow the design.
private struct GlanceSurface: ViewModifier {
    private let shape = RoundedRectangle(cornerRadius: GlanceView.radius, style: .continuous)
    private let tint = Color(hex: 0x1C1E26, opacity: 0.46)

    func body(content: Content) -> some View {
        surface(content)
            .overlay {
                LinearGradient(stops: [.init(color: .white.opacity(0.20), location: 0), .init(color: .white.opacity(0), location: 0.26),
                                       .init(color: .white.opacity(0), location: 0.78), .init(color: .white.opacity(0.07), location: 1)],
                               startPoint: UnitPoint(x: 0.1, y: 0), endPoint: UnitPoint(x: 0.9, y: 1))
                    .clipShape(shape).allowsHitTesting(false)
            }
            .overlay { shape.strokeBorder(.white.opacity(0.24), lineWidth: 1).allowsHitTesting(false) }
            .clipShape(shape)
    }

    @ViewBuilder private func surface(_ content: Content) -> some View {
        if #available(macOS 26, *) {
            content.glassEffect(.regular.tint(tint), in: shape)
        } else {
            content.background { ZStack { shape.fill(.ultraThinMaterial); shape.fill(tint) } }
        }
    }
}

private final class GlanceHostingView: NSHostingView<GlanceView> {
    // A click on the panel acts at once, even before it is key.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Non-activating, so opening it leaves the frontmost app active; it still takes key so Esc reaches it.
private final class GlancePanelWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// What the panel's placement reads from a screen, so tests can hand it any geometry.
struct ScreenGeometry: Equatable {
    var frame: NSRect
    var visibleFrame: NSRect
    /// The notch's height on a notched display, zero elsewhere.
    var safeTop: CGFloat

    init(frame: NSRect, visibleFrame: NSRect, safeTop: CGFloat = 0) {
        self.frame = frame; self.visibleFrame = visibleFrame; self.safeTop = safeTop
    }

    @MainActor init(_ screen: NSScreen) {
        self.init(frame: screen.frame, visibleFrame: screen.visibleFrame, safeTop: screen.safeAreaInsets.top)
    }
}

/// The Glance panel: a sheet that slides in from the right edge of the notch's screen.
@MainActor
final class GlanceController {
    private let model: AppModel
    let glance = GlanceModel()
    var actions = GlanceActions()
    /// Called with the new state whenever the panel opens or closes, so the notch and the droplet can fold.
    private var openObservers: [(Bool) -> Void] = []
    /// Windows whose clicks the panel leaves alone: the notch's and the droplet's, whose suns toggle it.
    private var owners: [(NSWindow) -> Bool] = []

    func onOpenChange(_ observer: @escaping (Bool) -> Void) { openObservers.append(observer) }
    func ownsClicks(_ owns: @escaping (NSWindow) -> Bool) { owners.append(owns) }
    private func openChanged(_ open: Bool) { openObservers.forEach { $0(open) } }
    private var panel: GlancePanelWindow?
    private var monitors: [Any] = []
    private var orderOut: Task<Void, Never>?

    /// False in tests: the panel is placed but never ordered on screen, so it can't take the user's keystrokes.
    private let presents: Bool

    init(model: AppModel, presents: Bool = true) { self.model = model; self.presents = presents }

    /// Set at once, unlike `glance.shown`, which waits a turn on first open so the slide has a start.
    private(set) var isOpen = false

    func toggle(on screen: NSScreen?) { isOpen ? close() : open(on: screen) }

    func open(on screen: NSScreen?) {
        guard let screen = screen ?? NSScreen.main else { return }
        open(on: ScreenGeometry(screen))
    }

    func open(on screen: ScreenGeometry) {
        guard !isOpen else { return }
        orderOut?.cancel(); orderOut = nil
        isOpen = true
        let panel = self.panel ?? makePanel()
        let wasVisible = panel.isVisible
        panel.setFrame(Self.frame(on: screen), display: true)
        model.refreshToday()
        refresh()
        glance.failure = nil
        if presents { panel.makeKeyAndOrderFront(nil) }
        if wasVisible {
            glance.shown = true
        } else {
            // One turn on screen hidden first, so the slide starts from the edge instead of appearing in place.
            DispatchQueue.main.async { [weak self] in if self?.isOpen == true { self?.glance.shown = true } }
        }
        installMonitors()
        openChanged(true)
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        glance.shown = false
        removeMonitors()
        openChanged(false)
        orderOut = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(GlanceView.slideOutDuration * 1000) + 60))
            guard let self, !Task.isCancelled else { return }
            self.panel?.orderOut(nil)
            self.orderOut = nil
        }
    }

    /// Reread the lists and follow-through; the notch's poll calls this while the panel is open.
    func refresh() {
        guard let counts = try? GlanceCounts.load(model.database()) else { return }
        if counts != glance.counts { glance.counts = counts }
    }

    /// 380 pt wide and 10 pt from the right edge, running from just below the menu bar (the notch on a
    /// notched display) down to 10 pt above the Dock or the bottom of the visible frame. The window adds
    /// room for the shadow on the left and below.
    /// Follow the notch to a new screen or new geometry while open: resolution, arrangement, the Dock, or
    /// a display chosen in the menu. Closed, the next open places it.
    func reanchor(on screen: ScreenGeometry) {
        guard isOpen, let panel else { return }
        let frame = Self.frame(on: screen)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    /// The panel's window frame, for tests.
    var panelFrame: NSRect? { panel?.frame }

    static func frame(on screen: NSScreen) -> NSRect { frame(on: ScreenGeometry(screen)) }

    static func frame(on screen: ScreenGeometry) -> NSRect {
        let menuBar = max(screen.safeTop, screen.frame.maxY - screen.visibleFrame.maxY, 24)
        let top = screen.frame.maxY - menuBar - 8
        let height = max(320, top - screen.visibleFrame.minY - GlanceView.edgeInset)
        let width = GlanceView.width + GlanceView.edgeInset + GlanceView.shadowMargin
        return NSRect(x: screen.frame.maxX - width, y: top - height - GlanceView.shadowMargin, width: width, height: height + GlanceView.shadowMargin)
    }

    /// Above the notch and the droplet: a droplet on the right edge, or an open quick capture notice in it, would otherwise cover the sheet and take its clicks.
    static let level = NSWindow.Level(rawValue: TodayNotchController.level.rawValue + 1)

    /// The panel's window level once made, for tests.
    var panelLevel: NSWindow.Level? { panel?.level }

    private func makePanel() -> GlancePanelWindow {
        let created = GlancePanelWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        created.level = Self.level
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.isOpaque = false
        created.backgroundColor = .clear
        // The SwiftUI sheet draws its own shadow; the window's would outline the transparent margin.
        created.hasShadow = false
        created.acceptsMouseMovedEvents = true
        let view = GlanceHostingView(rootView: GlanceView(model: model, glance: glance, actions: actions) { [weak self] in self?.close() })
        view.sizingOptions = []
        created.contentView = view
        panel = created
        return created
    }

    /// The sheet's rectangle in window coordinates, bottom-left origin.
    private func sheetContains(_ point: NSPoint) -> Bool {
        guard let panel else { return false }
        let bounds = NSRect(origin: .zero, size: panel.frame.size)
        let sheet = NSRect(x: bounds.maxX - GlanceView.edgeInset - GlanceView.width, y: GlanceView.shadowMargin,
                           width: GlanceView.width, height: bounds.height - GlanceView.shadowMargin)
        return sheet.contains(point)
    }

    private func installMonitors() {
        guard monitors.isEmpty else { return }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        // A click in any other app closes the panel.
        guard presents else { return }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown), handler: { [weak self] event in
            let escape = event.type == .keyDown && event.keyCode == 53
            let isKey = event.type == .keyDown, window = event.windowNumber, location = event.locationInWindow
            let swallow = MainActor.assumeIsolated { self?.handleLocal(isKey: isKey, escape: escape, window: window, location: location) ?? false }
            return swallow ? nil : event
        }) { monitors.append(local) }
    }

    /// Esc in the panel and clicks anywhere else in the app close it. Returns true to swallow the event.
    private func handleLocal(isKey: Bool, escape: Bool, window: Int, location: NSPoint) -> Bool {
        let inPanel = window == panel?.windowNumber
        if isKey {
            guard escape, inPanel else { return false }
            close()
            return true
        }
        if inPanel {
            if sheetContains(location) { return false }
            close()
            return true
        }
        if let other = NSApp.window(withWindowNumber: window), owners.contains(where: { $0(other) }) { return false }
        close()
        return false
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }
}
