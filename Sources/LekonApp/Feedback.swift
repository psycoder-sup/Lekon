import AppKit
import Foundation
import OSLog
import LekonAgent

/// Lekon's own unified-log channel. The feedback form reads it back, so a report carries what the app saw.
enum LekonLog {
    static let subsystem = "app.lekon.mac"
    static let app = Logger(subsystem: subsystem, category: "app")

    /// This process's Lekon entries, plus errors from any framework it loaded, from the last hour, oldest first.
    static func recent(within window: TimeInterval = 3600, limit: Int = 300) -> [String] {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier),
              let entries = try? store.getEntries(at: store.position(date: Date().addingTimeInterval(-window))) else { return [] }
        let lines = entries.lazy.compactMap { $0 as? OSLogEntryLog }
            .filter { $0.subsystem == subsystem || $0.level == .error || $0.level == .fault }
            .map { "\($0.date.formatted(.iso8601)) \(label($0.level)) [\($0.subsystem.isEmpty ? "-" : $0.subsystem):\($0.category)] \($0.composedMessage)" }
        return Array(lines.suffix(limit))
    }

    private static func label(_ level: OSLogEntryLog.Level) -> String {
        switch level {
        case .debug: "debug"
        case .info: "info"
        case .notice: "notice"
        case .error: "error"
        case .fault: "fault"
        default: "log"
        }
    }
}

/// Strips what a public issue must never carry: credentials, email addresses, and the user's name inside home-folder paths.
enum FeedbackRedaction {
    private static let rules: [(NSRegularExpression, String)] = [
        (#"/Users/[^/\s"':]+"#, "~"),
        (#"\b(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})"#, "<redacted>"),
        (#"\bsk-[A-Za-z0-9_-]{16,}"#, "<redacted>"),
        (#"\bxox[abposr]-[A-Za-z0-9-]{10,}"#, "<redacted>"),
        (#"\bAKIA[0-9A-Z]{16}\b"#, "<redacted>"),
        (#"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#, "<redacted>"),
        (#"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}"#, "$1 <redacted>"),
        (#"(?i)\b([A-Za-z0-9_.-]*(?:token|secret|password|passwd|api[_-]?key|access[_-]?key|private[_-]?key|credential|authorization|cookie)[A-Za-z0-9_.-]*)(["']?\s*[:=]\s*["']?)[^\s"',;&]+"#, "$1$2<redacted>"),
        (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "<email>"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    /// The home folder goes first and whole, so a name with spaces in it leaves nothing behind; the `/Users/` rule catches other accounts' folders.
    static func redact(_ text: String, home: String = NSHomeDirectory()) -> String {
        let text = home.count > 1 ? text.replacingOccurrences(of: home, with: "~") : text
        return rules.reduce(text) { text, rule in
            rule.0.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: rule.1)
        }
    }
}

/// One feedback issue. `facts` and `logs` are collected by Lekon and already redacted; `title` and `details` are the user's own words, sent as written.
struct FeedbackReport: Equatable {
    struct Fact: Equatable {
        var name: String
        var value: String
    }

    var title: String
    var details: String
    var facts: [Fact]
    var logs: [String]

    /// GitHub refuses an issue body over 65,536 characters; the oldest log lines go first to stay under it.
    static let bodyLimit = 60_000

    /// The issue body, with the screenshot embedded from `screenshot` when there is one.
    func body(screenshot: String?) -> String {
        var head = details.trimmingCharacters(in: .whitespacesAndNewlines)
        if head.isEmpty { head = "_No description._" }
        head += "\n\n### Context\n\n| | |\n| --- | --- |\n"
        head += facts.map { "| \($0.name) | \($0.value.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ")) |" }.joined(separator: "\n")
        if let screenshot { head += "\n\n### Screenshot\n\n![Screenshot](\(screenshot))" }
        let tail = "\n\n_Sent from Lekon's feedback form._\n"
        var kept = logs[...]
        func logBlock() -> String {
            guard !kept.isEmpty else { return "\n\n### Recent logs\n\nNo log entries in the last hour." }
            let dropped = logs.count - kept.count
            let note = dropped > 0 ? "\n\(dropped) older lines left out to fit GitHub's limit." : ""
            return "\n\n<details><summary>Recent logs (\(kept.count) lines)</summary>\n\(note)\n\n```\n\(kept.joined(separator: "\n"))\n```\n</details>"
        }
        while !kept.isEmpty, head.count + logBlock().count + tail.count > Self.bodyLimit { kept = kept.dropFirst() }
        return head + logBlock() + tail
    }
}

struct CommandFailure: LocalizedError, Equatable {
    var message: String
    var errorDescription: String? { message }
}

/// The user's own `gh`, signed in to github.com. Lekon never reads its token: `gh` makes every GitHub call, and `git` borrows its credentials through `gh auth git-credential`.
struct GitHubCLI: Sendable {
    static let repository = "psycoder-sup/Lekon"

    let gh: URL
    /// Nil when no working `git` is installed; the form then offers no screenshot, since uploading one takes a push.
    let git: URL?

    /// A `gh` that `gh auth status` reports signed in, or nil. Nil hides the feedback button.
    static func connected(gh override: URL? = nil) async -> GitHubCLI? {
        var found = override
        if found == nil { found = await AgentBinary.find("gh") }
        guard let gh = found,
              let status = try? await run(gh, ["auth", "status", "--active", "--hostname", "github.com"]), status.status == 0 else { return nil }
        return GitHubCLI(gh: gh, git: await findGit())
    }

    /// `/usr/bin/git` is a stub that opens an install dialog when the developer tools are missing, so it counts only once `xcode-select -p` finds them.
    static func findGit() async -> URL? {
        if let installed = ["/opt/homebrew/bin/git", "/usr/local/bin/git"].first(where: FileManager.default.isExecutableFile(atPath:)) { return URL(fileURLWithPath: installed) }
        guard let tools = try? await run(URL(fileURLWithPath: "/usr/bin/xcode-select"), ["-p"]), tools.status == 0 else { return nil }
        return URL(fileURLWithPath: "/usr/bin/git")
    }

    /// Files the issue as the signed-in account and returns its address.
    func createIssue(title: String, body: String) async throws -> URL {
        let folder = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("body.md")
        try Data(body.utf8).write(to: file)
        let output = try await gh(["issue", "create", "--repo", Self.repository, "--title", title, "--body-file", file.path])
        guard let line = output.split(separator: "\n").last, let url = URL(string: String(line).trimmingCharacters(in: .whitespaces)), url.scheme == "https" else {
            throw CommandFailure(message: "GitHub did not return the new issue's address.")
        }
        return url
    }

    /// A screenshot in a secret gist on the reporter's account. The id lets Lekon delete it when no issue ends up using it.
    struct Upload: Equatable, Sendable {
        var gist: String
        var url: URL
    }

    /// `gh` cannot attach an image to an issue, and a gist made through its API holds text only. So Lekon makes a secret gist with `gh`, pushes the PNG into the gist's git repository, and returns the file's raw address for the issue to embed. A failure after the gist exists deletes it.
    func uploadScreenshot(_ png: Data) async throws -> Upload {
        guard let git else { throw CommandFailure(message: "Uploading a screenshot needs git.") }
        let folder = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("Screenshot attached to a Lekon feedback issue.\n".utf8).write(to: folder.appendingPathComponent("README.md"))
        let created = try await gh(["gist", "create", "--desc", "Lekon feedback screenshot", "README.md"], in: folder)
        guard let id = created.split(separator: "\n").last.map({ String($0.split(separator: "/").last ?? "").trimmingCharacters(in: .whitespaces) }), !id.isEmpty else {
            throw CommandFailure(message: "GitHub did not return the new gist's address.")
        }
        do { return Upload(gist: id, url: try await push(png, toGist: id, in: folder, git: git)) }
        catch {
            await deleteGist(id)
            throw error
        }
    }

    private func push(_ png: Data, toGist id: String, in folder: URL, git: URL) async throws -> URL {
        let remote = try await gh(["api", "gists/\(id)", "--jq", ".git_push_url"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let checkout = folder.appendingPathComponent("gist")
        let credentials = ["-c", "credential.helper=", "-c", "credential.helper=!'\(gh.path)' auth git-credential", "-c", "user.name=Lekon", "-c", "user.email=feedback@lekon.invalid"]
        _ = try await Self.checked(git, credentials + ["clone", "--quiet", remote, checkout.path])
        try png.write(to: checkout.appendingPathComponent("screenshot.png"))
        _ = try await Self.checked(git, credentials + ["add", "screenshot.png"], in: checkout)
        _ = try await Self.checked(git, credentials + ["commit", "--quiet", "-m", "Add screenshot"], in: checkout)
        _ = try await Self.checked(git, credentials + ["push", "--quiet", "origin", "HEAD"], in: checkout)
        let raw = try await gh(["api", "gists/\(id)", "--jq", #".files["screenshot.png"].raw_url"#]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw), url.scheme == "https" else { throw CommandFailure(message: "GitHub did not return the screenshot's address.") }
        return url
    }

    /// Best effort, and never cancelled with the form, so an abandoned upload is still removed.
    func deleteGist(_ id: String) async {
        let executable = self.gh
        await Task.detached { _ = try? await Self.checked(executable, ["gist", "delete", id, "--yes"]) }.value
    }

    private func gh(_ arguments: [String], in directory: URL? = nil) async throws -> String {
        try await Self.checked(gh, arguments, in: directory)
    }

    private static func checked(_ executable: URL, _ arguments: [String], in directory: URL? = nil) async throws -> String {
        let result = try await run(executable, arguments, in: directory)
        guard result.status == 0 else {
            let reason = FeedbackRedaction.redact(result.errors.trimmingCharacters(in: .whitespacesAndNewlines))
            LekonLog.app.error("feedback: \(executable.lastPathComponent, privacy: .public) \(arguments.first ?? "", privacy: .public) exited \(result.status): \(reason, privacy: .public)")
            throw CommandFailure(message: reason.isEmpty ? "\(executable.lastPathComponent) exited with status \(result.status)." : reason)
        }
        return result.output
    }

    private static func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-feedback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The agent's allowlisted environment, with every prompt turned off so a missing credential fails instead of waiting on a terminal that is not there.
    static func run(_ executable: URL, _ arguments: [String], in directory: URL? = nil, timeout: Duration = .seconds(60)) async throws -> CommandResult {
        let environment = AgentEnvironment.withoutSecrets(AgentEnvironment.child(from: ProcessInfo.processInfo.environment))
            .merging(["GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "NO_COLOR": "1", "GIT_TERMINAL_PROMPT": "0"]) { $1 }
        return try await AgentBinary.capture(executable, arguments, environment: environment, directory: directory, timeout: timeout)
    }
}

extension NSWindow {
    /// The window as drawn, title bar and toolbar included. Drawing Lekon's own views needs no screen-recording permission.
    func feedbackSnapshot() -> Data? {
        guard let view = contentView?.superview ?? contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }
}

extension Data {
    /// Any image NSImage can read, re-encoded as PNG so the gist file is always `screenshot.png`.
    func feedbackPNG() -> Data? {
        guard let image = NSImage(data: self), let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}

/// One form's send. It owns the running task and the screenshot gist, so closing the form stops a send that has not started filing, a retry reuses the gist it already uploaded, and a gist no issue ends up using is deleted.
@MainActor
final class FeedbackSubmission: ObservableObject {
    enum Phase: Equatable {
        case editing
        /// Set synchronously by `send`, so a second Send is refused while an unused gist is still being deleted.
        case preparing
        case uploading
        case filing
        case sent(URL)
        case failed(String)
    }

    @Published private(set) var phase = Phase.editing
    let github: GitHubCLI
    private var uploaded: (png: Data, upload: GitHubCLI.Upload)?
    private var task: Task<Void, Never>?
    private var abandoned = false

    init(github: GitHubCLI) { self.github = github }

    var isBusy: Bool { phase == .preparing || phase == .uploading || phase == .filing }

    func send(_ report: FeedbackReport, screenshot: Data?) {
        guard !isBusy, !abandoned else { return }
        phase = .preparing
        task = Task { await run(report, screenshot: screenshot) }
    }

    /// Waits for the current send, for callers that need its outcome.
    func finished() async { await task?.value }

    /// The form closed. An upload stops; filing, once started, runs to its end so its outcome decides the gist's fate.
    func abandon() async {
        abandoned = true
        if phase != .filing { task?.cancel() }
        await task?.value
        if case .sent = phase { return }
        await discardUpload()
    }

    private func run(_ report: FeedbackReport, screenshot: Data?) async {
        do {
            var address: URL?
            if let screenshot {
                if let uploaded, uploaded.png == screenshot {
                    address = uploaded.upload.url
                } else {
                    await discardUpload()
                    phase = .uploading
                    let upload = try await github.uploadScreenshot(screenshot)
                    uploaded = (screenshot, upload)
                    address = upload.url
                }
            } else {
                await discardUpload()
            }
            try Task.checkCancellation()
            phase = .filing
            let github = github, body = report.body(screenshot: address?.absoluteString)
            // A task of its own, so closing the form cannot kill `gh` halfway through creating the issue.
            let issue = try await Task { try await github.createIssue(title: report.title, body: body) }.value
            LekonLog.app.notice("feedback: filed \(issue.absoluteString, privacy: .public)")
            uploaded = nil
            phase = .sent(issue)
        } catch is CancellationError {
            phase = .editing
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func discardUpload() async {
        guard let uploaded else { return }
        self.uploaded = nil
        await github.deleteGist(uploaded.upload.gist)
    }
}
