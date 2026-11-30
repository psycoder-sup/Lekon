import Foundation
import Testing
@testable import LekonApp

@Suite struct AssistantConnectionTests {
    @Test func theConfigurationNamesTheHelperByItsAbsolutePath() throws {
        let connection = AssistantConnection(helperPath: "/Applications/Lekon.app/Contents/Helpers/LekonMCP")
        let object = try JSONSerialization.jsonObject(with: Data(connection.configuration.utf8)) as? [String: [String: [String: String]]]
        #expect(object == ["mcpServers": ["lekon": ["command": "/Applications/Lekon.app/Contents/Helpers/LekonMCP"]]])
        #expect(connection.configuration.contains("/Applications/Lekon.app/Contents/Helpers/LekonMCP"))
    }

    @Test func theCommandQuotesAPathTheShellWouldSplit() {
        #expect(AssistantConnection(helperPath: "/Applications/(alpha) Lekon.app/Contents/Helpers/LekonMCP").claudeCommand
            == "claude mcp add --scope user --transport stdio lekon -- '/Applications/(alpha) Lekon.app/Contents/Helpers/LekonMCP'")
        #expect(AssistantConnection(helperPath: "/Users/o'neil/Lekon.app/Contents/Helpers/LekonMCP").claudeCommand
            == "claude mcp add --scope user --transport stdio lekon -- '/Users/o'\\''neil/Lekon.app/Contents/Helpers/LekonMCP'")
    }

    @Test func theCodexCommandQuotesThePathTheSameWay() {
        #expect(AssistantConnection(helperPath: "/Applications/(alpha) Lekon.app/Contents/Helpers/LekonMCP").codexCommand
            == "codex mcp add lekon -- '/Applications/(alpha) Lekon.app/Contents/Helpers/LekonMCP'")
        #expect(AssistantConnection(helperPath: "/Users/o'neil/Lekon.app/Contents/Helpers/LekonMCP").codexCommand
            == "codex mcp add lekon -- '/Users/o'\\''neil/Lekon.app/Contents/Helpers/LekonMCP'")
    }

    /// The shape `codex mcp get lekon --json` prints, as of codex-cli 0.172.0.
    private func codexEntry(command: String, enabled: Bool) -> Data {
        Data(#"{"name":"lekon","enabled":\#(enabled),"disabled_reason":null,"transport":{"type":"stdio","command":"\#(command)","args":[],"env":null,"env_vars":[],"cwd":null},"enabled_tools":null}"#.utf8)
    }

    @Test func codexIsConnectedOnlyWhenItStartsThisHelperAndHasItOn() {
        let helper = "/Applications/Lekon.app/Contents/Helpers/LekonMCP"
        #expect(CodexConnection.status(entry: codexEntry(command: helper, enabled: true), helperPath: helper) == .connected)
        #expect(CodexConnection.status(entry: codexEntry(command: helper, enabled: false), helperPath: helper) == .disabled)
        #expect(CodexConnection.status(entry: codexEntry(command: "/Users/me/build/Lekon.app/Contents/Helpers/LekonMCP", enabled: true), helperPath: helper)
            == .otherCopy("/Users/me/build/Lekon.app/Contents/Helpers/LekonMCP"))
    }

    @Test func aHelperSpelledThroughASymlinkIsStillThisCopy() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-codex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let helper = folder.appendingPathComponent("LekonMCP")
        try Data().write(to: helper)
        let linked = folder.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: folder)
        #expect(CodexConnection.status(entry: codexEntry(command: linked.path + "//LekonMCP", enabled: true), helperPath: helper.path) == .connected)
    }

    @Test func anEntryCodexCannotDescribeReadsAsNotConnected() {
        let helper = "/Applications/Lekon.app/Contents/Helpers/LekonMCP"
        #expect(CodexConnection.status(entry: Data("Error: No MCP server named 'lekon' found.".utf8), helperPath: helper) == .notConnected)
        #expect(CodexConnection.status(entry: Data(#"{"name":"lekon","transport":{"type":"streamable_http","url":"http://x"}}"#.utf8), helperPath: helper) == .notConnected)
    }

    @Test func aCopyOnTheDiskImageOrTranslocatedIsNotInstalled() {
        #expect(AssistantConnection(helperPath: "/Applications/Lekon.app/Contents/Helpers/LekonMCP").isInstalled)
        #expect(!AssistantConnection(helperPath: "/Volumes/Lekon/Lekon.app/Contents/Helpers/LekonMCP", onReadOnlyVolume: true).isInstalled)
        #expect(AssistantConnection(helperPath: "/Volumes/External/Applications/Lekon.app/Contents/Helpers/LekonMCP").isInstalled)
        #expect(!AssistantConnection(helperPath: "/private/var/folders/ab/T/AppTranslocation/1234/d/Lekon.app/Contents/Helpers/LekonMCP").isInstalled)
    }

    @Test func onlyABundleWithItsHelperOffersAConnection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-assistant-\(UUID().uuidString)/Lekon.app", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Contents/Helpers"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "app.lekon.mac.test"], format: .xml, options: 0).write(to: root.appendingPathComponent("Contents/Info.plist"))
        let bundle = try #require(Bundle(url: root))
        #expect(AssistantConnection.bundled(in: bundle) == nil)
        let helper = root.appendingPathComponent("Contents/Helpers/LekonMCP")
        try Data("#!/bin/sh\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        #expect(AssistantConnection.bundled(in: bundle)?.helperPath == helper.path)
        #expect(AssistantConnection.bundled(in: bundle)?.isInstalled == true)
    }

    @Test func onlyABundleThatCarriesTheMCPBundleOffersClaudeDesktop() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-mcpb-\(UUID().uuidString)/Lekon.app", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "app.lekon.mac.test"], format: .xml, options: 0).write(to: root.appendingPathComponent("Contents/Info.plist"))
        let bundle = try #require(Bundle(url: root))
        #expect(ClaudeDesktopExtension.bundled(in: bundle) == nil)
        let file = root.appendingPathComponent("Contents/Resources/Lekon.mcpb")
        try Data("PK".utf8).write(to: file)
        #expect(ClaudeDesktopExtension.bundled(in: bundle)?.file.path == file.path)
    }

    @Test @MainActor func connectingHandsTheBundleToClaudeDesktopAndNothingElse() async {
        let file = URL(fileURLWithPath: "/Applications/Lekon.app/Contents/Resources/Lekon.mcpb")
        let claude = URL(fileURLWithPath: "/Applications/Claude.app")
        var opened: [[URL]] = []
        let outcome = await ClaudeDesktopExtension(file: file).connect(claudeDesktop: claude) { opened.append([$0, $1]) }
        #expect(outcome == .opened)
        #expect(opened == [[file, claude]])
    }

    @Test @MainActor func withoutClaudeDesktopNothingIsOpened() async {
        var opened = 0
        let outcome = await ClaudeDesktopExtension(file: URL(fileURLWithPath: "/tmp/Lekon.mcpb")).connect(claudeDesktop: nil) { _, _ in opened += 1 }
        #expect(outcome == .claudeDesktopMissing)
        #expect(opened == 0)
    }

    @Test @MainActor func aFailedOpenIsReportedNotSwallowed() async {
        let outcome = await ClaudeDesktopExtension(file: URL(fileURLWithPath: "/tmp/Lekon.mcpb")).connect(claudeDesktop: URL(fileURLWithPath: "/Applications/Claude.app")) { _, _ in
            throw CocoaError(.fileNoSuchFile)
        }
        guard case .failed(let reason) = outcome else { Issue.record("expected a failure, got \(outcome)"); return }
        #expect(!reason.isEmpty)
    }
}
