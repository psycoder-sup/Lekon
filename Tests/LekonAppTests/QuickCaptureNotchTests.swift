import AppKit
import SwiftUI
import Testing
import LekonCore
@testable import LekonApp

/// A clock the test moves by hand: each timer waits until `fire` runs it, and `fire` moves `now` to that timer's moment.
@MainActor
private final class ManualTimers {
    final class Entry {
        let seconds: Double
        let fire: @MainActor () -> Void
        var live = true
        init(seconds: Double, fire: @escaping @MainActor () -> Void) { self.seconds = seconds; self.fire = fire }
    }
    private var entries: [Entry] = []
    var now = Date(timeIntervalSinceReferenceDate: 0)
    var clock: @MainActor () -> Date { { [unowned self] in now } }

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
        now += seconds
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
        QuickCapture(app: model, planner: plan, suggestionsOn: { true }, journal: journal(), timer: timers.timer, now: timers.clock)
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

        capture.acknowledge()
        capture.dismiss()
        capture.hover(true)
        capture.hover(false)
        #expect(capture.isOpen, "neither Done, the timer's fold nor the pointer leaving closes it")
        #expect(timers.waiting.isEmpty)

        capture.confirm()
        #expect(capture.result?.summary == "Archived project “Old house”")
        #expect(capture.isOpen)
        #expect(!capture.isWorking)
        #expect(timers.waiting == [open], "the result folds like any other")
    }

    @Test func doneFoldsTheResultAtOnceAndItDoesNotComeBackOnHover() async throws {
        let timers = ManualTimers()
        let capture = capture(app(), timers) { _ in CommandPlan(steps: [.createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction))]) }
        capture.text = "buy milk"
        capture.submit(plain: false)
        await capture.settle()
        #expect(capture.isOpen)

        capture.acknowledge()
        #expect(!capture.isOpen)
        #expect(capture.notice == nil, "the user is done with it")
        #expect(capture.hoverNotice == nil)
        #expect(capture.recallable == nil)
        #expect(timers.waiting.isEmpty, "no open timer and no recall clock")
    }

    @Test func theTimersFoldKeepsTheUndoForAHoverAndDoneThenEndsIt() async throws {
        let timers = ManualTimers()
        let capture = capture(app(), timers) { _ in CommandPlan(steps: [.createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction))]) }
        capture.text = "buy milk"
        capture.submit(plain: false)
        await capture.settle()

        timers.fire(open)
        #expect(!capture.isOpen)
        #expect(timers.waiting == [recall], "only the Undo's clock runs")
        #expect(capture.hoverNotice == capture.result.map(QuickCaptureNotice.done))

        capture.acknowledge()
        #expect(capture.hoverNotice == nil, "Done on the recalled result ends the recall")
        #expect(capture.notice == nil)
        #expect(timers.waiting.isEmpty)
    }

    @Test func doneOnAWorkingLineLeavesItTurningTheSun() async throws {
        let timers = ManualTimers()
        let capture = capture(app(), timers) { _ in try await Task.sleep(for: .seconds(60)); return CommandPlan(steps: []) }
        capture.text = "buy milk"
        capture.submit(plain: false)
        #expect(capture.isOpen)
        capture.acknowledge()
        #expect(!capture.isOpen)
        #expect(capture.isWorking, "the request is still out")
        #expect(capture.hoverNotice == .working("buy milk"))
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

        // The Undo's recall time is not held by the pointer.
        capture.hover(true)
        #expect(timers.waiting == [recall])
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
        let capture = QuickCapture(app: model, planner: { _ in CommandPlan(steps: []) }, suggestionsOn: { false }, journal: journal(), timer: timers.timer, now: timers.clock)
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

    // Review finding: hovering renewed the five-minute Undo forever.
    @Test func undoEndsFiveMinutesAfterTheResultFoldsWhateverThePointerDoes() async throws {
        let model = app()
        let timers = ManualTimers()
        let capture = capture(model, timers) { _ in CommandPlan(steps: [.createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction))]) }
        capture.text = "buy milk"
        capture.submit(plain: false)
        await capture.settle()
        timers.fire(open)
        let folded = timers.now

        // Hover just before the deadline and leave just after it.
        timers.now = folded.addingTimeInterval(recall - 1)
        capture.hover(true)
        #expect(capture.recallable != nil)
        timers.now = folded.addingTimeInterval(recall + 1)
        capture.hover(false)
        #expect(capture.recallable == nil, "the Undo is gone five minutes after the result folded")
        #expect(capture.hoverNotice == nil)
        capture.undo()
        #expect(try model.database().tasks(with: [.nextAction]).map(\.title) == ["Buy milk"], "a stale Undo button does nothing")

        // Leaving and coming back never pushes the deadline out.
        let again = capture
        again.text = "call the vet"
        again.submit(plain: false)
        await again.settle()
        timers.fire(open)
        let second = timers.now
        for minute in 1...4 {
            timers.now = second.addingTimeInterval(Double(minute) * 60)
            again.hover(true)
            again.hover(false)
        }
        #expect(timers.waiting == [60], "the recall timer only has what is left of the five minutes")
    }

    // Review finding: the recalled result above a full list overflowed the panel and clipped the notch.
    @Test func aRecalledNoteAboveAFullListStillFitsThePanel() async throws {
        let model = app()
        let store = try model.database()
        let project = try store.saveProject(title: "Home")
        for index in 1...20 {
            let task = try store.clarify(try store.capture(Capture(title: "Today task \(index)")).id, as: Clarification(disposition: .nextAction, project: .existing(project.id), duplicates: .allow))
            _ = try store.commitToday(task.id)
        }
        model.refreshToday()
        let timers = ManualTimers()
        let capture = capture(model, timers) { _ in throw CancellationError() }
        capture.text = String(repeating: "a long line typed into the bar ", count: 6)
        capture.submit(plain: false)
        await capture.settle()
        timers.fire(open)
        guard capture.hoverNotice != nil, capture.result?.note != nil else { Issue.record("expected a recalled fallback note"); return }

        let layout = TodayNotchLayout()
        layout.notch = CGSize(width: 185, height: 38)
        layout.projects = try NotchProjects.load(store)
        layout.expanded = true
        let size = TodayNotchView.panelSize(notch: layout.notch)
        let host = NSHostingView(rootView: TodayNotchView(model: model, layout: layout, capture: capture, press: {}, toggleGlance: {}))
        host.frame = CGRect(origin: .zero, size: size)
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(100)) }
        #expect(layout.shapeFrame.height > TodayNotchView.maxListHeight, "the list is full")
        #expect(layout.shapeFrame.minY >= 0, "the header stays at the top edge: \(layout.shapeFrame)")
        #expect(layout.shapeFrame.maxY <= size.height, "the notch fits the panel: \(layout.shapeFrame) in \(size)")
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
        #expect(capture.hoverNotice == nil, "on Today alone: the result Done closed does not come back")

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

/// Quick capture in the droplet, and which indicator reports it.
@MainActor
@Suite struct QuickCaptureDropletTests {
    private struct Rig {
        let model: AppModel
        let timers: ManualTimers
        let capture: QuickCapture
        let notch: TodayNotchController
        let droplet: TodayDropletController
    }

    private func rig(_ style: TodayIndicatorStyle, plan: @escaping @MainActor (String) async throws -> CommandPlan = { _ in CommandPlan(steps: [.createTask(CommandNewTask(title: "Buy milk", bucket: .nextAction))]) }) -> Rig {
        let model = app()
        let timers = ManualTimers()
        let capture = QuickCapture(app: model, planner: plan, suggestionsOn: { true }, journal: journal(), timer: timers.timer, now: timers.clock)
        let notch = TodayNotchController(model: model, capture: capture, presentsGlance: false, presents: false)
        let droplet = TodayDropletController(model: model, capture: capture, presents: false, reduceMotion: { false })
        TodayIndicators.route(style, notch: notch, droplet: droplet)
        notch.setVisible(style == .notch)
        droplet.setVisible(style == .droplet)
        return Rig(model: model, timers: timers, capture: capture, notch: notch, droplet: droplet)
    }

    /// Past the droplet's hover delays.
    private func rest() async throws { try await Task.sleep(for: .milliseconds(400)) }

    @Test func inDropletModeTheNotchNeverComesUpAndTheWorkingLineStaysInTheBead() async throws {
        let rig = rig(.droplet)
        rig.capture.text = "buy milk"
        rig.capture.submit(plain: false)
        #expect(!rig.notch.isVisible, "the notch never comes up in droplet mode")
        #expect(!rig.capture.isOpen, "the working line does not open the droplet")
        #expect(!rig.droplet.layout.expanded)
        #expect(TodayDropletView.beadShowsSun(rig.capture), "the sun turns in the bead")
        #expect(rig.capture.hoverNotice == .working("buy milk"), "a hover shows the working line above Today")
        #expect(rig.timers.waiting.isEmpty, "nothing folds a line that is still working")

        await rig.capture.settle()
        #expect(rig.capture.isOpen)
        #expect(rig.droplet.layout.expanded, "the result opens the droplet")
        #expect(rig.droplet.layout.notice == rig.capture.notice)
        #expect(!TodayDropletView.beadShowsSun(rig.capture))
        #expect(!rig.notch.isVisible)

        rig.timers.fire(open)
        #expect(!rig.droplet.layout.expanded, "it folds back to the bead after 2.5 s")
        #expect(!rig.notch.isVisible)
    }

    @Test func aDropletTheUserKeepsOffComesUpOnlyWhileQuickCaptureNeedsIt() async throws {
        let rig = rig(.droplet)
        rig.droplet.setVisible(false)
        rig.capture.text = "buy milk"
        rig.capture.submit(plain: false)
        #expect(rig.droplet.isVisible, "the bead comes up to turn its sun")
        await rig.capture.settle()
        #expect(rig.droplet.isVisible)
        rig.timers.fire(open)
        #expect(!rig.droplet.isVisible, "it goes once the result folds")
        #expect(!rig.notch.isVisible)
    }

    @Test func inFloatingModeNeitherTheNotchNorTheDropletComesUp() async throws {
        let rig = rig(.floating)
        rig.capture.text = "buy milk"
        rig.capture.submit(plain: false)
        #expect(!rig.notch.isVisible)
        #expect(!rig.droplet.isVisible)
        rig.timers.fire(open)
        await rig.capture.settle()
        #expect(rig.capture.result != nil, "the capture itself still runs")
        #expect(!rig.notch.isVisible)
        #expect(!rig.droplet.isVisible)
    }

    @Test func inNotchModeTheNotchReportsAsBeforeAndTheDropletStaysOut() async throws {
        let rig = rig(.notch)
        rig.notch.setVisible(false)
        rig.capture.text = "buy milk"
        rig.capture.submit(plain: false)
        #expect(rig.capture.isOpen, "the notch opens on the working line")
        #expect(rig.notch.isVisible)
        #expect(!rig.droplet.isVisible)
        #expect(!TodayDropletView.beadShowsSun(rig.capture))
        rig.timers.fire(open)
        await rig.capture.settle()
        #expect(rig.notch.isVisible)
        #expect(!rig.droplet.layout.expanded)
    }

    @Test func switchingToTheDropletWhileTheNotchShowsAWorkingLineFoldsItIntoTheBead() {
        let rig = rig(.notch)
        rig.capture.text = "buy milk"
        rig.capture.submit(plain: false)
        #expect(rig.capture.isOpen)
        TodayIndicators.route(.droplet, notch: rig.notch, droplet: rig.droplet)
        rig.notch.setVisible(false)
        rig.droplet.setVisible(true)
        #expect(!rig.capture.isOpen)
        #expect(!rig.droplet.layout.expanded)
        #expect(TodayDropletView.beadShowsSun(rig.capture))
        #expect(!rig.notch.isVisible)
    }

    @Test func thePointerHoldsAnOpenResultAndTheListDoesNotOpenOverIt() async throws {
        let rig = rig(.droplet)
        rig.capture.text = "buy milk"
        rig.capture.submit(plain: false)
        await rig.capture.settle()
        rig.droplet.pointerMoved(inside: true)
        #expect(rig.timers.waiting.isEmpty, "the result waits while the pointer is on it")
        try await rest()
        #expect(rig.droplet.layout.expanded)
        #expect(rig.droplet.layout.notice == rig.capture.notice, "still the result, not the list")

        rig.droplet.pointerMoved(inside: false)
        #expect(rig.timers.waiting == [open], "the fold timer starts when the pointer leaves")
        rig.timers.fire(open)
        #expect(!rig.droplet.layout.expanded)
    }

    @Test func hoveringTheFoldedBeadShowsTheResultWithUndoAboveTodayForFiveMinutes() async throws {
        let rig = rig(.droplet)
        rig.capture.text = "buy milk"
        rig.capture.submit(plain: false)
        await rig.capture.settle()
        rig.timers.fire(open)
        let result = try #require(rig.capture.result)

        rig.droplet.pointerMoved(inside: true)
        try await rest()
        #expect(rig.droplet.layout.expanded, "hover opens Today")
        #expect(rig.droplet.layout.notice == nil, "the list, not the notice panel")
        #expect(rig.capture.hoverNotice == .done(result), "with the result and its Undo on top")

        rig.capture.undo()
        #expect(try rig.model.database().tasks(with: TaskStatus.allCases).isEmpty, "Undo from the hover works")
        #expect(rig.droplet.layout.notice?.isUndone == true, "the undone line opens the droplet on its own")
        rig.droplet.pointerMoved(inside: false)
        rig.timers.fire(open)
        #expect(!rig.droplet.layout.expanded)

        // A fresh result is offered for five minutes, then hover shows Today alone.
        rig.capture.text = "call the vet"
        rig.capture.submit(plain: false)
        await rig.capture.settle()
        rig.timers.fire(open)
        #expect(rig.capture.hoverNotice != nil)
        rig.timers.fire(recall)
        #expect(rig.capture.hoverNotice == nil)
    }

    @Test func runOrCancelNeverFoldsAndDoneWaitsForThePointerToLeave() async throws {
        let model = app()
        let project = try model.database().saveProject(title: "Old house")
        let timers = ManualTimers()
        let capture = QuickCapture(app: model, planner: { _ in CommandPlan(steps: [.archiveProject(id: project.id)]) }, suggestionsOn: { true }, journal: journal(), timer: timers.timer, now: timers.clock)
        let notch = TodayNotchController(model: model, capture: capture, presentsGlance: false, presents: false)
        let droplet = TodayDropletController(model: model, capture: capture, presents: false, reduceMotion: { false })
        TodayIndicators.route(.droplet, notch: notch, droplet: droplet)
        droplet.setVisible(true)

        capture.text = "archive old house"
        capture.submit(plain: false)
        await capture.settle()
        guard case .confirming = capture.notice else { Issue.record("expected a confirmation, got \(String(describing: capture.notice))"); return }
        #expect(droplet.layout.expanded, "Run or Cancel opens the droplet")
        droplet.pointerMoved(inside: true)
        droplet.pointerMoved(inside: false)
        droplet.press()
        #expect(timers.waiting.isEmpty)
        #expect(droplet.layout.expanded, "neither the pointer leaving nor a press closes it")

        droplet.pointerMoved(inside: true)
        capture.confirm()
        #expect(capture.result?.summary == "Archived project “Old house”")
        #expect(droplet.layout.expanded)
        droplet.done()
        #expect(!droplet.layout.expanded)
        droplet.pointerMoved(inside: true)
        try await rest()
        #expect(!droplet.layout.expanded, "the list does not pop open under the pointer that pressed Done")
        droplet.pointerMoved(inside: false)
        droplet.pointerMoved(inside: true)
        try await rest()
        #expect(droplet.layout.expanded, "a fresh hover opens it")
        #expect(!notch.isVisible)
    }

    /// Points in the panel (top-left origin): on the folded bead, and in the open panel away from the bead.
    private func points(_ droplet: TodayDropletController) -> (bead: CGPoint, panel: CGPoint, away: CGPoint) {
        let layout = droplet.layout
        let bead = TodayDropletLayout.hoverRect(outline: .collapsed, expanded: false, edge: layout.edge, panel: layout.panelSize)
        let open = TodayDropletLayout.hoverRect(outline: TodayDropletLayout.outline(expanded: true, edge: layout.edge, contentHeight: layout.contentHeight),
                                                expanded: true, edge: layout.edge, panel: layout.panelSize)
        let panel = CGPoint(x: open.midX, y: open.midY)
        #expect(open.contains(CGPoint(x: bead.midX, y: bead.midY)) && !bead.contains(panel))
        return (CGPoint(x: bead.midX, y: bead.midY), panel, CGPoint(x: -10, y: -10))
    }

    @Test(arguments: DropletEdge.allCases)
    func afterDoneTheDropletStaysFoldedUntilThePointerLeavesWhereThePanelWas(edge: DropletEdge) async throws {
        let rig = rig(.droplet)
        rig.droplet.layout.edge = edge
        rig.capture.text = "buy milk"
        rig.capture.submit(plain: false)
        await rig.capture.settle()
        #expect(rig.droplet.layout.expanded)
        let at = points(rig.droplet)

        // On a side edge Done sits over the folded bead: press it there.
        rig.droplet.pointerMoved(at: at.bead)
        rig.droplet.done()
        #expect(!rig.droplet.layout.expanded)
        #expect(rig.capture.notice == nil)
        rig.droplet.pointerMoved(at: at.panel)
        rig.droplet.pointerMoved(at: at.bead)
        try await rest()
        #expect(!rig.droplet.layout.expanded, "off the bead and back, still where the panel was: it stays folded")

        rig.droplet.pointerMoved(at: at.away)
        rig.droplet.pointerMoved(at: at.bead)
        try await rest()
        #expect(rig.droplet.layout.expanded, "a fresh hover opens it")
        #expect(rig.droplet.layout.notice == nil)
        #expect(rig.capture.hoverNotice == nil, "on Today alone: the result Done closed does not come back")
    }

    @Test func doneOnARecalledResultInTheDropletEndsTheRecall() async throws {
        let rig = rig(.droplet)
        rig.capture.text = "buy milk"
        rig.capture.submit(plain: false)
        await rig.capture.settle()
        rig.timers.fire(open)
        let at = points(rig.droplet)

        rig.droplet.pointerMoved(at: at.bead)
        try await rest()
        #expect(rig.droplet.layout.expanded)
        #expect(rig.capture.hoverNotice != nil, "the folded result comes back with its Undo")
        rig.droplet.pointerMoved(at: at.panel)
        rig.droplet.done()
        #expect(!rig.droplet.layout.expanded)
        #expect(rig.capture.hoverNotice == nil)
        #expect(rig.timers.waiting.isEmpty, "no recall clock left")

        rig.droplet.pointerMoved(at: at.away)
        rig.droplet.pointerMoved(at: at.bead)
        try await rest()
        #expect(rig.droplet.layout.expanded)
        #expect(rig.capture.hoverNotice == nil, "Today alone")
    }

    @Test func undoStillShowsTheUndoneLineInTheDroplet() async throws {
        let rig = rig(.droplet)
        rig.capture.text = "buy milk"
        rig.capture.submit(plain: false)
        await rig.capture.settle()
        rig.droplet.pointerMoved(at: points(rig.droplet).panel)
        rig.capture.undo()
        #expect(rig.droplet.layout.expanded)
        #expect(rig.droplet.layout.notice?.isUndone == true)
    }

    // The tallest Today panel: a recalled result with a note above a full list.
    @Test func aRecalledNoteAboveAFullListStillFitsTheDroplet() async throws {
        let model = app()
        let store = try model.database()
        for index in 1...20 {
            let task = try store.clarify(try store.capture(Capture(title: "Today task \(index)")).id, as: Clarification(disposition: .nextAction, duplicates: .allow))
            _ = try store.commitToday(task.id)
        }
        model.refreshToday()
        let timers = ManualTimers()
        let capture = QuickCapture(app: model, planner: { _ in throw CancellationError() }, suggestionsOn: { true }, journal: journal(), timer: timers.timer, now: timers.clock)
        capture.text = String(repeating: "a long line typed into the bar ", count: 6)
        capture.submit(plain: false)
        await capture.settle()
        timers.fire(open)
        guard capture.hoverNotice != nil, capture.result?.note != nil else { Issue.record("expected a recalled fallback note"); return }

        for edge in DropletEdge.allCases {
            let layout = TodayDropletLayout()
            layout.edge = edge
            layout.expanded = true
            let size = layout.panelSize
            let host = NSHostingView(rootView: TodayDropletView(model: model, layout: layout, capture: capture, press: {}))
            host.frame = CGRect(origin: .zero, size: size)
            for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(100)) }
            #expect(layout.contentHeight > TodayDropletLayout.maxListHeight, "the list is full")
            #expect(layout.contentHeight <= TodayDropletLayout.maxContentHeight, "the panel fits on the \(edge) edge: \(layout.contentHeight)")
        }
    }
}

private extension QuickCaptureNotice {
    var isUndone: Bool { if case .done(let result) = self { result.undone } else { false } }
}

@MainActor
extension QuickCaptureDropletTests {
    // Review finding: routing to a hidden droplet replayed Run or Cancel, then hiding it erased the notice.
    @Test func switchingToAHiddenDropletKeepsRunOrCancelOnScreen() async throws {
        let rig = rig(.notch)
        let project = try rig.model.database().saveProject(title: "Archive me")
        let capture = QuickCapture(app: rig.model, planner: { _ in CommandPlan(steps: [.archiveProject(id: project.id)]) }, suggestionsOn: { true }, journal: journal())
        let notch = TodayNotchController(model: rig.model, capture: capture, presentsGlance: false, presents: false)
        let droplet = TodayDropletController(model: rig.model, capture: capture, presents: false)
        TodayIndicators.route(.notch, notch: notch, droplet: droplet)
        capture.text = "archive project"
        capture.submit(plain: false)
        await capture.settle()
        #expect(notch.isVisible)
        // TodayIndicators.apply(), lines 576-579, when Show Today Chip is off.
        TodayIndicators.route(.droplet, notch: notch, droplet: droplet)
        notch.setVisible(false)
        droplet.setVisible(false)
        #expect(capture.isOpen)
        #expect(droplet.isVisible, "Run/Cancel must stay visible after switching to Droplet")
        #expect(droplet.layout.expanded, "The confirmation must remain open")
    }

    // Review finding: a notice recovered at launch brought the notch up before the saved style was routed.
    @Test func aRecoveredNoticeWaitsForRoutingBeforeTheNotchComesUp() {
        let model = app()
        let pending = journal()
        pending.add(PendingCaptures.Entry(id: "quick-capture:review-recovery", text: "recovered text"))
        let capture = QuickCapture(app: model, journal: pending)
        capture.recoverPending()
        // App.swift constructs the notch after recoverPending, before applying the style.
        let notch = TodayNotchController(model: model, capture: capture, presentsGlance: false, presents: false)
        #expect(!notch.isVisible, "In Droplet/Floating mode the notch must never come up at startup")
    }

    // Review finding: the same ordering hid the working bead.
    @Test func switchingToAHiddenDropletWhileWorkingShowsTheBead() {
        let rig = rig(.notch)
        rig.capture.text = "buy milk"
        rig.capture.submit(plain: false)
        TodayIndicators.route(.droplet, notch: rig.notch, droplet: rig.droplet)
        rig.notch.setVisible(false)
        rig.droplet.setVisible(false)
        #expect(rig.droplet.isVisible, "A hidden indicator must still show the busy bead")
    }

    // Review finding: a new edge folded Run or Cancel, and nothing could open it again.
    @Test func changingTheEdgeKeepsRunOrCancelOpen() async throws {
        let model = app()
        let project = try model.database().saveProject(title: "Old project")
        let capture = QuickCapture(app: model, planner: { _ in CommandPlan(steps: [.archiveProject(id: project.id)]) }, suggestionsOn: { true }, journal: journal())
        let droplet = TodayDropletController(model: model, capture: capture)
        droplet.reportsCapture = true
        capture.opensWorkingLine = false
        droplet.setVisible(true)
        defer { droplet.hide() }
        capture.text = "archive old project"
        capture.submit(plain: false)
        await capture.settle()
        #expect(droplet.layout.expanded)
        let defaults = InstanceScope.current.defaults
        let previous = defaults.object(forKey: DropletPlacement.edgeKey)
        defer { if let previous { defaults.set(previous, forKey: DropletPlacement.edgeKey) } else { defaults.removeObject(forKey: DropletPlacement.edgeKey) } }
        let next: DropletEdge = droplet.layout.edge == .right ? .left : .right
        defaults.set(next.rawValue, forKey: DropletPlacement.edgeKey)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
        #expect(droplet.layout.edge == next)
        #expect(capture.isOpen)
        #expect(droplet.layout.expanded, "Run/Cancel must remain expanded after moving to another edge")
    }

    // Review finding: a hovered droplet that hid kept holding the notice, so it never folded.
    @Test func aHoveredDropletThatHidesLetsTheNoticeFold() async throws {
        let rig = rig(.droplet)
        rig.capture.text = "buy milk"
        rig.capture.submit(plain: false)
        await rig.capture.settle()
        rig.droplet.pointerMoved(inside: true)
        #expect(rig.timers.waiting.isEmpty)
        TodayIndicators.route(.floating, notch: rig.notch, droplet: rig.droplet)
        rig.notch.setVisible(false)
        rig.droplet.setVisible(false)
        #expect(rig.timers.waiting == [open], "The hidden droplet must release its hover hold")
        // The hand-moved clock fires nothing by itself; a real one would fold the result and then end its Undo within these ten minutes.
        rig.timers.fire(open)
        rig.timers.now += 600
        TodayIndicators.route(.droplet, notch: rig.notch, droplet: rig.droplet)
        rig.droplet.setVisible(true)
        #expect(!rig.droplet.layout.expanded, "A ten-minute-old result should no longer open automatically")
    }
}

@MainActor
extension QuickCaptureDropletTests {
    // Review finding: switching from Droplet to Notch with the pointer resting where both reach, the incoming notch took the pointer's hold
    // and the departing droplet then cleared it, so the result folded under the pointer. Steps as the re-review probe ran them.
    @Test func theIncomingNotchKeepsThePointersHoldWhenTheDropletLetsGo() async throws {
        let rig = rig(.droplet)
        rig.capture.text = "overlapping result"
        rig.capture.submit(plain: false)
        await rig.capture.settle()
        rig.droplet.pointerMoved(inside: true)
        #expect(rig.timers.waiting.isEmpty)
        // The notch reports first and samples the pointer as a real show() does; only then does the droplet let go.
        rig.notch.reportsCapture = true
        rig.notch.pointerMoved(inside: true)
        rig.capture.opensWorkingLine = true
        rig.droplet.reportsCapture = false
        rig.notch.setVisible(true)
        rig.droplet.setVisible(false)
        #expect(rig.timers.waiting.isEmpty, "the pointer is still on the incoming notch")
        #expect(rig.capture.isOpen)
        rig.notch.pointerMoved(inside: false)
        #expect(rig.timers.waiting == [open], "it folds once the pointer leaves the notch")
    }

    // The same stationary pointer, in both directions, through route().
    @Test func aStationaryPointerKeepsItsHoldThroughASwitchEitherWay() async throws {
        for (from, to) in [(TodayIndicatorStyle.droplet, TodayIndicatorStyle.notch), (.notch, .droplet)] {
            let rig = rig(from)
            rig.capture.text = "overlapping result"
            rig.capture.submit(plain: false)
            if from == .notch { rig.timers.fire(open) }
            await rig.capture.settle()
            let outgoing: (Bool) -> Void = from == .droplet ? { rig.droplet.pointerMoved(inside: $0) } : { rig.notch.pointerMoved(inside: $0, onSun: false) }
            let incoming: (Bool) -> Void = to == .droplet ? { rig.droplet.pointerMoved(inside: $0) } : { rig.notch.pointerMoved(inside: $0, onSun: false) }
            outgoing(true)
            TodayIndicators.route(to, notch: rig.notch, droplet: rig.droplet)
            incoming(true)
            rig.notch.setVisible(to == .notch)
            rig.droplet.setVisible(to == .droplet)
            #expect(rig.timers.waiting.isEmpty, "\(from) to \(to): the pointer still holds the result")
            #expect(rig.capture.isOpen)
            incoming(false)
            #expect(rig.timers.waiting == [open], "\(from) to \(to): it folds once the pointer leaves")
        }
    }
}
