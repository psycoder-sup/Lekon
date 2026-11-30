import SwiftUI

struct AssistantSettingsView: View {
    let connection: AssistantConnection?
    var claudeDesktop: ClaudeDesktopExtension? = ClaudeDesktopExtension.bundled()
    @State private var copied: String?
    @State private var connectOutcome: ClaudeDesktopExtension.Outcome?

    var body: some View {
        Form {
            Section {
                Text(claudeDesktop == nil
                    ? "Your assistant reaches Lekon through a helper inside this app. Copy one of these into the assistant, then restart it."
                    : "Your assistant reaches Lekon through a helper inside this app. Connect Claude Desktop with one click, or copy one of these into another assistant, then restart it.").foregroundStyle(.secondary)
            }
            if let connection {
                if connection.isInstalled {
                    if let claudeDesktop {
                        Section("Claude Desktop") {
                            Text("Opens Claude Desktop on the Lekon extension. Choose Install there to finish.").foregroundStyle(.secondary)
                            connectStatus
                            HStack {
                                Spacer()
                                Button("Connect to Claude Desktop") {
                                    Task { connectOutcome = await claudeDesktop.connect() }
                                }
                                .accessibilityIdentifier("assistant.connect.claudeDesktop")
                            }
                        }
                    }
                    Section("Claude Code") {
                        Text(connection.claudeCommand).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        copyButton("Copy Command", text: connection.claudeCommand, identifier: "assistant.copy.command")
                    }
                    Section(claudeDesktop == nil ? "Claude Desktop and other MCP clients" : "Other MCP clients") {
                        Text(connection.configuration).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        copyButton("Copy MCP Config", text: connection.configuration, identifier: "assistant.copy.config")
                    }
                    Section {
                        Text("If you move Lekon, copy the configuration again. The path changes with the app.").foregroundStyle(.secondary)
                    }
                } else {
                    Section { Text("Move Lekon to the Applications folder and open it from there first. The helper's path changes when the app moves.") }
                }
            } else {
                Section { Text("This copy of Lekon has no bundled helper. Build it with scripts/build-app.sh.") }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var connectStatus: some View {
        switch connectOutcome {
        case .none:
            EmptyView()
        case .opened:
            Text("Claude Desktop is showing the Lekon extension. Choose Install there.")
                .accessibilityIdentifier("assistant.connect.opened")
        case .claudeDesktopMissing:
            Text("Claude Desktop is not installed on this Mac.")
                .accessibilityIdentifier("assistant.connect.missing")
            Link("Download Claude Desktop", destination: ClaudeDesktopExtension.claudeDesktopDownload)
                .accessibilityIdentifier("assistant.connect.download")
        case .failed(let reason):
            Text("Claude Desktop could not open the Lekon extension: \(reason)")
                .accessibilityIdentifier("assistant.connect.failed")
        }
    }

    private func copyButton(_ title: String, text: String, identifier: String) -> some View {
        HStack {
            Spacer()
            if copied == identifier { Text("Copied").foregroundStyle(.secondary) }
            Button(title) {
                AssistantConnection.copy(text)
                copied = identifier
            }
            .accessibilityIdentifier(identifier)
        }
    }
}
