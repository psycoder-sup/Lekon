import Darwin
import Foundation

struct AgentLaunch: Sendable {
    var executable: URL
    var arguments: [String]
    var workingDirectory: URL
    var environment: [String: String]
    var signedOutPatterns: [String] = []
    var wire: AgentWire = .claudeStreamJSON
}

/// How a backend takes the request on stdin and reports progress on stdout.
public enum AgentWire: String, Decodable, Sendable {
    /// `claude -p --input-format stream-json`: one user message line in, stream-json events out.
    case claudeStreamJSON = "claude_stream_json"
    /// `codex exec --json -`: the prompt as plain text until EOF, JSONL thread events out.
    case codexExec = "codex_exec"

    func encode(_ message: String) -> Data {
        switch self {
        case .claudeStreamJSON:
            let line: [String: Any] = ["type": "user", "message": ["role": "user", "content": message]]
            return ((try? JSONSerialization.data(withJSONObject: line)) ?? Data()) + Data("\n".utf8)
        case .codexExec:
            return Data(message.utf8)
        }
    }

    func parse(_ line: Data) -> StreamEvent? {
        switch self {
        case .claudeStreamJSON: StreamEvent.parse(line)
        case .codexExec: StreamEvent.parseCodex(line)
        }
    }
}

enum SessionOutcome: Equatable, Sendable {
    case answered(Data)
    case notSignedIn
    case rateLimited(resetsAt: Date?)
    case failed(String)
    case timedOut
    case cancelled
}

struct SessionResult: Equatable, Sendable {
    var outcome: SessionOutcome
    var model: String?
}

struct SessionExit: Sendable {
    var servedRequest: Bool
    var signedOut: Bool
    var stderrTail: String
}

enum StreamEvent: Equatable {
    case initialized(model: String?)
    case message(String)
    case rateLimit(rejected: Bool, resetsAt: Date?)
    case result(isError: Bool, text: String?, errors: [String], structuredOutput: Data?, apiErrorStatus: Int?)

    static func parse(_ line: Data) -> StreamEvent? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        switch object["type"] as? String {
        case "system" where object["subtype"] as? String == "init":
            return .initialized(model: object["model"] as? String)
        case "rate_limit_event":
            let info = object["rate_limit_info"] as? [String: Any] ?? [:]
            return .rateLimit(rejected: info["status"] as? String == "rejected", resetsAt: (info["resetsAt"] as? Double).map(Date.init(timeIntervalSince1970:)))
        case "result":
            let output = object["structured_output"].flatMap { $0 is NSNull ? nil : try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) }
            let errors = (object["errors"] as? [Any] ?? []).compactMap { ($0 as? String) ?? (($0 as? [String: Any])?["message"] as? String) }
            return .result(isError: object["is_error"] as? Bool ?? false, text: object["result"] as? String, errors: errors, structuredOutput: output, apiErrorStatus: object["api_error_status"] as? Int)
        default:
            return nil
        }
    }

    /// Codex retries a failed connection for half a minute, so a 401 or 429 on the first `error` event ends the request at once.
    static func parseCodex(_ line: Data) -> StreamEvent? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        switch object["type"] as? String {
        case "item.completed":
            guard let item = object["item"] as? [String: Any], item["type"] as? String == "agent_message", let text = item["text"] as? String else { return nil }
            return .message(text)
        case "turn.completed":
            return .result(isError: false, text: nil, errors: [], structuredOutput: nil, apiErrorStatus: nil)
        case "turn.failed":
            let message = (object["error"] as? [String: Any])?["message"] as? String
            return .result(isError: true, text: message, errors: [], structuredOutput: nil, apiErrorStatus: message.flatMap(httpStatus))
        case "error":
            guard let message = object["message"] as? String, let status = httpStatus(message), status == 401 || status == 429 else { return nil }
            return .result(isError: true, text: message, errors: [], structuredOutput: nil, apiErrorStatus: status)
        default:
            return nil
        }
    }

    private static func httpStatus(_ message: String) -> Int? {
        message.firstMatch(of: /status (\d{3})/).flatMap { Int($0.output.1) }
    }
}

struct StreamReader {
    private struct Rejection { var resetsAt: Date? }
    let signedOutPatterns: [String]
    private(set) var model: String?
    private var rejection: Rejection?
    private var lastMessage: String?

    init(signedOutPatterns: [String]) { self.signedOutPatterns = signedOutPatterns }

    func reportsSignedOut(_ text: String) -> Bool {
        signedOutPatterns.contains { phrase in
            let pattern = "(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: phrase) + "(?![A-Za-z0-9])"
            return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    mutating func consume(_ event: StreamEvent) -> SessionOutcome? {
        switch event {
        case .initialized(let model):
            self.model = model
            return nil
        case .message(let text):
            lastMessage = text
            return nil
        case .rateLimit(let rejected, let resetsAt):
            rejection = rejected ? Rejection(resetsAt: resetsAt) : nil
            return nil
        case .result(let isError, let text, let errors, let output, let status):
            if isError {
                if let rejection { return .rateLimited(resetsAt: rejection.resetsAt) }
                if status == 429 { return .rateLimited(resetsAt: nil) }
                let messages = [text].compactMap { $0 } + errors
                if status == 401 || messages.contains(where: reportsSignedOut) { return .notSignedIn }
                return .failed(messages.first ?? "The agent reported an error.")
            }
            if let output { return .answered(output) }
            if let text = text ?? lastMessage { return .answered(Data(text.utf8)) }
            return .failed("The agent finished without an answer.")
        }
    }
}

actor AgentSession {
    enum State: Equatable { case spawning, spare, busy(UUID), exited(String) }
    static let lineLimit = 1 << 20
    static let sessionLimit = 4 << 20
    private static let stderrTailLimit = 4096
    private static let drainGrace: Duration = .milliseconds(250)
    static let killGrace: Duration = .seconds(1)

    private(set) var state: State = .spawning
    let spawnedAt = Date()
    private let child: ChildProcess
    private var reader: StreamReader
    private var pending = Data()
    private var received = 0
    private var stderrTail = Data()
    private var stdoutClosed = false
    private var servedRequest = false
    private var cancelRequested = false
    private var waiter: CheckedContinuation<SessionResult, Never>?
    private var deadline: Task<Void, Never>?
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []
    private let onExit: @Sendable (SessionExit) async -> Void

    private let wire: AgentWire

    private init(child: ChildProcess, signedOutPatterns: [String], wire: AgentWire, onExit: @escaping @Sendable (SessionExit) async -> Void) {
        self.child = child; self.onExit = onExit; self.wire = wire; reader = StreamReader(signedOutPatterns: signedOutPatterns)
    }

    static func launch(_ launch: AgentLaunch, onExit: @escaping @Sendable (SessionExit) async -> Void) throws -> AgentSession {
        let child = try ChildProcess.spawn(launch.executable, launch.arguments, environment: launch.environment, directory: launch.workingDirectory)
        let session = AgentSession(child: child, signedOutPatterns: launch.signedOutPatterns, wire: launch.wire, onExit: onExit)
        Task { await session.watch() }
        return session
    }

    nonisolated var processIdentifier: Int32 { child.pid }

    private func watch() async {
        if state == .spawning { state = .spare }
        let output = Task { [child] in
            for await chunk in ChildProcess.chunks(child.output) { self.receive(chunk) }
            self.outputClosed()
        }
        let errors = Task { [child] in
            for await chunk in ChildProcess.chunks(child.errors) { self.receiveErrors(chunk) }
        }
        let status = await child.waitForExit()
        if !stdoutClosed { try? await Task.sleep(for: Self.drainGrace) }
        output.cancel()
        errors.cancel()
        finish(status: status)
        await onExit(SessionExit(servedRequest: servedRequest, signedOut: reader.reportsSignedOut(tailText), stderrTail: tailText))
    }

    private var tailText: String { String(decoding: stderrTail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }

    private func receive(_ chunk: Data) {
        if case .exited = state { return }
        guard count(chunk.count) else { return }
        pending.append(chunk)
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = Data(pending[pending.startIndex..<newline])
            pending.removeSubrange(pending.startIndex...newline)
            if let event = wire.parse(line), let outcome = reader.consume(event) { resolve(outcome) }
        }
        if pending.count > Self.lineLimit { overflow() }
    }

    private func receiveErrors(_ chunk: Data) {
        guard count(chunk.count) else { return }
        stderrTail.append(chunk)
        if stderrTail.count > Self.stderrTailLimit { stderrTail.removeFirst(stderrTail.count - Self.stderrTailLimit) }
    }

    private func count(_ bytes: Int) -> Bool {
        received += bytes
        guard received <= Self.sessionLimit else {
            overflow()
            return false
        }
        return true
    }

    private func overflow() {
        pending.removeAll()
        resolve(.failed("The agent's output was too large."))
        child.signalGroup(SIGKILL)
    }

    private func outputClosed() { stdoutClosed = true }

    private func finish(status: Int32) {
        state = .exited("status \(status)")
        if waiter != nil {
            let tail = tailText
            resolve(reader.reportsSignedOut(tail) ? .notSignedIn : .failed(tail.isEmpty ? "The agent exited before it answered." : tail))
        }
        exitWaiters.forEach { $0.resume() }
        exitWaiters.removeAll()
    }

    private func resolve(_ outcome: SessionOutcome) {
        deadline?.cancel()
        deadline = nil
        waiter?.resume(returning: SessionResult(outcome: outcome, model: reader.model))
        waiter = nil
    }

    func run(_ message: String, timeout: Duration) async -> SessionResult {
        if cancelRequested { return SessionResult(outcome: .cancelled, model: nil) }
        guard state == .spawning || state == .spare else { return SessionResult(outcome: .failed("The agent process is no longer available."), model: nil) }
        state = .busy(UUID())
        servedRequest = true
        let data = wire.encode(message)
        return await withCheckedContinuation { continuation in
            waiter = continuation
            deadline = Task { [weak self] in
                try? await Task.sleep(for: timeout, tolerance: .milliseconds(10))
                guard !Task.isCancelled else { return }
                await self?.expire()
            }
            let input = child.input
            DispatchQueue.global().async {
                try? input.write(contentsOf: data)
                try? input.close()
            }
        }
    }

    private func expire() {
        guard waiter != nil else { return }
        resolve(.timedOut)
        end(with: SIGINT)
    }

    func cancel() {
        if case .exited = state { return }
        cancelRequested = true
        guard waiter != nil else { return }
        resolve(.cancelled)
        end(with: SIGINT)
    }

    nonisolated var hasExited: Bool { child.hasExited }

    nonisolated func killNow() { child.signalGroup(SIGKILL) }

    func terminate(grace: Duration = AgentSession.killGrace) async {
        cancelRequested = true
        resolve(.cancelled)
        if case .exited = state { return }
        end(with: SIGTERM, grace: grace)
        await withCheckedContinuation { exitWaiters.append($0) }
    }

    // An idle `claude` ignores SIGINT for over a second, so every stop escalates to SIGKILL.
    private func end(with signal: Int32, grace: Duration = AgentSession.killGrace) {
        child.signalGroup(signal)
        Task { [child] in
            try? await Task.sleep(for: grace)
            child.signalGroup(SIGKILL)
        }
    }
}
