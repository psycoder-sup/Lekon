import SwiftUI
import LekonCore
import LekonMobile

/// One task in any list: a completion ring, the title and its details, and a Today pill for next actions.
/// Swipe right to complete, swipe left to commit or uncommit. Tapping opens the task.
struct TaskRow: View {
    @Environment(LekonModel.self) private var model
    let task: LekonTask
    var showsCommit = true
    /// Off inside a project's own screen, where every row would repeat its name.
    var showsProject = true

    private var done: Bool { task.status == .done }
    private var canCommit: Bool { showsCommit && (task.status == .nextAction || model.isCommitted(task)) && !done }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // An inbox item is not clarified yet, so it cannot be completed.
            if task.status != .inbox {
                Button { model.complete(task.id) } label: { CheckCircle(done: done) }
                    .buttonStyle(.plain)
                    .disabled(done || task.status == .dropped)
                    .accessibilityLabel("Complete \(task.title)")
                    .accessibilityIdentifier("task.complete.\(task.id)")
            }
            VStack(alignment: .leading, spacing: 4) {
                    Text(task.title)
                        .font(.body.weight(.medium))
                        .strikethrough(done)
                        .foregroundStyle(done ? Theme.inkSoft : Theme.ink)
                        .multilineTextAlignment(.leading)
                    if !details.isEmpty {
                        Text(details).font(.footnote).foregroundStyle(Theme.inkSoft).lineLimit(2)
                    }
                    if !done, let carried = model.carriedFlag(for: task) {
                        IconText(text: carried, symbol: "arrow.uturn.forward")
                            .font(.footnote).foregroundStyle(Theme.accentText)
                    }
                    if let due = task.due {
                        IconText(text: DueFormat.text(due), symbol: "calendar")
                            .font(.footnote.weight(model.isMust(task) ? .semibold : .regular))
                            .foregroundStyle(model.isMust(task) ? Theme.accentText : Theme.inkSoft)
                    }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .rowLink(.task(task.id))
            .accessibilityIdentifier("task.row.\(task.id)")
            if canCommit {
                let committed = model.isCommitted(task)
                Button { model.toggleCommit(task) } label: { IconText(text: "Today", symbol: committed ? "checkmark" : "plus") }
                    .buttonStyle(PillButtonStyle(on: committed))
                    .accessibilityLabel(committed ? "Uncommit \(task.title) from today" : "Commit \(task.title) to today")
                    .accessibilityIdentifier("task.commit.\(task.id)")
            }
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if !done && task.status != .dropped && task.status != .inbox {
                Button { model.complete(task.id) } label: { Label("Complete", systemImage: "checkmark") }.tint(Theme.accentFill)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if canCommit {
                if model.isCommitted(task) {
                    Button { model.uncommit(task.id) } label: { Label("Uncommit", systemImage: "sun.max.trianglebadge.exclamationmark") }.tint(Theme.inkSoft)
                } else {
                    Button { model.commit(task.id) } label: { Label("Today", systemImage: "sun.max") }.tint(Theme.accentFill)
                }
            }
        }
        .lekonRow()
    }

    private var details: String {
        var parts: [String] = []
        if showsProject, let project = model.projectTitle(task.project) { parts.append(project) }
        if let waiting = task.waitingOn { parts.append("Waiting on \(waiting)") }
        if let estimate = task.estimateMinutes { parts.append("\(estimate) min") }
        parts += task.tags.map(model.contextLabel)
        return parts.joined(separator: " · ")
    }
}

struct CheckCircle: View {
    let done: Bool
    var body: some View {
        ZStack {
            Circle().fill(done ? Theme.accentFill : Color.clear)
            Circle().strokeBorder(done ? Theme.accentFill : Theme.check, lineWidth: 1.6)
            if done { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.onAccent) }
        }
        .frame(width: 24, height: 24)
        .padding(.top, 1)
        .contentShape(Circle().inset(by: -10))
    }
}

enum DueFormat {
    static func text(_ due: Due) -> String {
        if let day = due.day, let date = try? DateResolver().date(day) {
            return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        }
        guard let instant = due.instant else { return "" }
        return instant.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
    }
}

/// Where a list row navigates. Every tab's stack resolves these the same way.
enum Route: Hashable {
    case task(String)
    case project(String)
}

struct RouteDestinations: ViewModifier {
    func body(content: Content) -> some View {
        content.navigationDestination(for: Route.self) { route in
            switch route {
            case .task(let id): TaskDetailView(taskID: id)
            case .project(let id): ProjectDetailView(projectID: id)
            }
        }
    }
}

extension View {
    /// Opens a route when the content is tapped, without the disclosure chevron a visible NavigationLink draws, so a row's trailing pill sits at its edge.
    func rowLink(_ route: Route) -> some View {
        contentShape(Rectangle()).background(NavigationLink(value: route) { EmptyView() }.opacity(0))
    }

    func lekonRoutes() -> some View { modifier(RouteDestinations()) }
}

struct EmptyRow: View {
    let text: String
    var body: some View {
        Text(text).font(.subheadline).foregroundStyle(Theme.inkSoft).lekonRow()
    }
}
