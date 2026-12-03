import Foundation
import LekonAgent
import LekonCore

/// What the last submit did, shown in the notch.
struct QuickCaptureResult: Equatable {
    var lines: [String]
    /// Why the text went to Inbox as typed instead of through Suggestions, when that was not the user's choice.
    var note: String?
    var undo: CommandUndo?
    var undone = false

    /// One line for the notch: the first thing done, and how many more.
    var summary: String { lines.count > 1 ? "\(lines[0]) and \(lines.count - 1) more" : lines.first ?? "" }
}

/// What the notch shows for quick capture.
enum QuickCaptureNotice: Equatable {
    case working(String)
    /// A plan that drops, archives, or changes many tasks, in words, waiting for Run or Cancel.
    case confirming(CommandPlan, lines: [String])
    case done(QuickCaptureResult)
    case failed(String)
}

/// Routes a quick capture: to Suggestions, which answer with a plan of Lekon operations, or straight to Inbox.
/// The bar closes as soon as the user presses Return; progress, the result with Undo, and any confirmation show in the notch.
/// The typed text is never lost: when Suggestions are off, fail, time out, or answer with nothing usable, or the user cancels a plan, it is saved to Inbox as typed.
/// A plan that drops, archives, or changes many tasks waits for Run in the notch; everything else runs at once, with Undo.
@MainActor
final class QuickCapture: ObservableObject {
    /// How long a result stays in the notch while the pointer is away from it.
    static let resultSeconds: Double = 6

    @Published var text = ""
    @Published private(set) var notice: QuickCaptureNotice?
    /// Set while the bar's own save failed, so the text stays in the bar with the reason.
    @Published private(set) var error: String?

    private let app: AppModel
    private let planner: @MainActor (String) async throws -> CommandPlan
    private let suggestionsOn: @MainActor () -> Bool
    private var submitted = ""
    private var job: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var hovering = false

    init(app: AppModel, planner: (@MainActor (String) async throws -> CommandPlan)? = nil, suggestionsOn: (@MainActor () -> Bool)? = nil) {
        self.app = app
        self.planner = planner ?? { [unowned app] text in try await app.suggestions.command(text: text) }
        self.suggestionsOn = suggestionsOn ?? { [unowned app] in app.suggestions.isOn }
    }

    /// True when Return hands the text to Suggestions. Option-Return always saves it to Inbox as typed.
    var usesSuggestions: Bool { suggestionsOn() }

    var result: QuickCaptureResult? { if case .done(let value) = notice { value } else { nil } }

    var isBusy: Bool {
        switch notice {
        case .working, .confirming: true
        default: false
        }
    }

    /// Returns true when the bar can close: the text was saved, or handed to Suggestions, which report in the notch.
    @discardableResult
    func submit(plain: Bool) -> Bool {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return false }
        error = nil
        guard !plain, suggestionsOn() else { return saveAsTyped(typed, note: nil) }
        // One request at a time: a second one while the first is out is kept as typed rather than replacing it.
        guard !isBusy else { return saveAsTyped(typed, note: "Saved to Inbox as typed: Lekon was still working on the last one.") }
        submitted = typed
        text = ""
        show(.working(typed))
        job = Task { [weak self, planner] in
            let outcome: Result<CommandPlan, Error>
            do { outcome = .success(try await planner(typed)) } catch { outcome = .failure(error) }
            self?.received(outcome, for: typed)
        }
        return true
    }

    /// Waits for the request in flight, for tests.
    func settle() async { await job?.value }

    private func received(_ outcome: Result<CommandPlan, Error>, for typed: String) {
        guard case .working(let pending) = notice, pending == typed else { return }
        switch outcome {
        case .success(let plan) where plan.isEmpty:
            saveAsTyped(typed, note: "Saved to Inbox as typed: Suggestions found nothing to do with it.")
        case .success(let plan) where plan.needsConfirmation:
            show(.confirming(plan, lines: describe(plan)))
        case .success(let plan):
            run(plan, typed: typed)
        case .failure(let failure):
            saveAsTyped(typed, note: "Saved to Inbox as typed: \(Self.reason(failure, agent: app.suggestions.agentName))")
        }
    }

    /// Run in the notch, for a plan that waited for one.
    func confirm() {
        guard case .confirming(let plan, _) = notice else { return }
        run(plan, typed: submitted)
    }

    /// Cancel in the notch: the plan does not run, and the text is kept in Inbox as typed, which Undo removes.
    func cancel() {
        guard case .confirming = notice else { return }
        saveAsTyped(submitted, note: "Not run. Saved to Inbox as typed.")
    }

    func undo() {
        guard var current = result, let undo = current.undo, !current.undone else { return }
        do {
            try app.database().undo(undo)
            current.undone = true
            show(.done(current))
        } catch {
            show(.failed(error.localizedDescription))
        }
        app.reload()
    }

    /// The notch keeps a result while the pointer is on it, and lets it go a few seconds after the pointer leaves.
    func hover(_ inside: Bool) {
        guard hovering != inside else { return }
        hovering = inside
        if inside { expiry?.cancel(); expiry = nil } else { scheduleExpiry() }
    }

    func dismiss() {
        guard !isBusy else { return }
        expiry?.cancel(); expiry = nil
        notice = nil
    }

    private func show(_ value: QuickCaptureNotice) {
        notice = value
        expiry?.cancel(); expiry = nil
        if !hovering { scheduleExpiry() }
    }

    private func scheduleExpiry() {
        guard !isBusy, notice != nil else { return }
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.resultSeconds))
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    private func run(_ plan: CommandPlan, typed: String) {
        do {
            let receipt = try app.database().apply(plan)
            finish(QuickCaptureResult(lines: receipt.applied.map(Self.line), undo: receipt.undo))
        } catch {
            saveAsTyped(typed, note: "Saved to Inbox as typed: Lekon could not do that (\(error.localizedDescription))")
        }
    }

    @discardableResult
    private func saveAsTyped(_ typed: String, note: String?) -> Bool {
        // A save made from the bar while a request is out leaves that request's notice alone.
        let aside = isBusy && typed != submitted
        do {
            let receipt = try app.database().apply(CommandPlan(steps: [.capture(title: typed, notes: nil)]))
            if submitted != typed { text = "" }
            finish(QuickCaptureResult(lines: receipt.applied.map(Self.line), note: note, undo: receipt.undo), aside: aside)
            return true
        } catch {
            // The bar may already be closed, so the reason shows in the notch too, and the text waits in the bar.
            text = typed
            self.error = error.localizedDescription
            if !aside {
                submitted = ""
                show(.failed("Could not save “\(typed)”: \(error.localizedDescription) It is still in the capture bar."))
            }
            return false
        }
    }

    private func finish(_ value: QuickCaptureResult, aside: Bool = false) {
        if !aside {
            submitted = ""
            show(.done(value))
        }
        app.reload()
    }

    static func reason(_ failure: Error, agent: String) -> String {
        switch failure {
        case ProposalEngine.SuggestError.unavailable(let availability):
            switch availability {
            case .notInstalled: "Suggestions are not set up. Turn them on in Settings."
            case .notSignedIn: "\(agent) is not signed in. Sign in from Terminal."
            case .unsupportedVersion(let version): "this \(agent) version (\(version)) is too old. Update it."
            case .failed(let message): message
            case .ready: "Suggestions are starting."
            }
        case ProposalEngine.SuggestError.rateLimited(let until): "\(agent) is rate limited until \(until.formatted(date: .omitted, time: .shortened))."
        case ProposalEngine.SuggestError.superseded: "a newer request replaced this one."
        case ProposalEngine.MorningFailure.timedOut: "\(agent) took too long to answer."
        case ProposalEngine.MorningFailure.failed(let reason): reason.isEmpty ? "\(agent) stopped before it answered." : reason
        default: failure.localizedDescription
        }
    }

    static func line(_ applied: CommandApplied) -> String {
        let title = "“\(applied.title)”"
        switch applied.kind {
        case .captured: return "Captured \(title) to Inbox"
        case .created:
            var parts = ["Added \(title) to \(applied.status?.label ?? "Inbox")"]
            if let project = applied.projectTitle { parts.append(project) }
            if let due = applied.due { parts.append("due \(dueText(due))") }
            return parts.joined(separator: " · ")
        case .edited:
            var parts = [applied.previousTitle.map { "Renamed “\($0)” to \(title)" } ?? "Updated \(title)"]
            if let status = applied.status { parts.append(status.label) }
            if let project = applied.projectTitle { parts.append(project) }
            if let due = applied.due { parts.append("due \(dueText(due))") }
            return parts.joined(separator: " · ")
        case .completed: return "Completed \(title)"
        case .committed: return "Put \(title) on Today"
        case .uncommitted: return "Took \(title) off Today"
        case .dropped: return "Dropped \(title)"
        case .projectCreated: return "Created project \(title)"
        case .projectRenamed: return "Renamed project “\(applied.previousTitle ?? "")” to \(title)"
        case .projectArchived: return "Archived project \(title)"
        }
    }

    /// The plan in words, before it runs, for the confirmation.
    func describe(_ plan: CommandPlan) -> [String] {
        let tasks = (try? app.database().tasks(with: TaskStatus.allCases)) ?? app.tasks
        let projects = (try? app.database().projects()) ?? app.projects
        func task(_ id: String) -> String { "“\(tasks.first { $0.id == id }?.title ?? "a task")”" }
        func project(_ id: String) -> String { "“\(projects.first { $0.id == id }?.title ?? "a project")”" }
        return plan.steps.map { step in
            switch step {
            case .capture(let title, _): "Capture “\(title)” to Inbox"
            case .createTask(let new): "Add “\(new.title)” to \(new.bucket.status.label)"
            case .editTask(let id, _): "Update \(task(id))"
            case .complete(let id): "Complete \(task(id))"
            case .commitToday(let id): "Put \(task(id)) on Today"
            case .uncommitToday(let id): "Take \(task(id)) off Today"
            case .dropTask(let id): "Drop \(task(id))"
            case .createProject(let title): "Create project “\(title)”"
            case .renameProject(let id, let title): "Rename project \(project(id)) to “\(title)”"
            case .archiveProject(let id): "Archive project \(project(id))"
            }
        }
    }
}
