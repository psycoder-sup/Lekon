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
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationSplitView {
            List(selection: $destination) {
                Label("Today", systemImage: "sun.max").accessibilityIdentifier("sidebar.today").tag(Destination.today)
                Section("Lists") {
                    ForEach(TaskStatus.allCases, id: \.self) { status in
                        HStack {
                            Label(status.label, systemImage: status.symbol)
                            Spacer()
                            Text("\(model.tasks.filter { $0.status == status }.count)").foregroundStyle(.secondary)
                        }.accessibilityIdentifier("sidebar.\(status.rawValue)").tag(Destination.status(status))
                    }
                    Label("Search", systemImage: "magnifyingglass").accessibilityIdentifier("sidebar.search").tag(Destination.search)
                }
                Section("Projects") {
                    Label("Manage projects", systemImage: "folder.badge.gearshape").accessibilityIdentifier("sidebar.projects").tag(Destination.projects)
                    ForEach(model.projects) { project in
                        Label(project.title, systemImage: "folder").accessibilityIdentifier("sidebar.project.\(project.id)").tag(Destination.project(project.id))
                    }
                }
                Section("Contexts") {
                    Label("Manage contexts", systemImage: "tag").accessibilityIdentifier("sidebar.contexts").tag(Destination.contexts)
                    ForEach(model.contexts) { context in
                        Label(context.label, systemImage: "tag").accessibilityIdentifier("sidebar.context.\(context.id)").tag(Destination.context(context.id))
                    }
                }
            }
            .navigationTitle("Lekon")
            .navigationSplitViewColumnWidth(min: 210, ideal: 240)
            .safeAreaInset(edge: .bottom) {
                Text("Quick capture  ⌘⇧L").font(.caption).foregroundStyle(.secondary).padding()
            }
        } detail: {
            VStack(spacing: 0) {
                if let error = model.error {
                    HStack(alignment: .top) {
                        Image(systemName: "exclamationmark.triangle")
                        Text(error).textSelection(.enabled)
                        Spacer()
                        Button("Retry") { model.reload() }
                        Button { model.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                    }.padding().background(Color.orange.opacity(0.12))
                }
                detail
            }
            .toolbar {
                ToolbarItem { Button { showCapture = true } label: { Label("Capture", systemImage: "plus") }.help("Capture to Inbox (⌘N)") }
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

    private func navigate(to name: String) {
        switch name {
        case "today": destination = .today
        case "search": destination = .search
        case "projects": destination = .projects
        case "contexts": destination = .contexts
        default: if let status = TaskStatus(rawValue: name) { destination = .status(status) }
        }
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
            VStack {
                TextField("Search titles and notes", text: $search).textFieldStyle(.roundedBorder).padding()
                taskList(search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : model.tasks.filter { $0.title.localizedCaseInsensitiveContains(search) || ($0.notes?.localizedCaseInsensitiveContains(search) ?? false) }, title: "Search")
            }
        case .projects: ReferenceManager(model: model, kind: .projects)
        case .contexts: ReferenceManager(model: model, kind: .contexts)
        case .project(let id): projectView(id)
        case .context(let id): taskList(model.tasks.filter { $0.tags.contains(id) && $0.status.isActive }, title: model.contexts.first { $0.id == id }?.label ?? "Context")
        }
    }

    private func projectView(_ id: String) -> some View {
        let tasks = model.tasks.filter { $0.project == id && $0.status.isActive }
        return VStack(alignment: .leading, spacing: 0) {
            if !tasks.contains(where: { $0.status == .nextAction }) {
                Label("No next action. Choose a concrete next action to move this project forward.", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange).padding().frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.08))
            }
            taskList(tasks, title: model.projectTitle(id) ?? "Project")
        }
    }

    private var todayView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Today").font(.largeTitle.bold())
                    Spacer()
                    if let snapshot = model.today { Text("\(snapshot.committedDone) of \(snapshot.committedTotal) commitments done").foregroundStyle(.secondary) }
                }
                Text(Date.now.formatted(date: .complete, time: .omitted)).foregroundStyle(.secondary)
                band("Must", subtitle: "Due today and overdue", tasks: model.today?.must ?? [], symbol: "calendar.badge.exclamationmark", empty: "Nothing due. You have room to choose.")
                band("Committed", subtitle: "What you chose for today", tasks: model.today?.committed ?? [], symbol: "star", empty: "Choose a next action and commit it to today.")
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("Available", systemImage: "arrow.right.circle").font(.title2.bold())
                        Spacer()
                        Menu {
                            Button("All contexts") { model.availableContexts = [] }
                            ForEach(model.contexts) { context in
                                Toggle(context.label, isOn: Binding(get: { model.availableContexts.contains(context.id) }, set: { enabled in
                                    if enabled { model.availableContexts.insert(context.id) } else { model.availableContexts.remove(context.id) }
                                }))
                            }
                        } label: { Label(model.availableContexts.isEmpty ? "All contexts" : "\(model.availableContexts.count) contexts", systemImage: "line.3.horizontal.decrease.circle") }
                    }
                    Text("Next actions you can choose now").font(.subheadline).foregroundStyle(.secondary)
                    taskRows(model.today?.available ?? [], empty: "No available next actions in these contexts.")
                }
            }.padding(28)
        }.navigationTitle("Today")
    }

    private func band(_ title: String, subtitle: String, tasks: [LekonTask], symbol: String, empty: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol).font(.title2.bold())
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            taskRows(tasks, empty: empty)
        }
    }

    private func taskList(_ tasks: [LekonTask], title: String) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack { Text(title).font(.largeTitle.bold()); Spacer(); Text("\(tasks.count)").foregroundStyle(.secondary) }.padding(.bottom, 12)
                taskRows(tasks, empty: title == "Inbox" ? "Your inbox is clear. Capture an idea with ⌘⇧L." : "No tasks here.")
            }.padding(28)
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
                Label(value.title, systemImage: "sparkles").font(.callout).foregroundStyle(Color.accentColor).accessibilityLabel(value.title).accessibilityIdentifier("inbox.suggestion.title.\(task.id)")
                Text(ProposalSummary.line(for: value, projects: model.projects, contexts: model.contexts)).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("inbox.suggestion.summary.\(task.id)")
            }
        case .question(let question):
            Label(question, systemImage: "questionmark.bubble").font(.callout).foregroundStyle(Color.accentColor).accessibilityLabel(question).accessibilityIdentifier("inbox.suggestion.question.\(task.id)")
        }
    }

    @ViewBuilder private func taskRows(_ tasks: [LekonTask], empty: String) -> some View {
        if tasks.isEmpty { Text(empty).foregroundStyle(.secondary).padding(.vertical, 14) }
        ForEach(tasks) { task in
            HStack(alignment: .top, spacing: 12) {
                Button { model.perform { _ = try $0.complete(task.id) } } label: {
                    Image(systemName: task.status == .done ? "checkmark.circle.fill" : "circle").font(.title3)
                }.buttonStyle(.plain).accessibilityLabel("Complete \(task.title)").disabled(task.status == .done || task.status == .dropped).help("Complete task")
                VStack(alignment: .leading, spacing: 6) {
                    Button { editedTask = EditedTask(task: task, proposal: clarifyProposal(for: task)) } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(task.title).font(.body.weight(.medium)).strikethrough(task.status == .done).foregroundStyle(.primary)
                            HStack(spacing: 10) {
                                if let project = model.projectTitle(task.project) { Text(project) }
                                if let waiting = task.waitingOn { Text("Waiting on \(waiting)") }
                                if task.due != nil { Text(dueText(task.due)) }
                                if let estimate = task.estimateMinutes { Text("\(estimate) min") }
                                ForEach(task.tags, id: \.self) { id in Text(model.contexts.first { $0.id == id }?.label ?? "Archived context") }
                            }.font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Open \(task.title)").accessibilityIdentifier("\(task.status == .inbox ? "inbox" : "task").row.\(task.id)")
                    // Outside the button so each stays its own accessible element instead of folding into "Open <title>".
                    if task.status == .inbox, let proposal = model.proposals[task.id] { proposalLines(proposal, for: task) }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if task.status == .inbox {
                    if let proposal = model.proposals[task.id] {
                        if case .clarify = proposal.body {
                            Button("Accept") { model.accept(proposal) }.accessibilityLabel("Accept suggestion for \(task.title)").accessibilityIdentifier("inbox.accept.\(task.id)")
                        }
                        Button("Dismiss") { model.dismiss(proposal) }.accessibilityLabel("Dismiss suggestion for \(task.title)").accessibilityIdentifier("inbox.dismiss.\(task.id)")
                    }
                    Button("Clarify") { editedTask = EditedTask(task: task, proposal: clarifyProposal(for: task)) }.accessibilityLabel("Clarify \(task.title)").accessibilityIdentifier("inbox.clarify.\(task.id)")
                } else if task.status == .nextAction || model.isCommitted(task) {
                    let committed = model.isCommitted(task)
                    Button(committed ? "Uncommit" : "Today") {
                        model.perform { store in _ = try committed ? store.uncommitToday(task.id) : store.commitToday(task.id) }
                    }.accessibilityLabel(committed ? "Uncommit \(task.title) from today" : "Commit \(task.title) to today").disabled(task.status == .done && !committed)
                }
            }.padding(12).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 9))
        }
    }
}
