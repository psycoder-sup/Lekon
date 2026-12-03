import SwiftUI
import AppKit
import Combine
import LekonCore

private enum Destination: Hashable {
    case today, status(TaskStatus), search, projects, contexts, project(String), context(String)
}

private struct EditedTask: Identifiable {
    let task: LekonTask
    let proposal: Proposal?
    var id: String { task.id }
}

struct MainView: View {
    @ObservedObject var model: AppModel
    @State private var destination: Destination? = .today
    @State private var editedTask: EditedTask?
    @State private var showCapture = false
    @State private var search = ""
    @StateObject private var feedback = FeedbackAvailability()
    /// Holds the `gh` it opened with, so a recheck while the form is open cannot empty it.
    @State private var feedbackForm: (github: GitHubCLI, snapshot: FeedbackSnapshot)?
    @FocusState private var sidebarFocused: Bool
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationTitle("Lekon")
                .navigationSplitViewColumnWidth(min: 210, ideal: 230)
        } detail: {
            VStack(spacing: 0) {
                if let error = model.error {
                    Banner {
                        HStack(alignment: .top) {
                            Image(systemName: "exclamationmark.triangle")
                            Text(error).textSelection(.enabled)
                            Spacer()
                            Button("Retry") { model.reload() }.buttonStyle(PillButtonStyle())
                            Button { model.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                        }
                    }.padding(.horizontal, 32).padding(.top, 8)
                }
                detail
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.canvas)
            .foregroundStyle(Theme.ink)
            .hidingToolbarTitle()
            .toolbarBackground(Theme.canvas, for: .windowToolbar)
            .toolbar {
                if #available(macOS 26, *) { ToolbarSpacer(.flexible) }
                ToolbarItem { Button { showCapture = true } label: { Label("Capture", systemImage: "plus").labelStyle(.titleAndIcon) }.help("Capture to Inbox (⌘N)") }
                ToolbarItem { Button { model.reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") } }
                if let github = feedback.github {
                    ToolbarItem {
                        Button { openFeedback(github) } label: { Label("Send Feedback", systemImage: "exclamationmark.bubble") }
                            .help("Send feedback as a GitHub issue")
                            .accessibilityIdentifier("toolbar.feedback")
                    }
                }
            }
        }
        .tint(Theme.accentFill)
        .sheet(item: $editedTask) { edited in TaskEditor(model: model, task: edited.task, proposal: edited.proposal) }
        .sheet(isPresented: Binding(get: { feedbackForm != nil }, set: { if !$0 { feedbackForm = nil } })) {
            if let form = feedbackForm { FeedbackView(github: form.github, snapshot: form.snapshot) { feedbackForm = nil } }
        }
        .sheet(isPresented: $showCapture) { CaptureView(model: model) { showCapture = false }.padding(24).frame(width: 470) }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: .e2eNavigate)) { note in
            guard let name = note.userInfo?["destination"] as? String else { return }
            navigate(to: name)
        }
        #endif
        .onAppear(perform: takeRequestedDestination)
        .onChange(of: model.requestedDestination) { takeRequestedDestination() }
        .onAppear(perform: takeRequestedEdit)
        .onChange(of: model.requestedEdit) { takeRequestedEdit() }
        .onReceive(timer) { _ in if NSApp.isActive { model.reload() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.reload(); feedback.refresh() }
        .onAppear { feedback.refresh() }
    }

    /// The window is captured before the sheet covers it. A click makes it key; the lookup by id covers an e2e instance that never activates.
    private func openFeedback(_ github: GitHubCLI) {
        let window = NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible && $0.identifier?.rawValue.hasPrefix(LekonApplication.mainWindowID + "-") == true }
        feedbackForm = (github, .capture(model: model, screen: screenName, window: window))
    }

    /// Names the view, never the user's own project or context titles, since the issue is public.
    private var screenName: String {
        let view = switch destination ?? .today {
        case .today: "Today"
        case .status(let status): "List: \(status.label)"
        case .search: "Search"
        case .projects: "Manage projects"
        case .contexts: "Manage contexts"
        case .project: "Project"
        case .context: "Context"
        }
        return editedTask == nil ? view : view + ", task editor open"
    }

    private var sidebarEntries: [SidebarEntry] {
        var entries = [SidebarEntry(.today, "Today", "sun.max", id: "sidebar.today", count: model.today?.remaining)]
        entries += TaskStatus.allCases.map { status in
            SidebarEntry(.status(status), status.label, status.symbol, id: "sidebar.\(status.rawValue)", count: model.tasks.filter { $0.status == status }.count, section: status == TaskStatus.allCases.first ? "Lists" : nil)
        }
        entries.append(SidebarEntry(.search, "Search", "magnifyingglass", id: "sidebar.search"))
        entries.append(SidebarEntry(.projects, "Manage projects", "folder.badge.gearshape", id: "sidebar.projects", section: "Projects"))
        entries += model.projects.map { SidebarEntry(.project($0.id), $0.title, "folder", id: "sidebar.project.\($0.id)") }
        entries.append(SidebarEntry(.contexts, "Manage contexts", "tag", id: "sidebar.contexts", section: "Contexts"))
        entries += model.contexts.map { SidebarEntry(.context($0.id), $0.label, "tag", id: "sidebar.context.\($0.id)") }
        return entries
    }

    /// A scroll view whose top edge touches the title bar is stretched under it and given the title bar as an AppKit content inset.
    /// macOS 27 applies that inset twice in the sidebar, once to the clip view's frame and once to its bounds, so the rows drew a title bar
    /// below where SwiftUI hit-tests them. The top spacer keeps the scroll view off that edge, so it never gets an inset.
    private var sidebar: some View {
        let entries = sidebarEntries
        return VStack(spacing: 0) {
            Color.clear.frame(height: 6)
            sidebarList(entries)
            Text("Quick capture  ⌘⇧L").font(.system(size: 11)).foregroundStyle(Theme.inkSoft).padding()
        }
        .background(Theme.sidebar)
    }

    private func sidebarList(_ entries: [SidebarEntry]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(entries, id: \.id) { entry in
                        if let section = entry.section {
                            Text(section).font(.system(size: 11, weight: .semibold)).tracking(0.22).foregroundStyle(Theme.inkSoft)
                                .padding(.horizontal, 10).padding(.top, 16).padding(.bottom, 4)
                        }
                        SidebarRow(entry: entry, selected: (destination ?? .today) == entry.destination) {
                            destination = entry.destination
                            sidebarFocused = true
                        }.id(entry.id)
                    }
                }.padding(.horizontal, 10).padding(.bottom, 6)
            }
            .onChange(of: destination) {
                guard let id = entries.first(where: { $0.destination == (destination ?? .today) })?.id else { return }
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) }
            }
        }
        .focusable()
        .focused($sidebarFocused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            let order = entries.map(\.destination)
            guard let index = order.firstIndex(of: destination ?? .today) else { return }
            switch direction {
            case .up: destination = order[max(index - 1, 0)]
            case .down: destination = order[min(index + 1, order.count - 1)]
            default: break
            }
        }
    }

    private func navigate(to name: String) {
        switch name {
        case "today": destination = .today
        case "search": destination = .search
        case "projects": destination = .projects
        case "contexts": destination = .contexts
        default: if let status = TaskStatus(rawValue: name) { destination = .status(status) }
        }
    }

    private func takeRequestedEdit() {
        guard let id = model.requestedEdit else { return }
        model.requestedEdit = nil
        guard let task = model.tasks.first(where: { $0.id == id }) else { return }
        editedTask = EditedTask(task: task, proposal: model.proposals[id])
    }

    private func takeRequestedDestination() {
        guard let name = model.requestedDestination else { return }
        model.requestedDestination = nil
        navigate(to: name)
    }

    @ViewBuilder private var detail: some View {
        switch destination ?? .today {
        case .today: todayView
        case .status(let status): taskList(model.tasks.filter { $0.status == status }, title: status.label)
        case .search:
            taskList(search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : model.tasks.filter { $0.title.localizedCaseInsensitiveContains(search) || ($0.notes?.localizedCaseInsensitiveContains(search) ?? false) }, title: "Search") {
                ThemedField(placeholder: "Search titles and notes", text: $search)
            }
        case .projects: ReferenceManager(model: model, kind: .projects)
        case .contexts: ReferenceManager(model: model, kind: .contexts)
        case .project(let id): projectView(id)
        case .context(let id): taskList(model.tasks.filter { $0.tags.contains(id) && $0.status.isActive }, title: model.contexts.first { $0.id == id }?.label ?? "Context")
        }
    }

    private func projectView(_ id: String) -> some View {
        let tasks = model.tasks.filter { $0.project == id && $0.status.isActive }
        return taskList(tasks, title: model.projectTitle(id) ?? "Project") {
            if !tasks.contains(where: { $0.status == .nextAction }) {
                Banner { Label("No next action. Choose a concrete next action to move this project forward.", systemImage: "exclamationmark.circle") }
            }
        }
    }

    private var todayView: some View {
        page {
            PageTitle(title: "Today", aside: model.today.map { "\($0.committedDone) of \($0.committedTotal) commitments done" })
            Text(Date.now.formatted(date: .complete, time: .omitted)).foregroundStyle(Theme.inkSoft).padding(.top, 4).padding(.bottom, 22)
            VStack(alignment: .leading, spacing: 26) {
                band("Must", subtitle: "Due today and overdue", tasks: model.today?.must ?? [], empty: "Nothing due. You have room to choose.") { EmptyView() }
                band("Committed", subtitle: "What you chose for today", tasks: model.today?.committed ?? [], empty: "Choose a next action and commit it to today.") { EmptyView() }
                band("Available", subtitle: "Next actions you can choose now", tasks: model.today?.available ?? [], empty: "No available next actions in these contexts.") {
                    Menu {
                        Button("All contexts") { model.availableContexts = [] }
                        ForEach(model.contexts) { context in
                            Toggle(context.label, isOn: Binding(get: { model.availableContexts.contains(context.id) }, set: { enabled in
                                if enabled { model.availableContexts.insert(context.id) } else { model.availableContexts.remove(context.id) }
                            }))
                        }
                    } label: { Label(model.availableContexts.isEmpty ? "All contexts" : "\(model.availableContexts.count) contexts", systemImage: "line.3.horizontal.decrease.circle") }
                        .menuStyle(.borderlessButton).fixedSize().tint(Theme.inkSoft)
                }
            }
        }.navigationTitle("Today")
    }

    private func page<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 32).padding(.top, 8).padding(.bottom, 40)
        }
    }

    private func band<Trailing: View>(_ title: String, subtitle: String, tasks: [LekonTask], empty: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title).font(.system(size: 17, weight: .bold))
                Spacer()
                trailing()
            }
            Text(subtitle).foregroundStyle(Theme.inkSoft).padding(.top, 2).padding(.bottom, 10)
            taskRows(tasks, empty: empty)
        }
    }

    private func taskList(_ tasks: [LekonTask], title: String) -> some View {
        taskList(tasks, title: title) { EmptyView() }
    }

    private func taskList<Top: View>(_ tasks: [LekonTask], title: String, @ViewBuilder top: () -> Top) -> some View {
        page {
            PageTitle(title: title, aside: "\(tasks.count)").padding(.bottom, 26)
            VStack(alignment: .leading, spacing: 14) {
                top()
                taskRows(tasks, empty: title == "Inbox" ? "Your inbox is clear. Capture an idea with ⌘⇧L." : "No tasks here.")
            }
        }.navigationTitle(title)
    }

    private func clarifyProposal(for task: LekonTask) -> Proposal? {
        guard task.status == .inbox, let proposal = model.proposals[task.id], case .clarify = proposal.body else { return nil }
        return proposal
    }

    @ViewBuilder private func proposalLines(_ proposal: Proposal, for task: LekonTask) -> some View {
        switch proposal.body {
        case .clarify(let value):
            VStack(alignment: .leading, spacing: 2) {
                Label(value.title, systemImage: "sparkles").font(.callout).foregroundStyle(Theme.accentText).accessibilityLabel(value.title).accessibilityIdentifier("inbox.suggestion.title.\(task.id)")
                Text(ProposalSummary.line(for: value, projects: model.projects, contexts: model.contexts)).font(.system(size: 11.5)).foregroundStyle(Theme.inkSoft).accessibilityIdentifier("inbox.suggestion.summary.\(task.id)")
            }
        case .question(let question):
            Label(question, systemImage: "questionmark.bubble").font(.callout).foregroundStyle(Theme.accentText).accessibilityLabel(question).accessibilityIdentifier("inbox.suggestion.question.\(task.id)")
        }
    }

    @ViewBuilder private func taskRows(_ tasks: [LekonTask], empty: String) -> some View {
        if tasks.isEmpty { Text(empty).foregroundStyle(Theme.inkSoft).padding(.vertical, 10) }
        VStack(spacing: 8) {
            ForEach(tasks) { task in taskRow(task) }
        }
    }

    private func taskRow(_ task: LekonTask) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Button { model.perform { _ = try $0.complete(task.id) } } label: {
                CheckCircle(done: task.status == .done)
            }.buttonStyle(.plain).accessibilityLabel("Complete \(task.title)").disabled(task.status == .done || task.status == .dropped).help("Complete task")
            VStack(alignment: .leading, spacing: 6) {
                Button { editedTask = EditedTask(task: task, proposal: clarifyProposal(for: task)) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(task.title).fontWeight(.medium).strikethrough(task.status == .done).foregroundStyle(task.status == .done ? Theme.inkSoft : Theme.ink)
                        HStack(spacing: 10) {
                            if let carried = carriedFlag(task) {
                                Label(carried, systemImage: "arrow.uturn.forward").labelStyle(MetaLabelStyle()).foregroundStyle(Theme.accentText).fontWeight(.medium)
                            }
                            if let project = model.projectTitle(task.project) { Text(project) }
                            if let waiting = task.waitingOn { Text("Waiting on \(waiting)") }
                            if task.due != nil { Text("Due \(dueText(task.due))").foregroundStyle(isMust(task) ? Theme.accentText : Theme.inkSoft) }
                            if let estimate = task.estimateMinutes { Text("\(estimate) min") }
                            ForEach(task.tags, id: \.self) { id in Text(model.contexts.first { $0.id == id }?.label ?? "Archived context") }
                        }.font(.system(size: 11.5)).foregroundStyle(Theme.inkSoft)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Open \(task.title)").accessibilityIdentifier("\(task.status == .inbox ? "inbox" : "task").row.\(task.id)")
                // Outside the button so each stays its own accessible element instead of folding into "Open <title>".
                if task.status == .inbox, let proposal = model.proposals[task.id] { proposalLines(proposal, for: task) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                if task.status == .inbox {
                    if let proposal = model.proposals[task.id] {
                        if case .clarify = proposal.body {
                            Button("Accept") { model.accept(proposal) }.buttonStyle(PillButtonStyle(on: true)).accessibilityLabel("Accept suggestion for \(task.title)").accessibilityIdentifier("inbox.accept.\(task.id)")
                        }
                        Button("Dismiss") { model.dismiss(proposal) }.buttonStyle(PillButtonStyle()).accessibilityLabel("Dismiss suggestion for \(task.title)").accessibilityIdentifier("inbox.dismiss.\(task.id)")
                    }
                    Button("Clarify") { editedTask = EditedTask(task: task, proposal: clarifyProposal(for: task)) }.buttonStyle(PillButtonStyle()).accessibilityLabel("Clarify \(task.title)").accessibilityIdentifier("inbox.clarify.\(task.id)")
                } else if task.status == .nextAction || model.isCommitted(task) {
                    let committed = model.isCommitted(task)
                    Button(committed ? "Uncommit" : "Today") {
                        model.perform { store in _ = try committed ? store.uncommitToday(task.id) : store.commitToday(task.id) }
                    }.buttonStyle(PillButtonStyle(on: committed)).accessibilityLabel(committed ? "Uncommit \(task.title) from today" : "Commit \(task.title) to today").disabled(task.status == .done && !committed)
                }
            }
        }.cardRow()
    }

    private func isMust(_ task: LekonTask) -> Bool {
        model.today?.must.contains { $0.id == task.id } ?? false
    }

    /// Only an unfinished row in Committed carries the flag, wherever else the task is listed.
    private func carriedFlag(_ task: LekonTask) -> String? {
        guard task.status == .nextAction, let item = model.carried[task.id], model.today?.committed.contains(where: { $0.id == task.id }) == true else { return nil }
        return CarriedFlag.text(item)
    }
}

/// A small icon tight against its text, sized to the row's meta line.
private struct MetaLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.font(.system(size: 10, weight: .semibold)); configuration.title }
    }
}

private struct SidebarEntry {
    let destination: Destination
    let title: String
    let symbol: String
    let id: String
    var count: Int?
    var section: String?

    init(_ destination: Destination, _ title: String, _ symbol: String, id: String, count: Int? = nil, section: String? = nil) {
        self.destination = destination; self.title = title; self.symbol = symbol; self.id = id; self.count = count; self.section = section
    }
}

private struct SidebarRow: View {
    let entry: SidebarEntry
    let selected: Bool
    let select: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: select) {
            HStack(spacing: 8) {
                Image(systemName: entry.symbol).frame(width: 16).opacity(selected ? 1 : 0.85).accessibilityHidden(true)
                Text(entry.title).lineLimit(1)
                Spacer(minLength: 4)
                if let count = entry.count { Text("\(count)").monospacedDigit().foregroundStyle(selected ? Theme.onAccent : Theme.inkSoft) }
            }
            .foregroundStyle(selected ? Theme.onAccent : Theme.ink)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Theme.accentFill : hovering ? Theme.hover : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(entry.id)
    }
}

private struct CheckCircle: View {
    let done: Bool
    @State private var hovering = false

    var body: some View {
        ZStack {
            Circle().fill(done ? Theme.accentFill : hovering ? Theme.accentSoft : Color.clear)
            Circle().strokeBorder(done || hovering ? Theme.accentFill : Theme.check, lineWidth: 1.6)
            if done { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.onAccent) }
        }
        .frame(width: 20, height: 20).padding(.top, 1)
        .contentShape(Circle())
        .onHover { hovering = $0 && !done }
    }
}

private struct ThemedField: View {
    let placeholder: String
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain).focused($focused)
            .padding(.horizontal, 9).padding(.vertical, 7)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? Theme.accentFill : Theme.line))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.accentFill.opacity(focused ? 0.35 : 0), lineWidth: 4).padding(-2))
    }
}
