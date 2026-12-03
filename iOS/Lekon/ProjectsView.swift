import SwiftUI
import LekonCore
import LekonMobile

/// Active projects. A project with no next action is marked, since nothing moves it forward. Swipe to archive.
struct ProjectsView: View {
    @Environment(LekonModel.self) private var model
    @State private var naming = false
    @State private var newTitle = ""
    @State private var archiving: Project?

    var body: some View {
        List {
            Section {
                if model.projects.isEmpty { EmptyRow(text: "No projects yet. Tap + New project to add one.") }
                ForEach(model.projects) { project in
                    NavigationLink(value: Route.project(project.id)) {
                        HStack(spacing: 12) {
                            Image(systemName: "folder").foregroundStyle(Theme.accentText).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(project.title).font(.body.weight(.medium)).foregroundStyle(Theme.ink)
                                if model.isStalled(project) {
                                    IconText(text: "No next action", symbol: "exclamationmark.circle")
                                        .font(.footnote).foregroundStyle(Theme.accentText)
                                }
                            }
                            Spacer()
                            Text("\(model.activeTasks(inProject: project.id).count)").monospacedDigit().foregroundStyle(Theme.inkSoft)
                        }
                    }
                    .accessibilityIdentifier("project.row.\(project.id)")
                    .swipeActions(edge: .trailing) {
                        Button { archiving = project } label: { Label("Archive", systemImage: "archivebox") }.tint(Theme.inkSoft)
                    }
                    .lekonRow()
                }
            } footer: {
                Text("Archiving keeps each task's project and removes the project from new assignments.")
                    .font(.footnote).foregroundStyle(Theme.inkSoft)
            }
        }
        .lekonList()
        .navigationTitle("Projects")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { newTitle = ""; naming = true } label: { Label("New project", systemImage: "folder.badge.plus") }
                    .accessibilityIdentifier("projects.new")
            }
        }
        .alert("New project", isPresented: $naming) {
            TextField("Project title", text: $newTitle)
            Button("Cancel", role: .cancel) {}
            Button("Create") { model.createProject(newTitle) }
        } message: { Text("Projects hold actions toward an outcome.") }
        .archiveConfirmation(project: $archiving)
        .accessibilityIdentifier("screen.projects")
    }
}

/// One project's active tasks, grouped by bucket, with rename and archive.
struct ProjectDetailView: View {
    @Environment(LekonModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let projectID: String
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var archiving: Project?

    private var project: Project? { model.projects.first { $0.id == projectID } }

    var body: some View {
        List {
            let tasks = model.activeTasks(inProject: projectID)
            if let project, model.isStalled(project) {
                Section {
                    Label("No next action. Choose a concrete next action to move this project forward.", systemImage: "exclamationmark.circle")
                        .font(.subheadline).foregroundStyle(Theme.accentText)
                        .listRowBackground(Theme.accentSoft)
                }
            }
            if tasks.isEmpty { Section { EmptyRow(text: "No active tasks in this project.") } }
            ForEach(ListsView.buckets.filter { $0 != .done } + [.inbox], id: \.self) { status in
                let group = tasks.filter { $0.status == status }
                if !group.isEmpty {
                    Section { ForEach(group) { task in TaskRow(task: task, showsProject: false) } } header: { BandHeader(title: status.label, subtitle: "\(group.count)") }
                }
            }
        }
        .lekonList()
        .navigationTitle(project?.title ?? model.projectTitle(projectID) ?? "Project")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let project {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { newTitle = project.title; renaming = true } label: { Label("Rename", systemImage: "pencil") }
                        Button(role: .destructive) { archiving = project } label: { Label("Archive", systemImage: "archivebox") }
                    } label: { Label("Project actions", systemImage: "ellipsis.circle") }
                    .accessibilityIdentifier("project.menu")
                }
            }
        }
        .alert("Rename project", isPresented: $renaming) {
            TextField("Project title", text: $newTitle)
            Button("Cancel", role: .cancel) {}
            Button("Save") { model.renameProject(projectID, to: newTitle) }
        }
        .archiveConfirmation(project: $archiving) { dismiss() }
        .accessibilityIdentifier("screen.project")
    }
}

private struct ArchiveConfirmation: ViewModifier {
    @Environment(LekonModel.self) private var model
    @Binding var project: Project?
    var archived: () -> Void = {}

    func body(content: Content) -> some View {
        content.confirmationDialog("Archive \(project?.title ?? "project")?", isPresented: Binding(get: { project != nil }, set: { if !$0 { project = nil } }), titleVisibility: .visible, presenting: project) { value in
            Button("Archive", role: .destructive) { if model.archiveProject(value.id) { archived() } }
        } message: { _ in
            Text("Its tasks keep the project and stay in their lists. You can't pick it for new tasks.")
        }
    }
}

extension View {
    func archiveConfirmation(project: Binding<Project?>, archived: @escaping () -> Void = {}) -> some View {
        modifier(ArchiveConfirmation(project: project, archived: archived))
    }
}
