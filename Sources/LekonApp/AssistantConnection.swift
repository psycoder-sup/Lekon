import AppKit
import Foundation

/// What a user pastes into an MCP client to reach this copy of Lekon. The app never edits assistant configuration itself.
struct AssistantConnection: Equatable {
    let helperPath: String
    /// The disk image mounts read-only. An app kept on a writable external volume is installed.
    var onReadOnlyVolume = false

    /// Nil when the app is not running from a bundle with its helper, such as a bare `swift run`.
    static func bundled(in bundle: Bundle = .main) -> AssistantConnection? {
        let helper = bundle.bundleURL.appendingPathComponent("Contents/Helpers/LekonMCP")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { return nil }
        let readOnly = (try? helper.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
        return AssistantConnection(helperPath: helper.path, onReadOnlyVolume: readOnly)
    }

    /// False while the app runs from the disk image or from the read-only copy macOS makes for a quarantined app. That path stops working once the app is moved.
    var isInstalled: Bool { !onReadOnlyVolume && !helperPath.contains("/AppTranslocation/") }

    var configuration: String {
        let object = ["mcpServers": ["lekon": ["command": helperPath]]]
        let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// User scope, so the assistant sees Lekon from every folder.
    var claudeCommand: String {
        "claude mcp add --scope user --transport stdio lekon -- '\(helperPath.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    @MainActor
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// The MCP bundle inside the app, handed to Claude Desktop, which shows its own install screen. The user confirms there: Lekon never writes Claude Desktop's configuration or extension folders.
struct ClaudeDesktopExtension: Equatable {
    static let claudeDesktopBundleIdentifier = "com.anthropic.claudefordesktop"
    static let claudeDesktopDownload = URL(string: "https://claude.ai/download")!

    let file: URL

    enum Outcome: Equatable {
        case opened
        case claudeDesktopMissing
        case failed(String)
    }

    /// Nil in development and alpha builds. Only `scripts/release.sh` adds the bundle, because its launcher starts the released app's helper.
    static func bundled(in bundle: Bundle = .main) -> ClaudeDesktopExtension? {
        let file = bundle.bundleURL.appendingPathComponent("Contents/Resources/Lekon.mcpb")
        guard FileManager.default.isReadableFile(atPath: file.path) else { return nil }
        return ClaudeDesktopExtension(file: file)
    }

    /// Opens the bundle in Claude Desktop itself, not in whichever app claims `.mcpb` files.
    @MainActor
    func connect(
        claudeDesktop: URL? = NSWorkspace.shared.urlForApplication(withBundleIdentifier: claudeDesktopBundleIdentifier),
        open: (_ file: URL, _ application: URL) async throws -> Void = { file, application in
            _ = try await NSWorkspace.shared.open([file], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration())
        }
    ) async -> Outcome {
        guard let claudeDesktop else { return .claudeDesktopMissing }
        do {
            try await open(file, claudeDesktop)
            return .opened
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
