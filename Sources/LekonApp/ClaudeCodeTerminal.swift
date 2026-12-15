import AppKit
import LekonAgent

@MainActor
enum ClaudeCodeTerminal {
    enum LaunchError: Error { case terminalUnavailable, didNotStart, interrupted }

    static func signIn(_ login: ClaudeCodeLogin) async throws -> Int32 {
        try await signIn(login) { script in
            guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
                throw LaunchError.terminalUnavailable
            }
            _ = try await NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: .init())
        }
    }

    /// Terminal owns the TTY. The only information the script returns to Lekon is the CLI's exit code.
    static func signIn(_ login: ClaudeCodeLogin, open: (URL) async throws -> Void) async throws -> Int32 {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("lekon-claude-sign-in-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        let pending = directory.appendingPathComponent("pending", isDirectory: true)
        let process = directory.appendingPathComponent("pid")
        let status = directory.appendingPathComponent("status")
        let script = directory.appendingPathComponent("Sign in to Claude Code.command")
        try files.createDirectory(at: pending, withIntermediateDirectories: false)
        try command(login, pending: pending, process: process, status: status).write(to: script, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        try await open(script)

        let deadline = ContinuousClock.now + .seconds(20)
        while true {
            if let result = readNumber(status) { return result }
            if let pid = readNumber(process), pid > 0, kill(pid, 0) == -1, errno == ESRCH {
                // The shell may have written its exit code just after the first read.
                if let result = readNumber(status) { return result }
                throw LaunchError.interrupted
            }
            // Claim the pending directory before reporting a timeout so a late Terminal open can't start a login.
            if ContinuousClock.now >= deadline, rmdir(pending.path) == 0 { throw LaunchError.didNotStart }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    private static func readNumber(_ url: URL) -> Int32? {
        (try? String(contentsOf: url, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    private static func command(_ login: ClaudeCodeLogin, pending: URL, process: URL, status: URL) -> String {
        let environment = login.environment.map { quote("\($0.key)=\($0.value)") }.sorted().joined(separator: " ")
        let temporaryStatus = quote(status.path + ".tmp")
        return """
        #!/bin/sh
        /bin/rmdir \(quote(pending.path)) || exit 1
        trap 'exit 129' HUP
        trap 'exit 130' INT
        trap 'exit 143' TERM
        finish() {
            printf '%s\\n' "$1" > \(temporaryStatus) && /bin/mv \(temporaryStatus) \(quote(status.path))
        }
        trap 'finish "$?"' EXIT
        printf '%s\\n' "$$" > \(quote(process.path))
        cd \(quote(login.workingDirectory.path)) || exit 1
        /usr/bin/env -i \(environment) /bin/sh -c 'exec "$@"' sh \(quote(login.executable.path)) auth login
        """
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
