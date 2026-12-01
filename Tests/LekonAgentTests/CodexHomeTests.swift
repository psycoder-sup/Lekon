import Darwin
import Foundation
import Testing
import LekonAgent
import LekonCore

private let fakeAgent = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/fake-agent")

/// A temporary root with a user home and Lekon's agent folder; `home` is the Codex home Lekon owns beside it.
private struct Folders {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-codex-home-tests-\(UUID().uuidString)")
    var user: URL { root.appendingPathComponent("user") }
    var agent: URL { root.appendingPathComponent("agent") }
    var home: URL { root.appendingPathComponent("agent.home") }
    var auth: String { user.appendingPathComponent(".codex/auth.json").path }

    func launch() throws -> [String: String] {
        let backend = try #require(AgentManifest.bundled.backend(.codex))
        return try backend.launch(workingDirectory: agent, systemPrompt: "prompt", environment: ["HOME": user.path]).environment
    }

    func inode(_ path: String) -> ino_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_ino : nil
    }
}

@Suite struct CodexHomeTests {
    @Test func aCorrectAuthLinkIsKeptAndAWrongOneIsRepaired() throws {
        let folders = Folders()
        try FileManager.default.createDirectory(at: folders.agent, withIntermediateDirectories: true)
        let environment = try folders.launch()
        #expect(environment["CODEX_HOME"] == folders.home.path)
        let link = folders.home.appendingPathComponent("auth.json").path
        let first = try #require(folders.inode(link))
        _ = try folders.launch()
        #expect(folders.inode(link) == first)
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/somewhere/else.json")
        _ = try folders.launch()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == folders.auth)
    }

    @Test func concurrentLaunchesIntoOneHomeAllSucceed() throws {
        let folders = Folders()
        try FileManager.default.createDirectory(at: folders.agent, withIntermediateDirectories: true)
        let failures = Failures()
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            do {
                if index % 3 == 0 { try? FileManager.default.removeItem(atPath: folders.home.appendingPathComponent("auth.json").path) }
                _ = try folders.launch()
            } catch { failures.add(error) }
        }
        #expect(failures.all.isEmpty, "\(failures.all.first.map { "\($0)" } ?? "")")
        _ = try folders.launch()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: folders.home.appendingPathComponent("auth.json").path) == folders.auth)
    }

    @Test func staleInstructionsInTheOwnedHomeAreRemovedAndCodexStateIsKept() throws {
        let folders = Folders()
        try FileManager.default.createDirectory(at: folders.agent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folders.home, withIntermediateDirectories: true)
        for name in ["AGENTS.md", "AGENTS.override.md", "state_5.sqlite"] {
            try Data("STALE".utf8).write(to: folders.home.appendingPathComponent(name))
        }
        _ = try folders.launch()
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: folders.home.path))
        #expect(names == ["auth.json", "state_5.sqlite"])
    }

    @Test func staleInstructionsInTheWorkingDirectoryAreRemoved() throws {
        let folders = Folders()
        try FileManager.default.createDirectory(at: folders.agent, withIntermediateDirectories: true)
        for name in ["AGENTS.md", "AGENTS.override.md"] {
            try Data("STALE".utf8).write(to: folders.agent.appendingPathComponent(name))
        }
        _ = try folders.launch()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folders.agent.path).isEmpty)
    }

    @Test func aSymlinkedWorkingDirectoryIsRefusedAndItsTargetIsUntouched() throws {
        let folders = Folders()
        let elsewhere = folders.root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try Data("KEEP".utf8).write(to: elsewhere.appendingPathComponent("AGENTS.md"))
        try FileManager.default.createSymbolicLink(at: folders.agent, withDestinationURL: elsewhere)
        #expect(throws: (any Error).self) { try folders.launch() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path) == ["AGENTS.md"])
    }

    @Test func aSymlinkedOwnedHomeIsRefusedAndItsTargetIsUntouched() throws {
        let folders = Folders()
        try FileManager.default.createDirectory(at: folders.agent, withIntermediateDirectories: true)
        let elsewhere = folders.root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try Data("KEEP".utf8).write(to: elsewhere.appendingPathComponent("AGENTS.md"))
        try FileManager.default.createSymbolicLink(at: folders.home, withDestinationURL: elsewhere)
        #expect(throws: (any Error).self) { try folders.launch() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path) == ["AGENTS.md"])
    }

    @Test func aHomeThatCannotBePreparedIsAFailureNotAMissingBinary() async throws {
        let folders = Folders()
        try FileManager.default.createDirectory(at: folders.root.appendingPathComponent("elsewhere"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folders.home, withDestinationURL: folders.root.appendingPathComponent("elsewhere"))
        let store = try LekonStore.open(databaseURL: folders.root.appendingPathComponent("db.sqlite"), origin: "tests")
        var configuration = ProposalEngine.Configuration(binaryOverride: fakeAgent, workingDirectory: folders.agent)
        configuration.kind = .codex
        configuration.environment["HOME"] = folders.user.path
        let availability = await ProposalEngine(store: store, configuration: configuration).start()
        guard case .failed = availability else {
            Issue.record("expected .failed, got \(availability)")
            return
        }
    }
}

private final class Failures: @unchecked Sendable {
    private let lock = NSLock()
    private var errors: [any Error] = []
    func add(_ error: any Error) { lock.withLock { errors.append(error) } }
    var all: [any Error] { lock.withLock { errors } }
}
