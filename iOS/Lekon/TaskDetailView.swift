import SwiftUI
import LekonCore
import LekonMobile

/// One task: clarify an inbox item, or edit a clarified task. Saving makes the same store call the Mac task editor makes.
struct TaskDetailView: View {
    @Environment(LekonModel.self) private var model
    let taskID: String

    var body: some View {
        if let task = model.task(taskID) ?? (try? model.store.show(taskID).task) {
            TaskEditor(task: task)
        } else {
            ContentUnavailableView("Task not found", systemImage: "questionmark.folder", description: Text("It may have been merged or removed elsewhere."))
                .background(Theme.canvas)
        }
    }
}

private struct TaskEditor: View {
    @Environment(LekonModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let task: LekonTask
    @State private var draft: TaskDraft
    @State private var initial: TaskDraft
    @State private var error: String?

    init(task: LekonTask) {
        self.task = task
        let draft = TaskDraft(task: task)
        _draft = State(initialValue: draft)
        _initial = State(initialValue: draft)
    }

    var body: some View {
        Form {
            if let error {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.accentText) }
                    .listRowBackground(Theme.accentSoft)
                    .accessibilityIdentifier("task.error")
            }
            Section {
                TextField("Title", text: $draft.title, axis: .vertical)
                    .font(.body.weight(.medium))
                    .accessibilityIdentifier("task.title")
                TextField("Notes", text: $draft.notes, axis: .vertical).lineLimit(2...8)
                    .accessibilityIdentifier("task.notes")
            }
            .lekonRow()
            Section {
                Picker(draft.isInbox ? "What is it?" : "List", selection: $draft.status) {
                    if draft.isInbox { Text("Choose…").tag(TaskStatus?.none) }
                    ForEach(draft.statusChoices, id: \.self) { status in Label(status.label, systemImage: status.symbol).tag(TaskStatus?.some(status)) }
                }
                .accessibilityIdentifier("task.status")
                if draft.status == .waitingFor {
                    TextField("Waiting on", text: $draft.waitingOn, prompt: Text("Who have you already asked?"))
                        .accessibilityIdentifier("task.waiting")
                }
                Picker("Project", selection: $draft.project) {
                    Text("No project").tag("")
                    ForEach(model.projects) { project in Text(project.title).tag(project.id) }
                    if let archived = task.project, !model.projects.contains(where: { $0.id == archived }) { Text("Archived project").tag(archived) }
                    Text("New project…").tag(TaskDraft.newProject)
                }
                .accessibilityIdentifier("task.project")
                if draft.project == TaskDraft.newProject {
                    TextField("New project title", text: $draft.newProjectTitle)
                }
            } header: {
                if draft.isInbox { Text("Clarify").foregroundStyle(Theme.inkSoft) }
            } footer: {
                if draft.isInbox { Text("What does this mean, and what will you do next?").foregroundStyle(Theme.inkSoft) }
            }
            .lekonRow()
            Section {
                Toggle("Due date", isOn: $draft.hasDue.animation()).tint(Theme.accentFill)
                    .accessibilityIdentifier("task.due.toggle")
                if draft.hasDue {
                    DatePicker("Date", selection: $draft.dueDate, displayedComponents: draft.dueHasTime ? [.date, .hourAndMinute] : [.date])
                    Toggle("At a time", isOn: $draft.dueHasTime).tint(Theme.accentFill)
                }
                HStack {
                    Text("Estimate")
                    TextField("Minutes", text: $draft.estimate).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                    Text("min").foregroundStyle(Theme.inkSoft)
                }
            }
            .lekonRow()
            if !model.contexts.isEmpty || !archivedTags.isEmpty {
                Section("Contexts") {
                    ForEach(model.contexts) { context in
                        Toggle(context.label, isOn: tagBinding(context.id)).tint(Theme.accentFill)
                    }
                    ForEach(archivedTags, id: \.self) { id in
                        Toggle("Archived context", isOn: tagBinding(id)).tint(Theme.accentFill)
                    }
                }
                .lekonRow()
            }
            if !draft.isInbox && task.status.isActive {
                Section {
                    if task.status == .nextAction || model.isCommitted(task) {
                        Button { model.toggleCommit(task) } label: {
                            Label(model.isCommitted(task) ? "Remove from Today" : "Commit to Today", systemImage: model.isCommitted(task) ? "sun.max.trianglebadge.exclamationmark" : "sun.max")
                        }
                        .accessibilityIdentifier("task.commit")
                    }
                    Button { if model.complete(task.id) { dismiss() } } label: { Label("Complete", systemImage: "checkmark.circle") }
                        .accessibilityIdentifier("task.complete")
                }
                .tint(Theme.accentText)
                .lekonRow()
            }
            Section {} footer: {
                Text("Captured via \(Self.sourceName(task.source)) on \(task.createdAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.footnote).foregroundStyle(Theme.inkSoft)
            }
        }
        .lekonList()
        .tint(Theme.accentText)
        .navigationTitle(draft.isInbox ? "Clarify" : "Task")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(draft.isInbox ? "Clarify" : "Save", action: save)
                    .fontWeight(.semibold)
                    .disabled(draft == initial || draft.status == nil)
                    .accessibilityIdentifier("task.save")
            }
        }
        .accessibilityIdentifier("screen.task")
    }

    private var archivedTags: [String] { draft.tags.filter { id in !model.contexts.contains { $0.id == id } }.sorted() }

    private func tagBinding(_ id: String) -> Binding<Bool> {
        Binding(get: { draft.tags.contains(id) }, set: { on in if on { draft.tags.insert(id) } else { draft.tags.remove(id) } })
    }

    private func save() {
        if let message = model.save(draft) { error = message } else { dismiss() }
    }

    static func sourceName(_ source: String) -> String {
        switch source {
        case "ios_app": "iPhone"
        case "mac_app": "Mac"
        default: source
        }
    }
}
