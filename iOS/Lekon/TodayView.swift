import SwiftUI
import LekonCore
import LekonMobile

/// Today's three bands, as on the Mac: Must fills itself, Committed is what the user chose, Available is what they can pull in.
/// Unfinished commitments carry over to today on their own (`LekonModel.reload()`), so they show under Committed with a "Carried since" flag.
struct TodayView: View {
    @Environment(LekonModel.self) private var model

    var body: some View {
        ScrollViewReader { proxy in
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
            band("Must", subtitle: "Due today and overdue", tasks: model.today?.must ?? [], empty: "Nothing due. You have room to choose.")
            band("Committed", subtitle: "What you chose for today. Unfinished ones carry over to tomorrow.", tasks: model.today?.committed ?? [], empty: "Swipe left on a next action, or tap Today, to commit it.")
            band("Available", subtitle: "Next actions you can choose now", tasks: model.today?.available ?? [], empty: "No next actions yet. Clarify something in your inbox.")
            Color.clear.frame(height: 0).listRowBackground(Color.clear).id(Self.end)
        }
        .lekonList()
        .navigationTitle("Today")
        .accessibilityIdentifier("screen.today")
        #if DEBUG
        // `-LekonScrollToEnd YES` opens Today at its last row, so a screenshot shows it clear of the capture button.
        .task {
            guard UserDefaults.standard.bool(forKey: "LekonScrollToEnd") else { return }
            try? await Task.sleep(for: .milliseconds(600))
            proxy.scrollTo(Self.end, anchor: .bottom)
        }
        #endif
        }
    }

    private static let end = "today.end"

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
