import SwiftUI
import LekonCore
import LekonMobile

/// Everything captured and not yet clarified. Tapping an item opens it to decide what it is.
struct InboxView: View {
    @Environment(LekonModel.self) private var model

    var body: some View {
        List {
            let inbox = model.inbox
            Section {
                if inbox.isEmpty { EmptyRow(text: "Your inbox is clear. Tap + to capture an idea.") }
                ForEach(inbox) { task in TaskRow(task: task, showsCommit: false) }
            } footer: {
                if !inbox.isEmpty {
                    Text("Open an item to decide what it is and where it goes. Your own AI agent can also clarify these through Lekon on your Mac.")
                        .font(.footnote).foregroundStyle(Theme.inkSoft)
                }
            }
        }
        .lekonList()
        .navigationTitle("Inbox")
        .accessibilityIdentifier("screen.inbox")
    }
}
