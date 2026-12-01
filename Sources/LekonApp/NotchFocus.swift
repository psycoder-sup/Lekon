import SwiftUI
import LekonCore

/// Open projects and the tasks the switcher counts, read when the notch expands and on its poll while open.
struct NotchProjects: Equatable, Sendable {
    var projects: [Project] = []
    /// Next actions, waiting and scheduled tasks. Nothing else shows in the switcher.
    var tasks: [LekonTask] = []

    nonisolated static func load(_ store: LekonStore) throws -> NotchProjects {
        var tasks: [LekonTask] = []
        for status in [TaskStatus.nextAction, .waitingFor, .scheduled] {
            var query = TaskQuery(status: status, limit: 500)
            repeat {
                let page = try store.list(query)
                tasks.append(contentsOf: page.items)
                query.cursor = page.nextCursor
            } while query.cursor != nil
        }
        return NotchProjects(projects: try store.projects(), tasks: tasks)
    }
}

/// What the expanded notch shows for the focused project. The collapsed notch ignores focus.
struct NotchFocus: Equatable {
    struct Chip: Identifiable, Equatable {
        /// Nil is the All chip.
        var project: Project?
        var nextActions: Int
        /// The project's slot in `ProjectMark`; unused on the All chip.
        var mark = 0
        var id: String { project?.id ?? "" }
        /// Same rule as `review().stalledProjects`: an open project with no next action.
        var stalled: Bool { project != nil && nextActions == 0 }
    }

    static let shownNextActions = 3
    /// The UserDefaults key for the focused project's id. Empty means All.
    static let key = "todayNotchFocusProject"

    var chips: [Chip]
    /// Nil when All is focused, or when the saved id no longer names an open project.
    var project: Project?
    var today: [LekonTask] = []
    var next: [LekonTask] = []
    var moreNext = 0
    var waiting = 0
    var scheduled = 0

    init(_ loaded: NotchProjects, today snapshot: TodaySnapshot?, focus: String) {
        let next = loaded.tasks.filter { $0.status == .nextAction }
        let marks = ProjectMark.slots(for: loaded.projects.map(\.id))
        chips = [Chip(project: nil, nextActions: next.count)]
            + loaded.projects.map { project in Chip(project: project, nextActions: next.count { $0.project == project.id }, mark: marks[project.id] ?? 0) }
        project = loaded.projects.first { $0.id == focus }
        guard let id = project?.id else { return }
        today = ((snapshot?.must ?? []) + (snapshot?.committed ?? [])).filter { $0.project == id }
        // A next action already in Today shows once, under Today.
        let inToday = Set(today.map(\.id))
        let mine = next.filter { $0.project == id && !inToday.contains($0.id) }
        self.next = Array(mine.prefix(Self.shownNextActions))
        moreNext = max(0, mine.count - Self.shownNextActions)
        waiting = loaded.tasks.count { $0.project == id && $0.status == .waitingFor }
        scheduled = loaded.tasks.count { $0.project == id && $0.status == .scheduled }
    }

    var remaining: Int { today.count { $0.status != .done } }
}

/// A project's mark: one of the app icon's shapes in one of its colours. A stable hash of the id picks it,
/// so a project keeps its mark across launches without storing one.
struct ProjectMark: View {
    enum Shape: CaseIterable { case circle, square, triangle, half, diamond }

    /// Every colour reads on the black notch and on the selected chip's parchment.
    static let colors: [Color] = [0xD2713F, 0x7FA68A, 0xD9A84E, 0x8593C2, 0xB08562].map { Color(hex: $0) }
    static let stalledText = Color(hex: 0xE89A6C)

    let slot: Int
    var size: CGFloat = 8

    static var slotCount: Int { Shape.allCases.count * colors.count }

    /// FNV-1a over the id's UTF-8, because `hashValue` changes every launch.
    static func slot(for id: String) -> Int {
        let hash = id.utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
        return Int(hash % UInt64(slotCount))
    }

    /// Each id's hashed slot, moved on to the next free one when another open project holds it, so marks in
    /// the switcher never repeat until all 25 are used. The step changes both shape and colour.
    static func slots(for ids: [String]) -> [String: Int] {
        var taken = Set<Int>(), slots: [String: Int] = [:]
        for id in ids.sorted() {
            var slot = slot(for: id)
            while taken.count < slotCount && taken.contains(slot) { slot = (slot + 6) % slotCount }
            taken.insert(slot)
            slots[id] = slot
        }
        return slots
    }

    var body: some View {
        let color = Self.colors[slot % Self.colors.count]
        Group {
            switch Shape.allCases[slot / Self.colors.count] {
            case .circle: Circle().fill(color)
            case .square: RoundedRectangle(cornerRadius: size * 0.22).fill(color)
            case .triangle: MarkPath { r, p in p.move(to: CGPoint(x: r.midX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX, y: r.maxY)); p.addLine(to: CGPoint(x: r.minX, y: r.maxY)) }.fill(color)
            case .half: MarkPath { r, p in p.addArc(center: CGPoint(x: r.midX, y: r.maxY - r.height * 0.25), radius: r.width / 2, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false) }.fill(color)
            case .diamond: MarkPath { r, p in p.move(to: CGPoint(x: r.midX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX, y: r.midY)); p.addLine(to: CGPoint(x: r.midX, y: r.maxY)); p.addLine(to: CGPoint(x: r.minX, y: r.midY)) }.fill(color)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct MarkPath: SwiftUI.Shape {
    var draw: @Sendable (CGRect, inout Path) -> Void
    func path(in rect: CGRect) -> Path { var path = Path(); draw(rect, &path); path.closeSubpath(); return path }
}

/// All, then one chip per open project. The focused project's chip carries its name; the rest show only
/// their mark and next-action count, so five projects still fit the notch's width.
struct NotchProjectSwitcher: View {
    static let height: CGFloat = 32
    let focus: NotchFocus
    @Binding var selection: String

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(focus.chips) { chip in
                    let selected = chip.project?.id == focus.project?.id
                    Button { selection = chip.id } label: { label(chip, selected: selected) }
                        .buttonStyle(.plain)
                        .help(chip.project?.title ?? "All projects")
                        .accessibilityLabel("\(chip.project?.title ?? "All"), \(chip.nextActions) next actions")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("notch.project.\(chip.project?.id ?? "all")")
                }
            }
        }
        .scrollIndicators(.never)
        .font(.system(size: 12).monospacedDigit())
        .frame(height: Self.height)
        .padding(.horizontal, 14)
    }

    private func label(_ chip: NotchFocus.Chip, selected: Bool) -> some View {
        HStack(spacing: 5) {
            if let project = chip.project {
                ProjectMark(slot: chip.mark)
                if selected { Text(project.title).fontWeight(.semibold).lineLimit(1).frame(maxWidth: 160) }
            } else {
                Text("All").fontWeight(.semibold)
            }
            Text("\(chip.nextActions)")
                .foregroundStyle(selected ? AnyShapeStyle(Color.black.opacity(0.55)) : chip.stalled ? AnyShapeStyle(ProjectMark.stalledText) : AnyShapeStyle(.secondary))
        }
        .foregroundStyle(selected ? Color.black : Color.primary)
        .padding(.horizontal, 9).frame(height: 24)
        .background(selected ? Color(hex: 0xF4EAD3) : Color.white.opacity(0.08), in: Capsule())
        .contentShape(Capsule())
    }
}
