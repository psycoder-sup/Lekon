import Foundation
import Testing
@testable import LekonApp

@Suite struct FeedbackTests {
    @Test func redactionRemovesCredentialsEmailsAndTheHomeFolderName() {
        let raw = """
        open /Users/alice/Library/Lekon/db.sqlite failed
        token=ghp_abcdefghijklmnopqrstuvwxyz0123 and github_pat_11ABCDEFG0123456789_abcdefghij
        Authorization: Bearer abc.def-ghi_jkl key sk-ant-api03-abcdefghijklmnop
        mail alice@example.com, "api_key": "s3cr3t"
        """
        let clean = FeedbackRedaction.redact(raw)
        for leaked in ["alice", "ghp_", "github_pat_", "abc.def-ghi_jkl", "sk-ant", "s3cr3t", "example.com"] {
            #expect(!clean.contains(leaked), "\(leaked) survived: \(clean)")
        }
        #expect(clean.contains("open ~/Library/Lekon/db.sqlite failed"))
    }

    @Test func redactionCatchesPrefixedCredentialNamesAndAHomeFolderWithSpaces() {
        let raw = "AWS_SECRET_ACCESS_KEY=abcdefghijklmnopqrstuv0123456789abcdefghi access_token=plainOAuthSecret refresh_token=anotherPlainSecret open /Users/Jane Doe/Library/db"
        let clean = FeedbackRedaction.redact(raw, home: "/Users/Jane Doe")
        #expect(clean == "AWS_SECRET_ACCESS_KEY=<redacted> access_token=<redacted> refresh_token=<redacted> open ~/Library/db")
    }

    @Test func aTimedOutCommandReturnsEvenWhenADescendantHoldsItsPipes() async throws {
        let clock = ContinuousClock(), start = clock.now
        let result = try await GitHubCLI.run(URL(fileURLWithPath: "/bin/sh"), ["-c", "sleep 3 & wait"], timeout: .milliseconds(100))
        #expect(clock.now - start < .seconds(1.5))
        #expect(result.status == 128 + SIGKILL)
    }

    @Test func theBodyCarriesTheDescriptionContextScreenshotAndLogs() {
        let report = FeedbackReport(title: "Crash", details: "It crashed.", facts: [.init(name: "Screen", value: "Today | x")], logs: ["first", "second"])
        let body = report.body(screenshot: "https://example.com/s.png")
        #expect(body.hasPrefix("It crashed.\n"))
        #expect(body.contains("| Screen | Today \\| x |"))
        #expect(body.contains("![Screenshot](https://example.com/s.png)"))
        #expect(body.contains("Recent logs (2 lines)") && body.contains("first\nsecond"))
        #expect(!report.body(screenshot: nil).contains("Screenshot"))
        #expect(FeedbackReport(title: "t", details: "", facts: [], logs: []).body(screenshot: nil).contains("No log entries"))
    }

    @Test func anOversizedLogKeepsTheNewestLinesUnderGitHubsLimit() {
        let logs = (0..<5000).map { "line \($0) " + String(repeating: "x", count: 40) }
        let body = FeedbackReport(title: "t", details: "d", facts: [], logs: logs).body(screenshot: nil)
        #expect(body.count <= FeedbackReport.bodyLimit)
        #expect(body.contains("line 4999 "))
        #expect(!body.contains("line 0 "))
        #expect(body.contains("older lines left out"))
    }

    @Test func onlyASignedInGhOffersFeedback() async throws {
        let folder = try Self.folder()
        #expect(await GitHubCLI.connected(gh: try Self.script(in: folder, "exit 0")) != nil)
        #expect(await GitHubCLI.connected(gh: try Self.script(in: folder, "echo 'You are not logged into any GitHub hosts.' >&2; exit 1")) == nil)
        #expect(await GitHubCLI.connected(gh: folder.appendingPathComponent("missing")) == nil)
    }

    @Test func anIssueIsFiledOnLekonsRepositoryWithTheBody() async throws {
        let folder = try Self.folder()
        let gh = try Self.script(in: folder, """
        printf '%s\\n' "$@" > "\(folder.path)/args"
        while [ $# -gt 0 ]; do [ "$1" = --body-file ] && cp "$2" "\(folder.path)/body"; shift; done
        echo https://github.com/psycoder-sup/Lekon/issues/42
        """)
        let url = try await GitHubCLI(gh: gh, git: nil).createIssue(title: "Title here", body: "Body here")
        #expect(url.absoluteString == "https://github.com/psycoder-sup/Lekon/issues/42")
        let args = try String(contentsOf: folder.appendingPathComponent("args"), encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(Array(args.prefix(6)) == ["issue", "create", "--repo", "psycoder-sup/Lekon", "--title", "Title here"])
        #expect(try String(contentsOf: folder.appendingPathComponent("body"), encoding: .utf8) == "Body here")
    }

    @Test func aFailedIssueReportsGhsRedactedReason() async throws {
        let folder = try Self.folder()
        let gh = try Self.script(in: folder, "echo 'HTTP 403 for /Users/alice token=ghp_abcdefghijklmnopqrstuvwxyz0123' >&2; exit 1")
        await #expect(throws: CommandFailure(message: "HTTP 403 for ~ token=<redacted>")) {
            try await GitHubCLI(gh: gh, git: nil).createIssue(title: "t", body: "b")
        }
    }

    @Test func aScreenshotIsPushedIntoANewGistAndItsRawAddressReturned() async throws {
        let folder = try Self.folder()
        let gist = folder.appendingPathComponent("gist.git")
        let git = try #require(await GitHubCLI.findGit())
        #expect(try await GitHubCLI.run(git, ["init", "--quiet", "--bare", gist.path]).status == 0)
        let gh = try Self.script(in: folder, """
        case "$1 $2" in
          "gist create") echo https://gist.github.com/someone/abc123 ;;
          "api gists/abc123") case "$4" in .git_push_url) echo '\(gist.path)' ;; *) echo https://gist.githubusercontent.com/someone/abc123/raw/sha/screenshot.png ;; esac ;;
          *) exit 9 ;;
        esac
        """)
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        let upload = try await GitHubCLI(gh: gh, git: git).uploadScreenshot(png)
        #expect(upload == .init(gist: "abc123", url: URL(string: "https://gist.githubusercontent.com/someone/abc123/raw/sha/screenshot.png")!))
        let pushed = try await GitHubCLI.run(git, ["--git-dir", gist.path, "cat-file", "-s", "HEAD:screenshot.png"])
        #expect(pushed.status == 0 && pushed.output.trimmingCharacters(in: .whitespacesAndNewlines) == "\(png.count)")
    }

    /// A fake `gh` that logs every call to `log`, hosts the gist in a local bare repository, and runs `issue` and `raw` as the step's shell body.
    private static func fakeGitHub(in folder: URL, issue: String = "echo https://github.com/psycoder-sup/Lekon/issues/42", delete: String = ":", raw: String = "echo https://gist.githubusercontent.com/someone/abc123/raw/sha/screenshot.png") async throws -> (GitHubCLI, URL) {
        let git = try #require(await GitHubCLI.findGit())
        let gist = folder.appendingPathComponent("gist-\(UUID().uuidString).git")
        #expect(try await GitHubCLI.run(git, ["init", "--quiet", "--bare", gist.path]).status == 0)
        let log = folder.appendingPathComponent("log")
        let gh = try script(in: folder, """
        echo "$1 $2" >> '\(log.path)'
        case "$1 $2" in
          "gist create") echo https://gist.github.com/someone/abc123 ;;
          "gist delete") \(delete) ;;
          "issue create") \(issue) ;;
          "api gists/abc123") case "$4" in .git_push_url) echo '\(gist.path)' ;; *) \(raw) ;; esac ;;
          *) exit 9 ;;
        esac
        """)
        return (GitHubCLI(gh: gh, git: git), log)
    }

    private static func calls(_ log: URL) -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private let report = FeedbackReport(title: "t", details: "d", facts: [], logs: [])
    private let png = Data([0x89, 0x50, 0x4E, 0x47])

    @Test @MainActor func closingTheFormDuringUploadFilesNothingAndDeletesTheGist() async throws {
        let folder = try Self.folder()
        let (github, log) = try await Self.fakeGitHub(in: folder, raw: "sleep 5")
        let submission = FeedbackSubmission(github: github)
        submission.send(report, screenshot: png)
        // The second lookup is the raw address, the last upload step, which this fake holds for five seconds.
        while Self.calls(log).filter({ $0 == "api gists/abc123" }).count < 2 { try await Task.sleep(for: .milliseconds(50)) }
        await submission.abandon()
        #expect(!Self.calls(log).contains("issue create"))
        #expect(Self.calls(log).last == "gist delete")
        #expect(submission.phase == .editing)
    }

    @Test @MainActor func aRetryAfterAFailedIssueReusesTheUploadedScreenshot() async throws {
        let folder = try Self.folder()
        let attempts = folder.appendingPathComponent("attempts")
        let (github, log) = try await Self.fakeGitHub(in: folder, issue: "echo x >> '\(attempts.path)'; [ $(wc -l < '\(attempts.path)') -ge 2 ] && echo https://github.com/psycoder-sup/Lekon/issues/42 || { echo 'HTTP 502' >&2; exit 1; }")
        let submission = FeedbackSubmission(github: github)
        submission.send(report, screenshot: png)
        await submission.finished()
        #expect(submission.phase == .failed("HTTP 502"))
        submission.send(report, screenshot: png)
        await submission.finished()
        #expect(submission.phase == .sent(URL(string: "https://github.com/psycoder-sup/Lekon/issues/42")!))
        #expect(Self.calls(log).filter { $0 == "gist create" }.count == 1)
        #expect(!Self.calls(log).contains("gist delete"))
        await submission.abandon()
        #expect(!Self.calls(log).contains("gist delete"))
    }

    @Test @MainActor func aDoubleSendWhileAnUnusedGistIsDeletedFilesOneIssue() async throws {
        let folder = try Self.folder()
        let attempts = folder.appendingPathComponent("attempts")
        let (github, log) = try await Self.fakeGitHub(in: folder, issue: "echo x >> '\(attempts.path)'; [ $(wc -l < '\(attempts.path)') -ge 2 ] && echo https://github.com/psycoder-sup/Lekon/issues/42 || { echo 'HTTP 403' >&2; exit 1; }", delete: "sleep 1")
        let submission = FeedbackSubmission(github: github)
        submission.send(report, screenshot: png)
        await submission.finished()
        #expect(submission.phase == .failed("HTTP 403"))
        submission.send(report, screenshot: nil)
        submission.send(report, screenshot: nil)
        await submission.finished()
        // A refused second send would leave a task this handle no longer reaches, still in the one-second delete.
        try await Task.sleep(for: .seconds(1.5))
        #expect(submission.phase == .sent(URL(string: "https://github.com/psycoder-sup/Lekon/issues/42")!))
        #expect(Self.calls(log).filter { $0 == "issue create" }.count == 2)
        #expect(Self.calls(log).filter { $0 == "gist delete" }.count == 1)
    }

    @Test @MainActor func closingAfterAFailedIssueDeletesTheUnusedGist() async throws {
        let folder = try Self.folder()
        let (github, log) = try await Self.fakeGitHub(in: folder, issue: "echo 'HTTP 403' >&2; exit 1")
        let submission = FeedbackSubmission(github: github)
        submission.send(report, screenshot: png)
        await submission.finished()
        #expect(submission.phase == .failed("HTTP 403"))
        await submission.abandon()
        #expect(Self.calls(log).last == "gist delete")
    }

    @Test @MainActor func anUploadThatFailsAfterPushingDeletesItsGist() async throws {
        let folder = try Self.folder()
        let (github, log) = try await Self.fakeGitHub(in: folder, raw: "echo 'not found' >&2; exit 1")
        await #expect(throws: CommandFailure(message: "not found")) { try await github.uploadScreenshot(png) }
        #expect(Self.calls(log).last == "gist delete")
    }

    private static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-feedback-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func script(in folder: URL, _ body: String) throws -> URL {
        let url = folder.appendingPathComponent("gh-\(UUID().uuidString)")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }
}
