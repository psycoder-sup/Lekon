import Foundation

/// The exact Claude Code launch selected by the Suggestions engine.
public struct ClaudeCodeLogin: Sendable {
    public let executable: URL
    public let workingDirectory: URL
    public let environment: [String: String]
    let version: String

    func availability() async -> AgentAvailability {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return .notInstalled }
        struct Status: Decodable { let loggedIn: Bool }
        if let result = try? await AgentBinary.capture(executable, ["auth", "status"], environment: environment, directory: workingDirectory, timeout: .seconds(10)),
           let status = try? JSONDecoder().decode(Status.self, from: Data(result.output.utf8)) {
            if result.status == 0, status.loggedIn { return .ready(executable, version: version) }
            if result.status == 1, !status.loggedIn { return .notSignedIn }
        }
        return .failed("Claude Code could not report its sign-in status. Press Test to try again.")
    }
}
