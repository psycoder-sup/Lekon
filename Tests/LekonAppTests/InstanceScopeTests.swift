import Foundation
import Testing
@testable import LekonApp

private let suiteRoot = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-scope-suites-\(UUID().uuidString)", isDirectory: true)

@Suite struct InstanceScopeTests {
    @Test func anE2EInstanceGetsItsOwnDefaultsAndAgentFolder() {
        let instance = "scope-\(UUID().uuidString.prefix(8))"
        let home = URL(fileURLWithPath: "/tmp/lekon-scope-home")
        let scope = InstanceScope.resolve(environment: ["E2E_INSTANCE": instance, "LEKON_DATABASE_PATH": "/tmp/x.sqlite"], home: home, suiteRoot: suiteRoot)
        scope.defaults.set("claude_code", forKey: SuggestionsPreferences.choiceKey)
        #expect(scope.defaults.string(forKey: SuggestionsPreferences.choiceKey) == "claude_code")
        #expect(UserDefaults.standard.string(forKey: "suggestionsChoice") != "claude_code" || UserDefaults.standard.string(forKey: "suggestionsChoice") == nil)
        #expect(UserDefaults(suiteName: suiteRoot.appendingPathComponent("app.lekon.mac.e2e.\(instance)").path)?.string(forKey: SuggestionsPreferences.choiceKey) == "claude_code")
        #expect(scope.agentDirectory == home.appendingPathComponent("Library/Application Support/Lekon/agent-e2e-\(instance)", isDirectory: true))
    }

    @Test func withoutAnInstanceTheStandardDefaultsAndDefaultFolderApply() {
        let scope = InstanceScope.resolve(environment: [:])
        #expect(scope.defaults === UserDefaults.standard)
        #expect(scope.agentDirectory == nil)
        #expect(InstanceScope.resolve(environment: ["E2E_INSTANCE": ""]).agentDirectory == nil)
    }

    @Test func anUnsafeInstanceNameCannotEscapeTheFolder() {
        let scope = InstanceScope.resolve(environment: ["E2E_INSTANCE": "../a b/é", "LEKON_DATABASE_PATH": "/tmp/x.sqlite"], home: URL(fileURLWithPath: "/tmp/h"), suiteRoot: suiteRoot)
        #expect(scope.agentDirectory?.lastPathComponent == "agent-e2e----a-b--")
        #expect(scope.agentDirectory?.deletingLastPathComponent().path == "/tmp/h/Library/Application Support/Lekon")
    }

    @Test func preferencesReadFromTheScopedDefaults() {
        let instance = "scope-\(UUID().uuidString.prefix(8))"
        let scope = InstanceScope.resolve(environment: ["E2E_INSTANCE": instance, "LEKON_DATABASE_PATH": "/tmp/x.sqlite"], suiteRoot: suiteRoot)
        scope.defaults.set(true, forKey: SuggestionsPreferences.noticeKey(.claudeCode))
        scope.defaults.set("claude_code", forKey: SuggestionsPreferences.choiceKey)
        #expect(SuggestionsPreferences.load(from: scope.defaults).choice == .claudeCode)
    }

    @Test func onlyAVerifiedInstanceRecordsItsPidAndNonceInItsStateDirectory() throws {
        let instance = "pid\(UUID().uuidString.prefix(6))"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("e2e-lekon/\(instance)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("app.self.pid")
        let environment = ["E2E_APP_PID_FILE": file.path, "E2E_INSTANCE": instance, "E2E_LAUNCH_NONCE": "abc-123"]
        #expect(!InstanceScope.recordPid(environment: environment, scope: .standard, pid: 4242))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let scope = InstanceScope.resolve(environment: ["E2E_INSTANCE": instance, "LEKON_DATABASE_PATH": "/tmp/x.sqlite"], suiteRoot: suiteRoot)
        #expect(!InstanceScope.recordPid(environment: [:], scope: scope, pid: 4242))
        #expect(InstanceScope.recordPid(environment: environment, scope: scope, pid: 4242))
        #expect(try String(contentsOf: file, encoding: .utf8) == "4242 abc-123\n")
    }

    @Test func aPidFileOutsideTheInstanceStateDirectoryIsRefused() throws {
        let instance = "pid\(UUID().uuidString.prefix(6))"
        let root = FileManager.default.temporaryDirectory
        let scope = InstanceScope.resolve(environment: ["E2E_INSTANCE": instance, "LEKON_DATABASE_PATH": "/tmp/x.sqlite"], suiteRoot: suiteRoot)
        let stray = root.appendingPathComponent("stray-\(instance)", isDirectory: true)
        let peer = root.appendingPathComponent("e2e-lekon/other-\(instance)", isDirectory: true)
        let state = root.appendingPathComponent("e2e-lekon/\(instance)", isDirectory: true)
        for directory in [stray, peer, state] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        defer { for directory in [stray, peer, state] { try? FileManager.default.removeItem(at: directory) } }
        let victim = root.appendingPathComponent("victim-\(instance)")
        try "keep".write(to: victim, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: state.appendingPathComponent("app.self.pid"), withDestinationURL: victim)
        let attempts = [stray.appendingPathComponent("app.self.pid"), peer.appendingPathComponent("app.self.pid"), state.appendingPathComponent("other.pid"), state.appendingPathComponent("app.self.pid"), URL(fileURLWithPath: "/etc/hosts")]
        for target in attempts {
            let environment = ["E2E_APP_PID_FILE": target.path, "E2E_INSTANCE": instance, "E2E_LAUNCH_NONCE": "n1"]
            #expect(!InstanceScope.recordPid(environment: environment, scope: scope, pid: 1), "\(target.path)")
        }
        #expect(try String(contentsOf: victim, encoding: .utf8) == "keep")
        #expect(!InstanceScope.recordPid(environment: ["E2E_APP_PID_FILE": state.appendingPathComponent("x").path, "E2E_INSTANCE": instance], scope: scope, pid: 1))
    }

    @Test func aStaleInstanceWithoutAnIsolatedDatabaseStaysOnTheStandardScope() {
        let home = URL(fileURLWithPath: "/tmp/lekon-scope-home")
        for environment in [["E2E_INSTANCE": "stale"], ["E2E_INSTANCE": "stale", "LEKON_DATABASE_PATH": home.appendingPathComponent("Library/Application Support/Lekon/lekon.sqlite").path]] {
            let scope = InstanceScope.resolve(environment: environment, home: home)
            #expect(scope.defaults === UserDefaults.standard); #expect(scope.agentDirectory == nil); #expect(!scope.isolated)
            #expect(scope.launchActivationPolicy == nil)
        }
    }

    @Test func aVerifiedInstanceLaunchesAsAnAccessoryApp() {
        let instance = "scope-\(UUID().uuidString.prefix(8))"
        let scope = InstanceScope.resolve(environment: ["E2E_INSTANCE": instance, "LEKON_DATABASE_PATH": "/tmp/x.sqlite"], suiteRoot: suiteRoot)
        #expect(scope.isolated); #expect(scope.launchActivationPolicy == .accessory)
    }
}
