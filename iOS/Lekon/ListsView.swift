import SwiftUI
import LekonCore
import LekonMobile

/// The clarified buckets: next actions, waiting for, scheduled, someday, and done.
struct ListsView: View {
    @Environment(LekonModel.self) private var model
    @Binding var bucket: TaskStatus

    static let buckets: [TaskStatus] = [.nextAction, .waitingFor, .scheduled, .someday, .done]

    var body: some View {
        List {
            Section {
                Picker("List", selection: $bucket) {
                    ForEach(Self.buckets, id: \.self) { status in Text(status.shortLabel).tag(status) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .accessibilityIdentifier("lists.picker")
            }
            Section {
                let tasks = model.tasks(in: bucket)
                if tasks.isEmpty { EmptyRow(text: emptyText) }
                ForEach(tasks) { task in TaskRow(task: task) }
            } header: {
                BandHeader(title: bucket.label, subtitle: subtitle)
            }
        }
        .lekonList()
        .navigationTitle("Lists")
        .accessibilityIdentifier("screen.lists")
    }

    private var subtitle: String {
        switch bucket {
        case .nextAction: "The very next thing to do, for each outcome"
        case .waitingFor: "Things you asked someone else for"
        case .scheduled: "Work that cannot start before its date"
        case .someday: "Maybe later. Nothing to do now"
        case .done: "Finished, most recent first"
        default: ""
        }
    }

    private var emptyText: String {
        switch bucket {
        case .nextAction: "No next actions. Clarify something in your inbox."
        case .done: "Nothing finished yet."
        default: "Nothing here."
        }
    }
}
