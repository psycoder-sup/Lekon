import AppKit
import Foundation
import LekonAgent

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
        "claude mcp add --scope user --transport stdio lekon -- \(quotedHelperPath)"
    }

    /// Codex keeps its servers in one global config, and `add` replaces an existing `lekon` entry and turns it back on.
    var codexCommand: String {
        "codex mcp add lekon -- \(quotedHelperPath)"
    }

    private var quotedHelperPath: String {
        "'\(helperPath.replacingOccurrences(of: "'", with: "'\\''"))'"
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

/// What Codex's own configuration says about the server named `lekon`, read through `codex mcp get`. Lekon reads it and never writes it.
enum CodexConnection: Equatable {
    case notInstalled
    case notConnected
    case connected
    /// Points at this copy's helper, but the user turned it off in Codex.
    case disabled
    /// Points at a different helper, such as a moved app or another build.
    case otherCopy(String)

    static let name = "lekon"
    static let download = URL(string: "https://github.com/openai/codex")!

    static func check(helperPath: String) async -> CodexConnection {
        guard let codex = await AgentBinary.find("codex") else { return .notInstalled }
        // A missing entry exits 1, so no output reads as not connected.
        guard let output = await AgentBinary.output(of: codex, ["mcp", "get", name, "--json"]) else { return .notConnected }
        return status(entry: Data(output.utf8), helperPath: helperPath)
    }

    static func status(entry: Data, helperPath: String) -> CodexConnection {
        struct Entry: Decodable {
            struct Transport: Decodable { var command: String? }
            var enabled: Bool?
            var transport: Transport?
        }
        guard let entry = try? JSONDecoder().decode(Entry.self, from: entry), let command = entry.transport?.command else { return .notConnected }
        guard resolved(command) == resolved(helperPath) else { return .otherCopy(command) }
        return entry.enabled == false ? .disabled : .connected
    }

    /// The same helper can be spelled through a symlink such as /var for /private/var, or with a doubled slash.
    private static func resolved(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return URL(fileURLWithPath: path).standardizedFileURL.path }
        defer { free(real) }
        return String(cString: real)
    }
}
