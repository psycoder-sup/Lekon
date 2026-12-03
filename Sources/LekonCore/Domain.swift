import Foundation

public enum TaskStatus: String, Codable, CaseIterable, Sendable {
    case inbox, nextAction = "next_action", waitingFor = "waiting_for", scheduled, someday, done, dropped
    public var isActive: Bool { self != .done && self != .dropped }
}
public enum Disposition: Sendable {
    case nextAction, waitingFor(String), scheduled(String), someday
}
public enum FieldChange<Value: Sendable>: Sendable {
    case unchanged, set(Value), clear
}
public enum ProjectSelection: Sendable {
    case existing(String), create(String)
}
public struct Due: Codable, Equatable, Sendable {
    public var day: String?
    public var instant: Date?
    public var timeZone: String
    public init(day: String? = nil, instant: Date? = nil, timeZone: String) {
        self.day = day; self.instant = instant; self.timeZone = timeZone
    }
}
public struct LekonTask: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var notes: String?
    public var status: TaskStatus
    public var project: String?
    public var projectTitle: String?
    public var tags: [String]
    public var due: Due?
    public var waitingOn: String?
    public var waitingSince: Date?
    public var estimateMinutes: Int?
    public var source: String
    public var createdAt: Date
    public var updatedAt: Date
    public var completedAt: Date?
    public var droppedAt: Date?
    public var mergedInto: String?
}
public struct Capture: Sendable {
    public var title: String
    public var notes: String?
    public var clientReference: String?
    public init(title: String, notes: String? = nil, clientReference: String? = nil) {
        self.title = title; self.notes = notes; self.clientReference = clientReference
    }
}
public enum DuplicatePolicy: Sendable {
    case refuse, allow
}
public enum TitleSimilarity {
    // Scores above this are duplicates. Kept low on purpose: a false alarm costs one confirm_distinct, a miss files the work twice.
    public static let duplicateThreshold = 0.5
    // Dice over character bigrams, because whitespace tokens fail on Korean titles.
    public static func score(_ a: String, _ b: String) -> Double {
        let x = normalized(a), y = normalized(b)
        guard x.count > 1, y.count > 1 else { return !x.isEmpty && x == y ? 1 : 0 }
        let left = bigrams(x), right = bigrams(y)
        let shared = left.reduce(0) { $0 + min($1.value, right[$1.key] ?? 0) }
        return 2 * Double(shared) / Double(x.count + y.count - 2)
    }
    private static func normalized(_ title: String) -> [Character] { title.lowercased().filter { $0.isLetter || $0.isNumber }.map { $0 } }
    private static func bigrams(_ characters: [Character]) -> [String: Int] {
        Dictionary(zip(characters, characters.dropFirst()).map { (String([$0, $1]), 1) }, uniquingKeysWith: +)
    }
}
public struct Clarification: Sendable {
    public var title: String?
    public var disposition: Disposition
    public var notes: FieldChange<String> = .unchanged
    public var project: ProjectSelection?
    public var tags: [String]
    public var due: String?
    public var estimateMinutes: Int?
    public var duplicates: DuplicatePolicy
    public init(title: String? = nil, disposition: Disposition, notes: FieldChange<String> = .unchanged, project: ProjectSelection? = nil, tags: [String] = [], due: String? = nil, estimateMinutes: Int? = nil, duplicates: DuplicatePolicy = .refuse) {
        self.title = title; self.disposition = disposition; self.notes = notes; self.project = project; self.tags = tags; self.due = due; self.estimateMinutes = estimateMinutes; self.duplicates = duplicates
    }
}
public struct TaskPatch: Sendable {
    public var title: String?
    public var status: TaskStatus?
    public var notes: FieldChange<String> = .unchanged
    public var project: FieldChange<ProjectSelection> = .unchanged
    public var tags: FieldChange<[String]> = .unchanged
    public var due: FieldChange<String> = .unchanged
    public var waitingOn: FieldChange<String> = .unchanged
    public var estimateMinutes: FieldChange<Int> = .unchanged
    public init(title: String? = nil, status: TaskStatus? = nil) { self.title = title; self.status = status }
}
public struct Project: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var archived: Bool
}
public struct Context: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var archived: Bool
}
public struct Commitment: Codable, Equatable, Sendable {
    public var taskId: String
    public var localDay: String
    public var timeZone: String
    public var committedAt: Date
    public var withdrawnAt: Date?
    public var completedAt: Date?
}
public struct MergeResult: Codable, Sendable { public var task: LekonTask; public var merged: LekonTask }
public struct TaskDetail: Codable, Sendable { public var task: LekonTask; public var commitments: [Commitment] }
public struct TaskPage: Codable, Sendable { public var items: [LekonTask]; public var nextCursor: String? }
public struct TaskQuery: Codable, Sendable {
    public var status: TaskStatus?
    public var project: String?
    public var tag: String?
    public var dueBefore: String?
    public var limit: Int
    public var cursor: String?
    public init(status: TaskStatus? = nil, project: String? = nil, tag: String? = nil, dueBefore: String? = nil, limit: Int = 100, cursor: String? = nil) {
        self.status = status; self.project = project; self.tag = tag; self.dueBefore = dueBefore; self.limit = limit; self.cursor = cursor
    }
}
public struct TodaySnapshot: Codable, Sendable {
    public var day: String
    public var timeZone: String
    public var must: [LekonTask]
    public var committed: [LekonTask]
    public var available: [LekonTask]
    public var committedTotal: Int
    public var committedDone: Int
}
public struct Recommitment: Codable, Sendable { public var task: LekonTask; public var days: Int }
/// An unfinished commitment from the last day the user committed anything, offered again but never re-committed on its own.
/// `since` is the first local day of its unbroken run of commitments, and `day` is the place today would take in that run, so a task committed Monday and Tuesday is on its 3rd day on Wednesday.
public struct CarriedTask: Codable, Equatable, Sendable { public var task: LekonTask; public var since: String; public var day: Int }
public struct CommitmentStats: Codable, Sendable { public var since: String; public var total: Int; public var completed: Int; public var repeated: [Recommitment] }
public struct ReviewSnapshot: Codable, Sendable {
    public var asOf: Date
    public var waitingThresholdDays: Int
    public var somedayThresholdDays: Int
    public var stalledProjects: [Project]
    public var staleWaiting: [LekonTask]
    public var staleSomeday: [LekonTask]
    public var commitmentStats: CommitmentStats
}
public struct LekonError: Error, LocalizedError, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
public enum StoreLocation {
    /// Info.plist key naming the Application Support folder a bundle keeps its data in. scripts/release.sh sets it, so the released app never shares a database with a development or alpha build.
    public static let dataFolderKey = "LekonDataFolder"
    public static let developmentDataFolder = "Lekon"
    /// Must match BUNDLE_ID in scripts/release.sh.
    public static let releaseDataFolder = "app.lekon.mac"

    public static var defaultDatabaseURL: URL {
        if let path = ProcessInfo.processInfo.environment["LEKON_DATABASE_PATH"], !path.isEmpty { return URL(fileURLWithPath: path) }
        return databaseURL(dataFolder: EnclosingBundle.current?.dataFolder)
    }

    /// The user's home on macOS. On iOS it is the app's sandbox container, so the database lands in the app's own Library/Application Support.
    public static var userHome: URL {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser
        #else
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        #endif
    }

    public static func databaseURL(dataFolder: String?, home: URL = StoreLocation.userHome) -> URL {
        home.appendingPathComponent("Library/Application Support/\(dataFolder ?? developmentDataFolder)/lekon.sqlite")
    }

    /// One path component, so a bundle cannot point the store outside Application Support.
    static func isFolderName(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/") && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
public enum AgentKind: String, Codable, Sendable { case claudeCode = "claude_code", codex }
public enum ProposedDisposition: Codable, Equatable, Sendable {
    case nextAction(today: Bool)
    case scheduled
    case waitingFor(person: String)
    case someday
    case drop(reason: String)
}
public enum ProposedProject: Codable, Equatable, Sendable { case existing(id: String), create(title: String) }
public enum ProposedContext: Codable, Hashable, Sendable { case existing(id: String), create(label: String) }
public struct ProposedClarification: Codable, Equatable, Sendable {
    public var title: String
    public var disposition: ProposedDisposition
    public var project: ProposedProject?
    public var contexts: [ProposedContext]
    public var due: String?
    public var estimateMinutes: Int?
    public var note: String?
    public init(title: String, disposition: ProposedDisposition, project: ProposedProject? = nil, contexts: [ProposedContext] = [], due: String? = nil, estimateMinutes: Int? = nil, note: String? = nil) {
        self.title = title; self.disposition = disposition; self.project = project; self.contexts = contexts; self.due = due; self.estimateMinutes = estimateMinutes; self.note = note
    }
}
public enum ProposalBody: Codable, Equatable, Sendable { case clarify(ProposedClarification), question(String) }
public enum ProposalState: String, Codable, Sendable { case pending, accepted, dismissed, stale }
public struct Proposal: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var taskId: String
    public var taskUpdatedAt: Date
    public var body: ProposalBody
    public var agent: AgentKind
    public var model: String
    public var state: ProposalState
    public var createdAt: Date
    public init(id: String, taskId: String, taskUpdatedAt: Date, body: ProposalBody, agent: AgentKind, model: String, state: ProposalState, createdAt: Date) {
        self.id = id; self.taskId = taskId; self.taskUpdatedAt = taskUpdatedAt; self.body = body; self.agent = agent; self.model = model; self.state = state; self.createdAt = createdAt
    }
}
