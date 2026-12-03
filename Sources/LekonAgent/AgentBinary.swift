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
        /// Codex takes each model's tools from its model catalog, which its `--disable` flags do not fully reach. `{model_catalog_toml}` points it at a catalog of one entry, this one, for the chosen model.
        public var modelCatalogEntry: JSONValue?
        /// Variables set in the agent's environment, such as one that turns off a CLI feature that would send the user's own notes to the model.
        public var environment: [String: String]?
        /// Instruction files the CLI would read from its working directory or its `home`. Both folders are Lekon's own and outlive one run, so Lekon removes these from them before every launch.
        public var cleared: [String]?
        public var home: Home?

        /// Codex loads the user's global AGENTS.md from its state folder, and no flag turns that off. Lekon gives the CLI its own state folder, named by `variable`, so it never sees the user's global instructions or config there. Each `linked` file in it is a symlink to the user's copy in `$variable`, or else in `userDefault` under HOME, so the user's own sign-in still applies.
        public struct Home: Decodable, Sendable {
            public var variable: String
            public var userDefault: String
            public var linked: [String]
        }

        /// Removes each `cleared` file from `folder`, after checking that `folder` is a real directory and not a symlink to somewhere Lekon does not own.
        private func clear(_ folder: URL) throws {
            let manager = FileManager.default
            guard try manager.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType == .typeDirectory else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: folder.path]) }
            for name in cleared ?? [] {
                let path = folder.appendingPathComponent(name).path
                try? manager.removeItem(atPath: path)
                if (try? manager.attributesOfItem(atPath: path)) != nil { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: path]) }
            }
        }

        /// A nil model keeps the manifest's default. `{strict_schema_file}` is for a CLI that reads `ProposalRequest.strictSchema` from a path, and `{model_catalog_toml}` for one that reads `modelCatalog` from a path given as a `-c key=value` TOML string.
        public func arguments(schema: String, strictSchemaFile: URL? = nil, modelCatalogFile: URL? = nil, systemPrompt: String, model chosen: String? = nil) -> [String] {
            arguments.map { argument in
                switch argument {
                case "{model}": chosen ?? model
                case "{schema}": schema
                case "{strict_schema_file}": strictSchemaFile?.path ?? ""
                case "{system_prompt}": systemPrompt
                default: argument.replacingOccurrences(of: "{model_catalog_toml}", with: Self.tomlString(modelCatalogFile?.path ?? ""))
                }
            }
        }

        /// The arguments and environment for an agent that runs in `workingDirectory`, after writing the files and folder they name beside that folder, so the folder the agent runs in stays empty.
        /// `schema` and `strictSchema` default to the clarify request's; the morning request passes its own.
        public func launch(workingDirectory: URL, systemPrompt: String, schema: String = ProposalRequest.schema, strictSchema: String = ProposalRequest.strictSchema, model chosen: String? = nil, environment: [String: String]) throws -> (arguments: [String], environment: [String: String]) {
            func beside(_ suffix: String) -> URL { workingDirectory.deletingLastPathComponent().appendingPathComponent(workingDirectory.lastPathComponent + suffix) }
            let schemaFile = arguments.contains("{strict_schema_file}") ? beside(".schema.json") : nil
            let catalogFile = arguments.contains { $0.contains("{model_catalog_toml}") } ? beside(".models.json") : nil
            if let schemaFile { try Data(strictSchema.utf8).write(to: schemaFile, options: .atomic) }
            if let catalogFile { try modelCatalog(model: chosen ?? model, systemPrompt: systemPrompt).write(to: catalogFile, options: .atomic) }
            try clear(workingDirectory)
            var environment = environment.merging(self.environment ?? [:]) { $1 }
            if let home {
                let manager = FileManager.default
                let folder = beside(".home")
                let user = environment[home.variable].map { URL(fileURLWithPath: $0, isDirectory: true) }
                    ?? URL(fileURLWithPath: environment["HOME"] ?? NSHomeDirectory(), isDirectory: true).appendingPathComponent(home.userDefault, isDirectory: true)
                try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try clear(folder)
                for name in home.linked {
                    let link = folder.appendingPathComponent(name).path
                    let target = user.appendingPathComponent(name).path
                    guard (try? manager.destinationOfSymbolicLink(atPath: link)) != target else { continue }
                    let temporary = folder.appendingPathComponent(".\(name).\(UUID().uuidString)").path
                    try manager.createSymbolicLink(atPath: temporary, withDestinationPath: target)
                    guard rename(temporary, link) == 0 else {
                        let code = errno
                        unlink(temporary)
                        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                    }
                }
                environment[home.variable] = folder.path
            }
            return (arguments(schema: schema, strictSchemaFile: schemaFile, modelCatalogFile: catalogFile, systemPrompt: systemPrompt, model: chosen), environment)
        }

        /// A Codex model catalog holding only `model`, built from `modelCatalogEntry`.
        public func modelCatalog(model: String, systemPrompt: String) throws -> Data {
            guard case .object(var fields) = modelCatalogEntry else { throw CocoaError(.coderValueNotFound) }
            fields["slug"] = .string(model)
            fields["display_name"] = .string(model)
            fields["base_instructions"] = .string(systemPrompt)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(JSONValue.object(["models": .array([.object(fields)])]))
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
        /// The morning request reads the whole next-action list, so it gets longer than one clarification.
        public var morningTimeoutSeconds: Double
        /// A quick capture command waits in the open capture bar, so it gets less than the morning request.
        public var commandTimeoutSeconds: Double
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
        guard let result = try? await capture(executable, arguments, environment: environment, timeout: timeout), result.status == 0, !Task.isCancelled else { return nil }
        return result.output
    }

    /// Runs a command in its own process group. A timeout or the calling task's cancellation kills the whole group, and once the command exits its group is killed too, so a descendant holding a pipe open cannot stall the read; draining stops half a second after exit regardless. Each stream keeps its first 64 KB. Throws `CancellationError` when cancelled.
    public static func capture(_ executable: URL, _ arguments: [String], environment: [String: String], directory: URL? = nil, timeout: Duration) async throws -> CommandResult {
        try Task.checkCancellation()
        let child = try ChildProcess.spawn(executable, arguments, environment: environment, directory: directory)
        try? child.input.close()
        let result = await withTaskCancellationHandler {
            let collected = Task { await Self.collect(child.output) }
            let collectedErrors = Task { await Self.collect(child.errors) }
            let watchdog = Task {
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                child.signalGroup(SIGKILL)
            }
            let raw = await child.waitForExit()
            watchdog.cancel()
            let drainLimit = Task {
                try? await Task.sleep(for: .milliseconds(500))
                collected.cancel()
                collectedErrors.cancel()
            }
            let output = await collected.value, errors = await collectedErrors.value
            drainLimit.cancel()
            // A normal exit keeps its code; a signal reads as 128 plus the signal, as a shell reports it.
            let status = raw & 0x7f == 0 ? (raw >> 8) & 0xff : 128 + (raw & 0x7f)
            return CommandResult(status: status, output: String(decoding: output, as: UTF8.self), errors: String(decoding: errors, as: UTF8.self))
        } onCancel: {
            child.signalGroup(SIGKILL)
        }
        try Task.checkCancellation()
        return result
    }

    private static func collect(_ handle: FileHandle) async -> Data {
        var data = Data()
        for await chunk in ChildProcess.chunks(handle) where data.count < outputLimit { data.append(chunk) }
        return data.prefix(outputLimit)
    }
}

public struct CommandResult: Sendable {
    public var status: Int32
    public var output: String
    public var errors: String
}

/// Any JSON value, for manifest fields Lekon hands to a vendor CLI without modelling them.
public indirect enum JSONValue: Codable, Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): value.rounded() == value && abs(value) < 1e15 ? try container.encode(Int64(value)) : try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}
