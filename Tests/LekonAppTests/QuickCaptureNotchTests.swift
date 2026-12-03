import Foundation
import Testing
import LekonCore
@testable import LekonApp

/// A clock the test moves by hand: each timer waits until `fire` runs it.
@MainActor
private final class ManualTimers {
    final class Entry {
        let seconds: Double
        let fire: @MainActor () -> Void
        var live = true
        init(seconds: Double, fire: @escaping @MainActor () -> Void) { self.seconds = seconds; self.fire = fire }
    }
    private var entries: [Entry] = []

    /// The delays of the timers still waiting, oldest first.
    var waiting: [Double] { entries.filter(\.live).map(\.seconds) }

    var timer: NoticeTimer {
        { [unowned self] seconds, fire in
            let entry = Entry(seconds: seconds, fire: fire)
            entries.append(entry)
            return { entry.live = false }
        }
    }

    /// Runs the one waiting timer, which must be for `seconds`.
    func fire(_ seconds: Double, sourceLocation: SourceLocation = #_sourceLocation) {
        let live = entries.filter(\.live)
        guard live.count == 1, let entry = live.first, entry.seconds == seconds else {
            Issue.record("expected one \(seconds)s timer, found \(live.map(\.seconds))", sourceLocation: sourceLocation)
            return
        }
        entry.live = false
        entry.fire()
    }
}

@MainActor private func app() -> AppModel {
    AppModel(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("lekon-notch-\(UUID().uuidString)/db.sqlite"))
}

private func journal() -> PendingCaptures {
    let suite = "lekon-notch-tests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return PendingCaptures(defaults: defaults)
}

private let open = QuickCapture.openSeconds
private let recall = QuickCapture.recallSeconds

/// How quick capture's notice opens, folds and comes back in the notch.
@MainActor
@Suite struct QuickCaptureNotchTests {
    private func capture(_ model: AppModel, _ timers: ManualTimers, plan: @escaping @MainActor (String) async throws -> CommandPlan) -> QuickCapture {
        QuickCapture(app: model, planner: plan, suggestionsOn: { true }, journal: journal(), timer: timers.timer)
    }

    @Test func workingOpensThenFoldsAndTheSunTurnsUntilTheResultOpens() async throws {
        let timers = ManualTimers()
        let capture = capture(app(), timers) { _ in CommandPlan(steps: [.createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction))]) }
        capture.text = "buy milk"
        capture.submit(plain: false)
        #expect(capture.notice == .working("buy milk"))
        #expect(capture.isOpen, "Return opens the notch on the typed text")
        #expect(capture.isWorking)

        timers.fire(open)
        #expect(!capture.isOpen, "the working line folds away")
        #expect(capture.isWorking, "the folded notch's sun keeps turning")
        #expect(capture.hoverNotice == .working("buy milk"), "a hover still shows what Lekon is working on")
        #expect(timers.waiting.isEmpty, "nothing folds a line that is still working")

        await capture.settle()
        #expect(capture.isOpen, "the result opens the notch")
        #expect(!capture.isWorking, "the sun stops")
        #expect(capture.result?.summary == "Added “Buy milk” to Next actions")
        #expect(timers.waiting == [open])

        timers.fire(open)
        #expect(!capture.isOpen, "the result folds away on its own")
        #expect(capture.recallable?.summary == "Added “Buy milk” to Next actions", "its Undo is still there")
        timers.fire(recall)
        #expect(capture.notice == nil, "after a while the Undo is gone")
    }

    @Test func aConfirmationStaysOpenUntilTheUserAnswers() async throws {
        let model = app()
        let project = try model.database().saveProject(title: "Old house")
        let timers = ManualTimers()
        let capture = capture(model, timers) { _ in CommandPlan(steps: [.archiveProject(id: project.id)]) }
        capture.text = "archive old house"
        capture.submit(plain: false)
        timers.fire(open)
        await capture.settle()
        guard case .confirming = capture.notice else { Issue.record("expected a confirmation, got \(String(describing: capture.notice))"); return }
        #expect(capture.isOpen)
        #expect(timers.waiting.isEmpty, "no timer folds a plan that waits for Run")
        #expect(capture.isWorking, "the sun shows Lekon is waiting")

        capture.dismiss()
        capture.hover(true)
        capture.hover(false)
        #expect(capture.isOpen, "neither Done nor the pointer leaving closes it")
        #expect(timers.waiting.isEmpty)

        capture.confirm()
        #expect(capture.result?.summary == "Archived project “Old house”")
        #expect(capture.isOpen)
        #expect(!capture.isWorking)
        #expect(timers.waiting == [open], "the result folds like any other")
    }

    @Test func doneFoldsTheResultAtOnceAndKeepsItsUndoForAHover() async throws {
        let timers = ManualTimers()
        let capture = capture(app(), timers) { _ in CommandPlan(steps: [.createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction))]) }
        capture.text = "buy milk"
        capture.submit(plain: false)
        await capture.settle()
        #expect(capture.isOpen)

        capture.dismiss()
        #expect(!capture.isOpen)
        #expect(timers.waiting == [recall], "the open timer is gone; only the Undo's clock runs")
        #expect(capture.hoverNotice == capture.result.map(QuickCaptureNotice.done))
    }

    @Test func thePointerHoldsAnOpenNoticeAndTheTimerRestartsWhenItLeaves() async throws {
        let timers = ManualTimers()
        let capture = capture(app(), timers) { _ in CommandPlan(steps: [.createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction))]) }
        capture.text = "buy milk"
        capture.submit(plain: false)
        await capture.settle()
        capture.hover(true)
        #expect(timers.waiting.isEmpty, "the notice waits while the pointer is on it")
        #expect(capture.isOpen)
        capture.hover(false)
        timers.fire(open)
        #expect(!capture.isOpen)

        // Hovering the folded notch holds the Undo's clock the same way.
        capture.hover(true)
        #expect(timers.waiting.isEmpty)
        capture.hover(false)
        #expect(timers.waiting == [recall])
    }

    @Test func undoFromTheHoverOpensTheUndoneLineAndThenForgetsIt() async throws {
        let model = app()
        let timers = ManualTimers()
        let capture = capture(model, timers) { _ in CommandPlan(steps: [.createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction))]) }
        capture.text = "buy milk"
        capture.submit(plain: false)
        await capture.settle()
        timers.fire(open)
        guard capture.hoverNotice != nil else { Issue.record("the folded result should come back on hover"); return }

        capture.hover(true)
        capture.undo()
        #expect(try model.database().tasks(with: TaskStatus.allCases).isEmpty)
        #expect(capture.isOpen, "the undone line opens the notch")
        #expect(capture.result?.undone == true)
        capture.hover(false)
        timers.fire(open)
        #expect(capture.notice == nil, "nothing is left to undo, so nothing comes back on hover")
        #expect(capture.hoverNotice == nil)
    }

    @Test func theFallbackNoteFoldsOnItsOwnToo() async throws {
        let model = app()
        let timers = ManualTimers()
        let capture = capture(model, timers) { _ in throw CancellationError() }
        capture.text = "renew passport"
        capture.submit(plain: false)
        await capture.settle()
        #expect(capture.result?.note?.hasPrefix("Saved to Inbox as typed") == true)
        #expect(capture.isOpen)
        timers.fire(open)
        #expect(!capture.isOpen)
        #expect(!capture.isWorking)
        #expect(capture.recallable?.note != nil, "the text saved as typed can still be undone from a hover")
    }

    @Test func aSaveFromTheBarFoldsAndAWorkingLineIsNeverReplaced() async throws {
        let model = app()
        let timers = ManualTimers()
        let capture = QuickCapture(app: model, planner: { _ in CommandPlan(steps: []) }, suggestionsOn: { false }, journal: journal(), timer: timers.timer)
        capture.text = "buy milk"
        capture.submit(plain: false)
        #expect(capture.isOpen)
        #expect(!capture.isWorking, "a plain save never turns the sun")
        timers.fire(open)
        #expect(!capture.isOpen)
    }

    @Test func reduceMotionPulsesTheSunInsteadOfTurningIt() {
        #expect(NotchSun.motion(working: false, reduceMotion: false) == .still)
        #expect(NotchSun.motion(working: false, reduceMotion: true) == .still)
        #expect(NotchSun.motion(working: true, reduceMotion: false) == .spin)
        #expect(NotchSun.motion(working: true, reduceMotion: true) == .pulse)
    }

    @Test func theSunTurnsOnceEveryPeriod() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        #expect(NotchSun.angle(at: start) == 0)
        #expect(NotchSun.angle(at: start.addingTimeInterval(NotchSun.period / 4)) == 90)
        #expect(NotchSun.angle(at: start.addingTimeInterval(NotchSun.period)) == 0)
    }

    // The notch controller, without a panel on screen.

    @Test func hoveringTheFoldedNotchOpensTheListWithTheResultAboveIt() async throws {
        let model = app()
        let timers = ManualTimers()
        let capture = capture(model, timers) { _ in CommandPlan(steps: [.createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction))]) }
        let notch = TodayNotchController(model: model, capture: capture, presentsGlance: false, presents: false)
        capture.text = "buy milk"
        capture.submit(plain: false)
        notch.pointerMoved(inside: true)
        #expect(!notch.layout.expanded, "an open notice keeps the list shut")
        notch.pointerMoved(inside: false)
        timers.fire(open)

        notch.pointerMoved(inside: true)
        #expect(notch.layout.expanded, "the folded working line lets the list open as usual")
        #expect(capture.hoverNotice == .working("buy milk"))

        await capture.settle()
        #expect(capture.isOpen)
        #expect(!notch.layout.expanded, "the result folds the list away so the two never stack")
        #expect(timers.waiting.isEmpty, "the pointer is on it, so it stays")
        notch.pointerMoved(inside: false)
        timers.fire(open)

        notch.pointerMoved(inside: true)
        #expect(notch.layout.expanded, "the project switcher and list open on hover as before")
        #expect(capture.hoverNotice == capture.result.map(QuickCaptureNotice.done), "with the result and its Undo above them")
    }

    @Test func doneShutsTheNotchUntilThePointerLeaves() async throws {
        let model = app()
        let timers = ManualTimers()
        let capture = capture(model, timers) { _ in CommandPlan(steps: [.createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction))]) }
        let notch = TodayNotchController(model: model, capture: capture, presentsGlance: false, presents: false)
        capture.text = "buy milk"
        capture.submit(plain: false)
        await capture.settle()
        notch.pointerMoved(inside: true)

        notch.done()
        #expect(!capture.isOpen)
        #expect(!notch.layout.expanded)
        notch.pointerMoved(inside: true)
        #expect(!notch.layout.expanded, "the list does not pop open under the pointer that pressed Done")
        notch.pointerMoved(inside: false)
        notch.pointerMoved(inside: true)
        #expect(notch.layout.expanded, "a fresh hover opens it")

        notch.done()
        #expect(!notch.layout.expanded, "Done also shuts a list opened over a recalled result")
    }

    @Test func aNotchTheUserKeepsOffComesUpOnlyWhileQuickCaptureNeedsIt() async throws {
        let model = app()
        let timers = ManualTimers()
        let capture = capture(model, timers) { _ in CommandPlan(steps: [.createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction))]) }
        let notch = TodayNotchController(model: model, capture: capture, presentsGlance: false, presents: false)
        #expect(!notch.isVisible)
        capture.text = "buy milk"
        capture.submit(plain: false)
        #expect(notch.isVisible)
        timers.fire(open)
        #expect(notch.isVisible, "the folded notch stays up to turn its sun")
        await capture.settle()
        timers.fire(open)
        #expect(!notch.isVisible, "it goes once the result folds")
    }
}
