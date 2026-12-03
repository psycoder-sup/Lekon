import SwiftUI
import LekonCore
import LekonMobile

/// Today's three bands, as on the Mac: Must fills itself, Committed is what the user chose, Available is what they can pull in.
/// Unfinished commitments from the last day with any sit on top until the user adds or skips them.
struct TodayView: View {
    @Environment(LekonModel.self) private var model

    var body: some View {
        List {
            Section {} header: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(Date.now.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                        .font(.subheadline).foregroundStyle(Theme.inkSoft)
                    if let today = model.today, today.committedTotal > 0 {
                        ProgressView(value: Double(today.committedDone), total: Double(today.committedTotal))
                            .tint(Theme.accentFill)
                            .padding(.top, 6)
                        Text("\(today.committedDone) of \(today.committedTotal) commitments done")
                            .font(.footnote).foregroundStyle(Theme.inkSoft)
                            .accessibilityIdentifier("today.progress")
                    }
                }
                .textCase(nil)
            }
            if !model.carried.isEmpty {
                Section {
                    ForEach(model.carried, id: \.task.id) { carried in CarriedRow(carried: carried) }
                } header: {
                    BandHeader(title: "Carried over", subtitle: "Unfinished commitments. They return only if you add them.")
                }
            }
            band("Must", subtitle: "Due today and overdue", tasks: model.today?.must ?? [], empty: "Nothing due. You have room to choose.")
            band("Committed", subtitle: "What you chose for today", tasks: model.today?.committed ?? [], empty: "Swipe left on a next action, or tap Today, to commit it.")
            band("Available", subtitle: "Next actions you can choose now", tasks: model.today?.available ?? [], empty: "No next actions yet. Clarify something in your inbox.")
        }
        .lekonList()
        .navigationTitle("Today")
        .accessibilityIdentifier("screen.today")
    }

    private func band(_ title: String, subtitle: String, tasks: [LekonTask], empty: String) -> some View {
        Section {
            if tasks.isEmpty { EmptyRow(text: empty) }
            ForEach(tasks) { task in TaskRow(task: task) }
        } header: {
            BandHeader(title: title, subtitle: subtitle)
        }
    }
}

struct BandHeader: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline).foregroundStyle(Theme.ink)
            Text(subtitle).font(.footnote).foregroundStyle(Theme.inkSoft)
        }
        .textCase(nil)
        .padding(.bottom, 2)
    }
}

/// A task carried from an earlier day. Add commits it to today; Skip hides it until tomorrow.
private struct CarriedRow: View {
    @Environment(LekonModel.self) private var model
    let carried: CarriedTask

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(carried.task.title).font(.body.weight(.medium)).foregroundStyle(Theme.ink)
                Text(model.carriedFlag(carried))
                    .font(.footnote).foregroundStyle(Theme.accentText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .rowLink(.task(carried.task.id))
            Button { model.commit(carried.task.id) } label: { IconText(text: "Add", symbol: "plus") }
                .buttonStyle(PillButtonStyle(on: true))
                .accessibilityLabel("Add \(carried.task.title) to today")
                .accessibilityIdentifier("carried.add.\(carried.task.id)")
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing) {
            Button { model.skipCarried(carried.task.id) } label: { Label("Skip", systemImage: "forward") }.tint(Theme.inkSoft)
        }
        .lekonRow()
    }
}
