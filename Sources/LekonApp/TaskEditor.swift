import SwiftUI
import LekonCore

struct TaskEditor: View {
    @ObservedObject var model: AppModel
    let task: LekonTask
    let proposal: Proposal?
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ClarifyDraft
    @State private var error: String?

    init(model: AppModel, task: LekonTask, proposal: Proposal? = nil) {
        self.model = model; self.task = task
        if let proposal, task.status == .inbox, case .clarify(let value) = proposal.body {
            self.proposal = proposal
            _draft = State(initialValue: ClarifyDraft(task: task, seededFrom: value))
        } else {
            self.proposal = nil
            _draft = State(initialValue: ClarifyDraft(task: task))
        }
    }

    var body: some View {
        editor
        #if DEBUG
            .onReceive(NotificationCenter.default.publisher(for: .e2eClarifySet)) { note in
                guard let field = note.userInfo?["field"] as? String, let value = note.userInfo?["value"] as? String else { return }
                switch field {
                case "title": draft.title = value
                case "status": draft.status = value
                case "project": draft.project = value
                case "due": draft.due = value
                default: break
                }
            }
        #endif
    }

    private var proposedNote: String? {
        guard let proposal, case .clarify(let value) = proposal.body else { return nil }
        return value.note
    }

    private var statusChoices: [TaskStatus] {
        TaskStatus.allCases.filter { $0 != .inbox && (task.status != .inbox || ($0 != .done && ($0 != .dropped || proposal != nil))) }
    }

    private var archivedTags: [String] { draft.archivedTags(active: model.contexts) }

    private var proposedNewContexts: [String] {
        guard let proposal, case .clarify(let value) = proposal.body else { return [] }
        return value.contexts.compactMap { if case .create(let label) = $0 { label } else { nil } }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(task.status == .inbox ? "Clarify inbox item" : "Edit task").font(.title2.bold())
            if task.status == .inbox { Text("What does this mean, and what will you do next?").foregroundStyle(.secondary) }
            Form {
                suggested(.title) { TextField("Title", text: $draft.title).accessibilityIdentifier("clarify.title") }
                TextField("Notes", text: $draft.notes, axis: .vertical).lineLimit(3...7)
                if let note = proposedNote {
                    LabeledContent("Suggested note") { Text(note).textSelection(.enabled) }
                }
                suggested(.status) {
                    Picker("Disposition", selection: $draft.status) {
                        if task.status == .inbox { Text("Choose a disposition…").tag("") }
                        ForEach(statusChoices, id: \.self) { value in
                            Text(value.label).tag(value.rawValue)
                        }
                    }.accessibilityIdentifier("clarify.status")
                }
                if draft.status == TaskStatus.nextAction.rawValue, proposal != nil {
                    suggested(.today) { Toggle("Commit to today", isOn: $draft.today).accessibilityIdentifier("clarify.today") }
                }
                if draft.status == TaskStatus.waitingFor.rawValue {
                    suggested(.waiting) { TextField("Waiting on", text: $draft.waiting, prompt: Text("Who have you already asked?")).accessibilityIdentifier("clarify.waiting") }
                }
                if draft.status == TaskStatus.dropped.rawValue {
                    suggested(.dropReason) { TextField("Reason", text: $draft.dropReason, prompt: Text("Why drop this?")).accessibilityIdentifier("clarify.drop-reason") }
                }
                suggested(.project) {
                    Picker("Project", selection: $draft.project) {
                        Text("No project").tag("")
                        ForEach(model.projects) { value in Text(value.title).tag(value.id) }
                        if let archived = draft.archivedProject(active: model.projects) { Text("Archived project").tag(archived) }
                        Text("Create a project…").tag(ClarifyDraft.newProject)
                    }.accessibilityIdentifier("clarify.project")
                }
                if draft.project == ClarifyDraft.newProject { TextField("New project title", text: $draft.newProjectTitle) }
                suggested(.due) { TextField("Due", text: $draft.due, prompt: Text("YYYY-MM-DD, tomorrow 9am, next fri")).accessibilityIdentifier("clarify.due") }
                Text("Dates use your Mac’s time zone. Leave blank for no due date.").font(.caption).foregroundStyle(.secondary)
                suggested(.estimate) { TextField("Estimate (minutes)", text: $draft.estimate, prompt: Text("Optional positive number")) }
                if !model.contexts.isEmpty || !archivedTags.isEmpty || !proposedNewContexts.isEmpty {
                    suggested(.contexts) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Contexts").font(.headline)
                            ForEach(model.contexts) { context in
                                Toggle(context.label, isOn: Binding(get: { draft.tags.contains(context.id) }, set: { enabled in
                                    if enabled { draft.tags.insert(context.id) } else { draft.tags.remove(context.id) }
                                }))
                            }
                            ForEach(proposedNewContexts, id: \.self) { label in
                                Toggle("\(label) (new context)", isOn: Binding(get: { draft.newContexts.contains(label) }, set: { enabled in
                                    if enabled { draft.newContexts.insert(label) } else { draft.newContexts.remove(label) }
                                })).accessibilityIdentifier("clarify.new-context.\(label)")
                            }
                        }
                    }
                    ForEach(archivedTags, id: \.self) { id in
                        Toggle("Archived context (remove to change contexts)", isOn: Binding(get: { draft.tags.contains(id) }, set: { enabled in
                            if enabled { draft.tags.insert(id) } else { draft.tags.remove(id) }
                        }))
                    }
                } else { Text("Create contexts from the sidebar to label actions.").font(.caption).foregroundStyle(.secondary) }
            }.formStyle(.grouped)
            .onChange(of: draft.title) { draft.edited(.title) }
            .onChange(of: draft.status) { draft.edited(.status) }
            .onChange(of: draft.today) { draft.edited(.today) }
            .onChange(of: draft.waiting) { draft.edited(.waiting) }
            .onChange(of: draft.dropReason) { draft.edited(.dropReason) }
            .onChange(of: draft.project) { draft.edited(.project) }
            .onChange(of: draft.newProjectTitle) { draft.edited(.project) }
            .onChange(of: draft.due) { draft.edited(.due) }
            .onChange(of: draft.estimate) { draft.edited(.estimate) }
            .onChange(of: draft.tags) { draft.edited(.contexts) }
            .onChange(of: draft.newContexts) { draft.edited(.contexts) }
            Text("Captured via \(task.source)").font(.caption).foregroundStyle(.secondary)
            if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("Cancel") { dismiss() }.accessibilityLabel("Cancel editing").keyboardShortcut(.cancelAction)
                Spacer()
                Button(task.status == .inbox ? "Clarify" : "Save") { save() }.accessibilityLabel(task.status == .inbox ? "Clarify task" : "Save task").accessibilityIdentifier("clarify.save").keyboardShortcut(.defaultAction).disabled(draft.status.isEmpty)
            }
        }.padding(24).frame(width: 580, height: 690)
    }

    @ViewBuilder private func suggested<Content: View>(_ field: SuggestedField, @ViewBuilder _ content: () -> Content) -> some View {
        if draft.isSuggested(field) {
            HStack(alignment: .firstTextBaseline) {
                content()
                Text("Suggested").font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.15), in: Capsule()).foregroundStyle(Color.accentColor)
                    .accessibilityIdentifier("clarify.suggested.\(String(describing: field))")
            }
        } else { content() }
    }

    private func save() {
        do {
            let store = try model.database()
            guard try store.show(task.id).task.updatedAt == task.updatedAt else {
                model.reload()
                throw LekonError("This task changed in another window or assistant. Your draft is preserved. Close and reopen it to review the latest version before saving.")
            }
            if let proposal {
                if let message = model.accept(proposal, draft: draft) { throw LekonError(message) }
                dismiss()
                return
            }
            let estimateValue: Int?
            if draft.estimate.trimmingCharacters(in: .whitespaces).isEmpty { estimateValue = nil }
            else {
                guard let number = Int(draft.estimate), number > 0 else { throw LekonError("Estimate must be a positive whole number of minutes, or blank.") }
                estimateValue = number
            }
            let projectValue: ProjectSelection? = draft.project.isEmpty ? nil : draft.project == ClarifyDraft.newProject ? .create(draft.newProjectTitle) : .existing(draft.project)
            if task.status == .inbox {
                let disposition: Disposition
                switch TaskStatus(rawValue: draft.status) {
                case .nextAction: disposition = .nextAction
                case .waitingFor: disposition = .waitingFor(draft.waiting)
                case .scheduled: disposition = .scheduled(draft.due)
                case .someday: disposition = .someday
                default: throw LekonError("Choose a disposition to clarify this item.")
                }
                var clarification = Clarification(title: draft.title, disposition: disposition, project: projectValue, tags: Array(draft.tags), due: draft.due.isEmpty ? nil : draft.due, estimateMinutes: estimateValue, duplicates: .allow)
                clarification.notes = draft.notes.isEmpty ? .clear : .set(draft.notes)
                _ = try store.clarify(task.id, as: clarification)
            } else {
                var patch = TaskPatch(title: draft.title, status: TaskStatus(rawValue: draft.status))
                patch.notes = draft.notes.isEmpty ? .clear : .set(draft.notes)
                if draft.project != (task.project ?? "") { patch.project = projectValue.map { .set($0) } ?? .clear }
                if draft.tags != Set(task.tags) { patch.tags = .set(Array(draft.tags)) }
                if draft.due != dueInput(task.due) { patch.due = draft.due.isEmpty ? .clear : .set(draft.due) }
                patch.waitingOn = draft.waiting.isEmpty ? .clear : .set(draft.waiting)
                patch.estimateMinutes = estimateValue.map { .set($0) } ?? .clear
                _ = try store.update(task.id, with: patch)
            }
            model.reload(); dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

enum ReferenceKind { case projects, contexts }
private struct ReferenceDraft: Identifiable {
    let id: String
    let existingID: String?
    let title: String
}

struct ReferenceManager: View {
    @ObservedObject var model: AppModel
    let kind: ReferenceKind
    @State private var draft: ReferenceDraft?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    PageTitle(title: kind == .projects ? "Projects" : "Contexts")
                    Button(kind == .projects ? "New project" : "New context") { draft = ReferenceDraft(id: UUID().uuidString, existingID: nil, title: "") }.buttonStyle(PillButtonStyle()).accessibilityLabel(kind == .projects ? "New project" : "New context")
                }
                Text(kind == .projects ? "Projects hold actions toward an outcome." : "Contexts describe where, how, or with whom you can act.").foregroundStyle(Theme.inkSoft).padding(.top, 4).padding(.bottom, 22)
                VStack(spacing: 8) {
                    if kind == .projects {
                        ForEach(model.projects) { project in referenceRow(id: project.id, title: project.title) }
                    } else {
                        ForEach(model.contexts) { context in referenceRow(id: context.id, title: context.label) }
                    }
                }
                Text("Archiving keeps existing task assignments and removes this choice from new assignments.").font(.system(size: 11.5)).foregroundStyle(Theme.inkSoft).padding(.top, 14)
            }.padding(.horizontal, 32).padding(.top, 8).padding(.bottom, 40)
        }
        .sheet(item: $draft) { value in ReferenceEditor(model: model, kind: kind, existingID: value.existingID, initialTitle: value.title) }
    }

    private func referenceRow(id: String, title: String) -> some View {
        HStack(spacing: 6) {
            Text(title).fontWeight(.medium); Spacer()
            Button("Rename") { draft = ReferenceDraft(id: id, existingID: id, title: title) }.buttonStyle(PillButtonStyle()).accessibilityLabel("Rename \(title)")
            Button("Archive") {
                model.perform { store in
                    if kind == .projects { try store.archiveProject(id) }
                    else { try store.archiveContext(id); model.availableContexts.remove(id) }
                }
            }.buttonStyle(PillButtonStyle()).accessibilityLabel("Archive \(title)")
        }.cardRow()
    }
}

private struct ReferenceEditor: View {
    @ObservedObject var model: AppModel
    let kind: ReferenceKind
    let existingID: String?
    @State var title: String
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, kind: ReferenceKind, existingID: String?, initialTitle: String) {
        self.model = model; self.kind = kind; self.existingID = existingID; _title = State(initialValue: initialTitle)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(existingID == nil ? "Create \(kind == .projects ? "project" : "context")" : "Rename").font(.title2.bold())
            TextField(kind == .projects ? "Project title" : "Context label", text: $title).textFieldStyle(.roundedBorder).onSubmit(save)
            if let error { Text(error).foregroundStyle(.red) }
            HStack { Button("Cancel") { dismiss() }.accessibilityLabel("Cancel editing").keyboardShortcut(.cancelAction); Spacer(); Button("Save", action: save).accessibilityLabel("Save \(kind == .projects ? "project" : "context")").keyboardShortcut(.defaultAction) }
        }.padding(24).frame(width: 420)
    }
    private func save() {
        do {
            let store = try model.database()
            if kind == .projects { _ = try store.saveProject(id: existingID, title: title) }
            else { _ = try store.saveContext(id: existingID, label: title) }
            model.reload(); dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
