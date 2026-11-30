import Darwin
import Foundation
import LekonCore

extension AgentKind {
    public var productName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        }
    }
}

public enum AgentAvailability: Equatable, Sendable {
    case ready(URL, version: String)
    case notInstalled
    case notSignedIn
    case unsupportedVersion(String)
    case failed(String)
}

public struct AgentManifest: Decodable, Sendable {
    public struct Backend: Decodable, Sendable {
        public var executable: String
        public var wire: AgentWire
        public var minimumVersion: String
        public var model: String
        public var signedOutPatterns: [String]
        public var arguments: [String]

        /// A nil model keeps the manifest's default. `{strict_schema_file}` is for a CLI that reads `ProposalRequest.strictSchema` from a path, and `{system_prompt_toml}` for one that takes the prompt as a `-c key=value` TOML string.
        public func arguments(schema: String, strictSchemaFile: URL? = nil, systemPrompt: String, model chosen: String? = nil) -> [String] {
            arguments.map { argument in
                switch argument {
                case "{model}": chosen ?? model
                case "{schema}": schema
                case "{strict_schema_file}": strictSchemaFile?.path ?? ""
                case "{system_prompt}": systemPrompt
                default: argument.replacingOccurrences(of: "{system_prompt_toml}", with: Self.tomlString(systemPrompt))
                }
            }
        }

        /// A JSON string literal without escaped slashes is also a TOML basic string.
        static func tomlString(_ value: String) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("\"\"".utf8)
            return String(decoding: data, as: UTF8.self)
        }
    }
    public struct Pool: Decodable, Sendable {
        public var defaultMaxWorkers: Int
        public var minWorkers: Int
        public var maxWorkers: Int
        public var requestTimeoutSeconds: Double
        public var idleExitSeconds: Double
    }
    public var backends: [String: Backend]
    public var systemPrompt: String
    public var pool: Pool

    public func backend(_ kind: AgentKind) -> Backend? { backends[kind.rawValue] }

    public static let bundled: AgentManifest = {
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let url = Bundle.module.url(forResource: "AgentManifest", withExtension: "json")!
            return try decoder.decode(AgentManifest.self, from: Data(contentsOf: url))
        } catch {
            fatalError("AgentManifest.json is part of the build and must decode: \(error)")
        }
    }()
}

public enum AgentBinary {
    public static var environmentOverride: URL? {
        guard let path = ProcessInfo.processInfo.environment["LEKON_AGENT_BINARY"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
    }

    public static func locate(kind: AgentKind, override: URL? = environmentOverride, manifest: AgentManifest = .bundled, environment: [String: String] = AgentEnvironment.child(from: ProcessInfo.processInfo.environment)) async -> AgentAvailability {
        guard let backend = manifest.backend(kind) else { return .notInstalled }
        let environment = AgentEnvironment.withoutSecrets(environment)
        let candidate: URL?
        if let override {
            candidate = FileManager.default.isExecutableFile(atPath: override.path) ? override : nil
        } else {
            candidate = await find(backend.executable, environment: environment)
        }
        guard let candidate else { return .notInstalled }
        guard let output = await run(candidate, ["--version"], environment: environment), let version = parseVersion(output) else { return .notInstalled }
        return isAtLeast(version, backend.minimumVersion) ? .ready(candidate, version: version) : .unsupportedVersion(version)
    }

    /// The common install folders first, then the user's login shell, which a GUI app's own `PATH` lacks.
    public static func find(_ name: String, environment: [String: String] = AgentEnvironment.child(from: ProcessInfo.processInfo.environment)) async -> URL? {
        if let fixed = searchFixedLocations(name) { return fixed }
        return await searchLoginShell(name, environment: AgentEnvironment.withoutSecrets(environment))
    }

    /// Standard output of a run that exits 0 within ten seconds, else nil. Output past 64 KB is dropped.
    public static func output(of executable: URL, _ arguments: [String], environment: [String: String] = AgentEnvironment.child(from: ProcessInfo.processInfo.environment)) async -> String? {
        await run(executable, arguments, environment: AgentEnvironment.withoutSecrets(environment))
    }

    private static func searchFixedLocations(_ name: String) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let directories = [home.appendingPathComponent(".local/bin"), URL(fileURLWithPath: "/opt/homebrew/bin"), URL(fileURLWithPath: "/usr/local/bin")]
        return directories.map { $0.appendingPathComponent(name) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static func searchLoginShell(_ name: String, environment: [String: String]) async -> URL? {
        guard let output = await run(URL(fileURLWithPath: "/bin/zsh"), ["-lc", "command -v \(name)"], environment: environment) else { return nil }
        let path = output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").last.map(String.init) ?? ""
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func parseVersion(_ output: String) -> String? {
        output.firstMatch(of: /\d+(\.\d+)+/).map { String($0.output.0) }
    }

    static func isAtLeast(_ version: String, _ minimum: String) -> Bool {
        let a = version.split(separator: ".").map { Int($0) ?? 0 }, b = minimum.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0, y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return true
    }

    private static let outputLimit = 64 * 1024

    private static func run(_ executable: URL, _ arguments: [String], environment: [String: String], timeout: Duration = .seconds(10)) async -> String? {
        guard !Task.isCancelled, let child = try? ChildProcess.spawn(executable, arguments, environment: environment, directory: nil) else { return nil }
        try? child.input.close()
        return await withTaskCancellationHandler {
            let collected = Task {
                var data = Data()
                for await chunk in ChildProcess.chunks(child.output) where data.count < outputLimit { data.append(chunk) }
                return data
            }
            let drained = Task { for await _ in ChildProcess.chunks(child.errors) {} }
            let watchdog = Task {
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                child.signalGroup(SIGKILL)
            }
            let status = await child.waitForExit()
            watchdog.cancel()
            let drainLimit = Task {
                try? await Task.sleep(for: .milliseconds(500))
                collected.cancel()
                drained.cancel()
            }
            let data = await collected.value
            drainLimit.cancel()
            drained.cancel()
            guard status == 0, !Task.isCancelled else { return nil }
            return String(decoding: data, as: UTF8.self)
        } onCancel: {
            child.signalGroup(SIGKILL)
        }
    }
}
