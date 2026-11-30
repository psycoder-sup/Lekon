import SwiftUI

struct AssistantSettingsView: View {
    let connection: AssistantConnection?
    var claudeDesktop: ClaudeDesktopExtension? = ClaudeDesktopExtension.bundled()
    @State private var copied: String?
    @State private var connectOutcome: ClaudeDesktopExtension.Outcome?
    @State private var codex: CodexConnection?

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
                    Section("Codex") {
                        codexStatus
                        Text(connection.codexCommand).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        HStack {
                            Button("Check Again") { Task { codex = await CodexConnection.check(helperPath: connection.helperPath) } }
                                .accessibilityIdentifier("assistant.codex.check")
                            copyButton("Copy Command", text: connection.codexCommand, identifier: "assistant.copy.codex")
                        }
                    }
                    .task { codex = await CodexConnection.check(helperPath: connection.helperPath) }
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

    @ViewBuilder private var codexStatus: some View {
        LabeledContent("Status") {
            Text(codexHeadline).foregroundStyle(codex == .connected ? Color.green : Color.secondary)
                .accessibilityIdentifier("assistant.codex.status")
        }
        switch codex {
        case .none, .connected:
            EmptyView()
        case .notInstalled:
            Link("Get Codex", destination: CodexConnection.download)
        case .notConnected:
            Text("Run this command in Terminal, then start a new Codex session.").foregroundStyle(.secondary)
        case .disabled:
            Text("Codex has Lekon turned off. Run this command to turn it back on.").foregroundStyle(.secondary)
        case .otherCopy(let path):
            Text("Codex starts a different Lekon helper: \(path). Run this command to point it at this copy.").foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private var codexHeadline: String {
        switch codex {
        case .none: "Checking…"
        case .notInstalled: "Codex is not installed"
        case .notConnected: "Not connected"
        case .connected: "Connected"
        case .disabled: "Turned off in Codex"
        case .otherCopy: "Connected to another copy of Lekon"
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
