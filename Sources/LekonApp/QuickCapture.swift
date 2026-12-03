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

/// Quick captures handed to Suggestions and not yet settled. Written before the bar closes, so a quit or crash while the agent works or a plan waits for Run never loses one: the next launch saves it to Inbox as typed.
struct PendingCaptures {
    struct Entry: Codable, Equatable { var id: String; var text: String }
    static let key = "quickCapturePending"
    let defaults: UserDefaults

    func load() -> [Entry] {
        guard let data = defaults.data(forKey: Self.key) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }
    func add(_ entry: Entry) { save(load() + [entry]) }
    func remove(_ id: String) { save(load().filter { $0.id != id }) }
    private func save(_ entries: [Entry]) {
        if entries.isEmpty { defaults.removeObject(forKey: Self.key) } else { defaults.set(try? JSONEncoder().encode(entries), forKey: Self.key) }
    }
}

/// Routes a quick capture: to Suggestions, which answer with a plan of Lekon operations, or straight to Inbox.
/// The bar closes as soon as the user presses Return; progress, the result with Undo, and any confirmation show in the notch.
/// The typed text is never lost: when Suggestions are off, fail, time out, or answer with nothing usable, the text is too long for them, or the user cancels a plan, it is saved to Inbox as typed.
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
    private let journal: PendingCaptures
    /// The one submission out with Suggestions, by its own id, so an identical later text is never mistaken for it.
    private var pending: PendingCaptures.Entry?
    private var job: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var hovering = false

    init(app: AppModel, planner: (@MainActor (String) async throws -> CommandPlan)? = nil, suggestionsOn: (@MainActor () -> Bool)? = nil, journal: PendingCaptures = PendingCaptures(defaults: InstanceScope.current.defaults)) {
        self.app = app
        self.planner = planner ?? { [unowned app] text in try await app.suggestions.command(text: text) }
        self.suggestionsOn = suggestionsOn ?? { [unowned app] in app.suggestions.isOn }
        self.journal = journal
    }

    /// True when Return hands the text to Suggestions. Option-Return always saves it to Inbox as typed.
    var usesSuggestions: Bool { suggestionsOn() }

    var result: QuickCaptureResult? { if case .done(let value) = notice { value } else { nil } }

    var isBusy: Bool { pending != nil }

    /// Returns true when the bar can close: the text was saved, or handed to Suggestions, which report in the notch.
    @discardableResult
    func submit(plain: Bool) -> Bool {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return false }
        error = nil
        guard !plain, suggestionsOn() else { return saveFromBar(typed, note: nil) }
        // One request at a time: a second one while the first is out is kept as typed and leaves the first alone.
        guard pending == nil else { return saveFromBar(typed, note: "Saved to Inbox as typed: Lekon was still working on the last one.") }
        guard typed.count <= CommandRequest.textLimit else { return saveFromBar(typed, note: "Saved to Inbox as typed: it is longer than Suggestions read (\(CommandRequest.textLimit) characters).") }
        let entry = PendingCaptures.Entry(id: "quick-capture:" + UUID().uuidString.lowercased(), text: typed)
        journal.add(entry)
        pending = entry
        text = ""
        show(.working(typed))
        job = Task { [weak self, planner] in
            let outcome: Result<CommandPlan, Error>
            do { outcome = .success(try await planner(typed)) } catch { outcome = .failure(error) }
            self?.received(outcome, for: entry.id)
        }
        return true
    }

    /// Waits for the request in flight, for tests.
    func settle() async { await job?.value }

    /// Saves, once each, the captures a quit or crash left unsettled. Call once at launch, before any new capture.
    func recoverPending() {
        var lines: [String] = []
        var undo: CommandUndo?
        for entry in journal.load() {
            do {
                let receipt = try app.database().apply(CommandPlan(steps: [.capture(title: entry.text, notes: nil)]), reference: entry.id, text: entry.text)
                lines += receipt.applied.map(Self.line)
                undo = receipt.undo
            } catch is CommandAlreadySettled {
            } catch {
                continue
            }
            journal.remove(entry.id)
        }
        guard !lines.isEmpty else { return }
        show(.done(QuickCaptureResult(lines: lines, note: "Lekon quit before it finished, so this was saved to Inbox as typed.", undo: lines.count == 1 ? undo : nil)))
        app.reload()
    }

    private func received(_ outcome: Result<CommandPlan, Error>, for id: String) {
        guard pending?.id == id, case .working = notice else { return }
        switch outcome {
        case .success(let plan) where plan.isEmpty:
            settleAsTyped(note: "Saved to Inbox as typed: Suggestions found nothing to do with it.")
        case .success(let plan) where plan.needsConfirmation:
            show(.confirming(plan, lines: describe(plan)))
        case .success(let plan):
            run(plan)
        case .failure(let failure):
            settleAsTyped(note: "Saved to Inbox as typed: \(Self.reason(failure, agent: app.suggestions.agentName))")
        }
    }

    /// Run in the notch, for a plan that waited for one.
    func confirm() {
        guard case .confirming(let plan, _) = notice, pending != nil else { return }
        run(plan)
    }

    /// Cancel in the notch: the plan does not run, and the text is kept in Inbox as typed, which Undo removes.
    func cancel() {
        guard case .confirming = notice, pending != nil else { return }
        settleAsTyped(note: "Not run. Saved to Inbox as typed.")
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

    /// Applies the pending submission's plan. A plan the store refuses, or one that changes nothing, saves the text as typed instead.
    private func run(_ plan: CommandPlan) {
        guard let entry = pending else { return }
        do {
            let receipt = try app.database().apply(plan, reference: entry.id, text: entry.text)
            settled(entry, QuickCaptureResult(lines: receipt.applied.map(Self.line), undo: receipt.undo))
        } catch is CommandAlreadySettled {
            settled(entry, nil)
        } catch is CommandChangedNothing {
            settleAsTyped(note: "Saved to Inbox as typed: that changed nothing in Lekon.")
        } catch {
            settleAsTyped(note: "Saved to Inbox as typed: Lekon could not do that (\(error.localizedDescription))")
        }
    }

    /// Saves the pending submission to Inbox as typed. When even that fails, it stays in the journal for the next launch.
    private func settleAsTyped(note: String) {
        guard let entry = pending else { return }
        do {
            let receipt = try app.database().apply(CommandPlan(steps: [.capture(title: entry.text, notes: nil)]), reference: entry.id, text: entry.text)
            settled(entry, QuickCaptureResult(lines: receipt.applied.map(Self.line), note: note, undo: receipt.undo))
        } catch is CommandAlreadySettled {
            settled(entry, nil)
        } catch {
            pending = nil
            show(.failed("Could not save “\(entry.text)”: \(error.localizedDescription) Lekon saves it to Inbox the next time it starts."))
        }
    }

    private func settled(_ entry: PendingCaptures.Entry, _ value: QuickCaptureResult?) {
        journal.remove(entry.id)
        pending = nil
        if let value { show(.done(value)) } else { dismiss() }
        app.reload()
    }

    /// A save from the bar itself. It never touches the pending submission or its notice.
    @discardableResult
    private func saveFromBar(_ typed: String, note: String?) -> Bool {
        do {
            let receipt = try app.database().apply(CommandPlan(steps: [.capture(title: typed, notes: nil)]))
            text = ""
            if pending == nil { show(.done(QuickCaptureResult(lines: receipt.applied.map(Self.line), note: note, undo: receipt.undo))) }
            app.reload()
            return true
        } catch {
            // The bar stays open with the text and the reason.
            self.error = error.localizedDescription
            return false
        }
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
