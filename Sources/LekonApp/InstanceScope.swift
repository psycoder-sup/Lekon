import AppKit
import Foundation
import LekonCore

/// Where an app instance keeps its settings and agent working folder. A verified e2e instance gets its own, so a test run never writes into the real app's preferences. A stale E2E_INSTANCE without an isolated database stays on the standard scope.
struct InstanceScope: @unchecked Sendable {
    let defaults: UserDefaults
    let agentDirectory: URL?
    let isolated: Bool

    static let standard = InstanceScope(defaults: .standard, agentDirectory: nil, isolated: false)

    static let current: InstanceScope = {
        #if DEBUG
        resolve(environment: ProcessInfo.processInfo.environment)
        #else
        standard
        #endif
    }()

    /// `suiteRoot` lets a test keep the preferences file out of ~/Library/Preferences.
    static func resolve(environment: [String: String], home: URL = FileManager.default.homeDirectoryForCurrentUser, suiteRoot: URL? = nil) -> InstanceScope {
        guard case .success = DatabaseIsolation.verify(environment: environment, home: home), let raw = environment["E2E_INSTANCE"] else { return standard }
        let instance = String(raw.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "-" })
        let suite = suiteRoot.map { $0.appendingPathComponent("app.lekon.mac.e2e.\(instance)").path } ?? "app.lekon.mac.e2e.\(instance)"
        guard let defaults = UserDefaults(suiteName: suite) else { return standard }
        return InstanceScope(defaults: defaults, agentDirectory: home.appendingPathComponent("Library/Application Support/Lekon/agent-e2e-\(instance)", isDirectory: true), isolated: true)
    }

    /// A verified instance writes its own pid where the harness asked, so the harness never has to guess which process is its app.
    @discardableResult
    static func recordPid(environment: [String: String], scope: InstanceScope, pid: Int32 = ProcessInfo.processInfo.processIdentifier) -> Bool {
        guard scope.isolated, let path = environment["E2E_APP_PID_FILE"], !path.isEmpty else { return false }
        guard let instance = environment["E2E_INSTANCE"], let nonce = environment["E2E_LAUNCH_NONCE"], !nonce.isEmpty, nonce.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }), isInstanceStateFile(path, instance: instance) else {
            FileHandle.standardError.write(Data("E2E pid file refused: \(path)\n".utf8))
            return false
        }
        return (try? "\(pid) \(nonce)\n".write(toFile: path, atomically: true, encoding: .utf8)) != nil
    }

    /// The harness keeps an instance's files in <tmp>/e2e-lekon/<instance>. Anything else, or a symlinked file, is not the harness asking.
    static func isInstanceStateFile(_ path: String, instance: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        guard url.lastPathComponent == "app.self.pid", (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) == nil else { return false }
        let directory = url.deletingLastPathComponent().resolvingSymlinksInPath()
        return directory.lastPathComponent == instance && directory.deletingLastPathComponent().lastPathComponent == "e2e-lekon"
    }

    /// An accessory app never activates, so a test instance cannot take focus from whatever the user is typing in. Set before launch finishes, because the app is otherwise activated as a regular app first.
    var launchActivationPolicy: NSApplication.ActivationPolicy? { isolated ? .accessory : nil }
}
