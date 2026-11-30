import Foundation
import LekonAgent
import LekonCore

enum SuggestionsChoice: String, CaseIterable, Identifiable, Sendable {
    case off, claudeCode = "claude_code", codex

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: "Off"
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        }
    }

    var kind: AgentKind? {
        switch self {
        case .off, .codex: nil
        case .claudeCode: .claudeCode
        }
    }

    var vendor: String? {
        switch self {
        case .off: nil
        case .claudeCode: "Anthropic"
        case .codex: "OpenAI"
        }
    }

    var isSelectable: Bool { self != .codex }
    var note: String? { self == .codex ? "Coming soon" : nil }

    /// The models offered for this agent. An empty id runs the manifest's default.
    var models: [ModelOption] {
        switch self {
        case .off, .codex: []
        case .claudeCode: [
            ModelOption(id: "", label: "Default (\(AgentManifest.bundled.backend(.claudeCode)?.model.capitalized ?? "CLI"))"),
            ModelOption(id: "sonnet", label: "Sonnet"),
            ModelOption(id: "opus", label: "Opus"),
            ModelOption(id: "fable", label: "Fable"),
        ]
        }
    }
}

struct ModelOption: Identifiable, Hashable, Sendable {
    var id: String
    var label: String
}

struct SuggestionsPreferences: Equatable, Sendable {
    static let choiceKey = "suggestionsChoice"
    static let pathKey = "suggestionsBinaryPath"
    static let maxWorkersKey = "suggestionsMaxWorkers"
    static let noticeKey = "suggestionsNoticeAccepted"

    var choice: SuggestionsChoice
    var pathOverride: URL?
    var maxWorkers: Int
    /// Nil runs the agent's default model.
    var model: String? = nil

    /// Each agent keeps its own model, so switching agents never carries a model id to a CLI that does not know it.
    static func modelKey(_ choice: SuggestionsChoice) -> String { "suggestionsModel.\(choice.rawValue)" }

    static func model(for choice: SuggestionsChoice, in defaults: UserDefaults) -> String? {
        let stored = defaults.string(forKey: modelKey(choice)) ?? ""
        return choice.models.contains { $0.id == stored } && !stored.isEmpty ? stored : nil
    }

    static var workerRange: ClosedRange<Int> {
        let pool = AgentManifest.bundled.pool
        return pool.minWorkers...pool.maxWorkers
    }

    static var defaultWorkers: Int { clampWorkers(AgentManifest.bundled.pool.defaultMaxWorkers) }

    static func clampWorkers(_ value: Int) -> Int { min(max(value, workerRange.lowerBound), workerRange.upperBound) }

    /// A stored choice without a confirmed notice reads as Off, so no agent starts before the user has agreed.
    static func load(from defaults: UserDefaults = InstanceScope.current.defaults) -> SuggestionsPreferences {
        let stored = defaults.string(forKey: choiceKey).flatMap(SuggestionsChoice.init(rawValue:)) ?? .off
        let choice = stored.isSelectable && defaults.bool(forKey: noticeKey) ? stored : .off
        let path = (defaults.string(forKey: pathKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let workers = defaults.object(forKey: maxWorkersKey) == nil ? defaultWorkers : clampWorkers(defaults.integer(forKey: maxWorkersKey))
        return SuggestionsPreferences(choice: choice, pathOverride: path.isEmpty ? nil : URL(fileURLWithPath: path), maxWorkers: workers, model: model(for: choice, in: defaults))
    }

    static func workersNote(_ workers: Int) -> String {
        "Up to \(workers) agent \(workers == 1 ? "process" : "processes") for the inbox. More workers use your plan’s limits faster."
    }

    static func needsNotice(choosing choice: SuggestionsChoice, noticeAccepted: Bool) -> Bool {
        choice.kind != nil && !noticeAccepted
    }
}

struct AvailabilityDisplay: Equatable {
    enum Tone: Equatable { case neutral, good, warning, problem }
    var tone: Tone
    var headline: String
    var detail: String?
    var path: String?
    var version: String?
    var offersChoose: Bool

    static func make(choice: SuggestionsChoice, availability: AgentAvailability?, minimumVersion: String) -> AvailabilityDisplay {
        guard choice.kind != nil else {
            return AvailabilityDisplay(tone: .neutral, headline: "Suggestions are off", detail: nil, path: nil, version: nil, offersChoose: false)
        }
        guard let availability else {
            return AvailabilityDisplay(tone: .neutral, headline: "Checking…", detail: nil, path: nil, version: nil, offersChoose: false)
        }
        switch availability {
        case .ready(let url, let version):
            return AvailabilityDisplay(tone: .good, headline: "Ready", detail: nil, path: url.path, version: version, offersChoose: true)
        case .notInstalled:
            return AvailabilityDisplay(tone: .problem, headline: "Not installed", detail: "Lekon could not find \(choice.label). Install it, or choose its location.", path: nil, version: nil, offersChoose: true)
        case .notSignedIn:
            return AvailabilityDisplay(tone: .warning, headline: "Not signed in", detail: "Run claude in Terminal and sign in, then press Test.", path: nil, version: nil, offersChoose: true)
        case .unsupportedVersion(let version):
            return AvailabilityDisplay(tone: .warning, headline: "Unsupported version", detail: "Version \(version) is older than the minimum, \(minimumVersion). Update \(choice.label), then press Test.", path: nil, version: version, offersChoose: true)
        case .failed(let tail):
            let trimmed = tail.trimmingCharacters(in: .whitespacesAndNewlines)
            return AvailabilityDisplay(tone: .problem, headline: "Could not start", detail: trimmed.isEmpty ? "The agent exited before it answered." : trimmed, path: nil, version: nil, offersChoose: true)
        }
    }
}

enum SuggestionsTestState: Equatable {
    case idle
    case running
    case proposed(title: String, seconds: Double)
    case asked(question: String, seconds: Double)
    case failed(String)

    var summary: String? {
        switch self {
        case .idle: nil
        case .running: "Running…"
        case .proposed(let title, let seconds): "“\(title)” in \(Self.format(seconds))"
        case .asked(let question, let seconds): "The agent asked “\(question)” in \(Self.format(seconds))"
        case .failed(let message): message
        }
    }

    static func format(_ seconds: Double) -> String { String(format: "%.1f s", seconds) }

    static func failure(_ error: ProposalEngine.SuggestError, minimumVersion: String) -> SuggestionsTestState {
        switch error {
        case .superseded: .idle
        case .unavailable(let availability):
            .failed(AvailabilityDisplay.make(choice: .claudeCode, availability: availability, minimumVersion: minimumVersion).detail ?? "The agent is not available.")
        case .rateLimited(let until):
            .failed("Your plan's limit is reached. Try again after \(until.formatted(date: .omitted, time: .shortened)).")
        }
    }
}

enum SuggestionsNotice {
    static let title = "Before you turn on Suggestions"

    static func body(for choice: SuggestionsChoice) -> String {
        let vendor = choice.vendor ?? "the vendor"
        return """
        Suggestions send data to \(vendor) through your installed \(choice.label), under your own plan. \(vendor)’s terms apply.

        For each item, Lekon sends:
        • the item’s title and notes
        • your project titles, each with its three newest task titles
        • your context labels
        • the current date, time, and time zone

        Pressing Test sends a sample item with the same project and context data.

        Lekon files nothing until you accept it, and it never asks for or stores your login.
        """
    }
}
