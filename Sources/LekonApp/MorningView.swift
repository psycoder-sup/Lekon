import SwiftUI
import LekonAgent
import LekonCore

struct MorningActions {
    var openToday: () -> Void = {}
    var edit: (String) -> Void = { _ in }
    var settings: () -> Void = {}
}

struct MorningView: View {
    @ObservedObject var model: MorningModel
    var actions: MorningActions

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    if let error = model.error {
                        Text(error).font(.system(size: 12)).foregroundStyle(Theme.accentText).padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 9).fill(Theme.accentSoft)).padding(.bottom, 14)
                    }
                    if !model.must.isEmpty {
                        SectionHead(title: "Must", sub: "Already on Today: due or overdue")
                        VStack(spacing: 8) { ForEach(model.must) { MorningRow(kind: .must, task: $0, flag: mustFlag($0), state: .added, actions: rowActions($0.id)) } }
                            .padding(.bottom, 22)
                    }
                    if !model.carried.isEmpty { carriedNote.padding(.bottom, 22) }
                    picksSection
                }
                .padding(.horizontal, 28).padding(.top, 40).padding(.bottom, 22)
            }
            footer
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 420)
        .background(Theme.canvas)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text("Good morning").font(.system(size: 26, weight: .bold)).foregroundStyle(Theme.ink).accessibilityIdentifier("morning.title")
                Spacer()
                Text(progress).font(.system(size: 13)).foregroundStyle(Theme.inkSoft).accessibilityIdentifier("morning.progress")
            }
            Text(Date().formatted(.dateTime.weekday(.wide).month(.wide).day().year())).font(.system(size: 13)).foregroundStyle(Theme.inkSoft)
        }.padding(.bottom, 20)
    }

    private var progress: String {
        let counts = model.counts
        if counts.added + counts.skipped == 0 { return counts.left == 0 ? "" : "\(counts.left) to review" }
        return "\(counts.added) added · \(counts.skipped) skipped · \(counts.left) left"
    }

    @ViewBuilder private var picksSection: some View {
        switch model.picks {
        case .idle:
            EmptyView()
        case .ready(let picks):
            SectionHead(title: "Worth doing today", sub: picks.isEmpty ? "\(model.agentName) found nothing to add. Today looks full enough." : "Picked from Next Actions by \(model.agentName)", aside: picks.isEmpty ? nil : picks.count == 1 ? "1 pick" : "\(picks.count) picks")
            VStack(spacing: 8) {
                ForEach(picks, id: \.taskId) { pick in
                    if let task = model.pickTasks[pick.taskId] {
                        MorningRow(kind: .pick, task: task, reason: pick.reason, state: model.state(of: pick.taskId), actions: rowActions(pick.taskId))
                    }
                }
            }
        case .waiting(let since):
            TimelineView(.periodic(from: since, by: 1)) { context in
                SectionHead(title: "Worth doing today", sub: "\(model.agentName) is reading your Next Actions…", aside: "\(max(0, Int(context.date.timeIntervalSince(since)))) s")
            }
            VStack(spacing: 8) { SkeletonRow(); SkeletonRow(short: true) }
            Label("The rows above work now. Picks slot in when they arrive.", systemImage: "hourglass")
                .font(.system(size: 11.5)).foregroundStyle(Theme.inkSoft).padding(.top, 8)
        case .failed(let message):
            SectionHead(title: "Worth doing today", sub: "No picks this time")
            notice(icon: "exclamationmark.circle", title: message, detail: "Must and carried items are unaffected.", button: "Retry", id: "morning.retry") { model.fetchPicks(force: true) }
        case .unavailable(let message):
            SectionHead(title: "Worth doing today", sub: "Needs Claude Code or Codex")
            notice(icon: "sparkle", title: "No AI picks", detail: message, button: "Set up…", id: "morning.setup", action: actions.settings)
        }
    }

    private func notice(icon: String, title: String, detail: String, button: String, id: String, action: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.system(size: 14)).foregroundStyle(Theme.inkSoft).frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink)
                Text(detail).font(.system(size: 12)).foregroundStyle(Theme.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(button, action: action).buttonStyle(PillStyle()).accessibilityIdentifier(id)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.sidebar))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(summary).font(.system(size: 11.5)).foregroundStyle(Theme.inkSoft).accessibilityIdentifier("morning.summary")
            Spacer()
            if model.counts.left > 0 {
                Button("Skip the rest") { model.skipRest() }.buttonStyle(PillStyle()).accessibilityIdentifier("morning.skipRest")
            }
            Button(action: actions.openToday) { Text("Open Today  ⏎") }
                .buttonStyle(PillStyle(primary: true)).keyboardShortcut(.defaultAction).accessibilityIdentifier("morning.openToday")
        }
        .padding(.horizontal, 28).padding(.vertical, 14)
        .background(Theme.sidebar)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    /// C's end card, kept live: what Today holds now and roughly how long it takes.
    private var summary: String {
        let committed = model.todayCount - model.must.count
        var text = "Today: \(model.must.count) Must + \(committed) Committed"
        if model.todayMinutes > 0 {
            let hours = model.todayMinutes / 60, minutes = model.todayMinutes % 60
            text += " · about " + (hours > 0 ? "\(hours) h \(minutes) min" : "\(minutes) min")
        }
        return text
    }

    private func rowActions(_ id: String) -> MorningRow.Actions {
        MorningRow.Actions(add: { model.add(id) }, skip: { model.skip(id) }, undoAdd: { model.undoAdd(id) }, undoSkip: { model.undoSkip(id) })
    }

    private func mustFlag(_ task: LekonTask) -> String? {
        guard let due = task.due else { return nil }
        let today = DateResolver(timeZone: .autoupdatingCurrent).day(Date())
        if let instant = due.instant, DateResolver(timeZone: .autoupdatingCurrent).day(instant) == today { return "Today \(instant.formatted(date: .omitted, time: .shortened))" }
        let day = due.day ?? DateResolver(timeZone: .autoupdatingCurrent).day(due.instant!)
        guard day < today, let date = try? DateResolver(timeZone: .autoupdatingCurrent).date(day) else { return "Due today" }
        return "Overdue · due \(date.formatted(.dateTime.weekday(.abbreviated)))"
    }

    /// Read-only: carried tasks are already on Today, so the note only says which ones came over.
    private var carriedNote: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "arrow.uturn.forward.circle").font(.system(size: 19, weight: .light)).foregroundStyle(Theme.check).frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.carriedTitle(model.carried.count)).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink).accessibilityIdentifier("morning.carried.title")
                    Text("Unfinished from your last day. Already on Today, so there is nothing to add.").font(.system(size: 12)).foregroundStyle(Theme.inkSoft)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                ForEach(model.carried, id: \.task.id) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(item.task.title).font(.system(size: 12.5)).foregroundStyle(Theme.ink).lineLimit(1)
                        if let project = item.task.projectTitle { Text(project).font(.system(size: 11.5)).foregroundStyle(Theme.inkSoft).lineLimit(1) }
                        Spacer(minLength: 8)
                        // A task carried three days running may be more than one action; Split opens it in the editor.
                        if item.day >= 3 {
                            Button("Split…") { actions.edit(item.task.id) }.buttonStyle(.plain).underline().font(.system(size: 11.5)).foregroundStyle(Theme.accentText)
                                .help("It may be more than one action").accessibilityIdentifier("morning.split.\(item.task.id)")
                        }
                        Text(CarriedFlag.text(item)).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.accentText).fixedSize()
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("morning.carried.\(item.task.id)")
                }
            }.padding(.leading, 32)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.sidebar))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("morning.carried")
    }

    static func carriedTitle(_ count: Int) -> String {
        count == 1 ? "1 task carried over to Today" : "\(count) tasks carried over to Today"
    }
}

private struct SectionHead: View {
    var title: String
    var sub: String
    var aside: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.system(size: 17, weight: .bold)).foregroundStyle(Theme.ink)
                Spacer()
                if let aside { Text(aside).font(.system(size: 11.5)).foregroundStyle(Theme.inkSoft) }
            }
            Text(sub).font(.system(size: 13)).foregroundStyle(Theme.inkSoft)
        }.padding(.bottom, 8)
    }
}

private struct PillStyle: ButtonStyle {
    var primary = false
    var tinted = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: primary ? .semibold : .regular))
            .foregroundStyle(primary ? Theme.onAccent : tinted ? Theme.accentText : Theme.ink)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 7).fill(primary ? Theme.accentFill : tinted ? Theme.accentSoft : Theme.canvas))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(primary ? Theme.accentFill : tinted ? Theme.accentLine : Theme.line))
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Rectangle())
    }
}

struct MorningRow: View {
    enum Kind { case must, pick }
    struct Actions { var add: () -> Void; var skip: () -> Void; var undoAdd: () -> Void; var undoSkip: () -> Void }

    var kind: Kind
    var task: LekonTask
    var flag: String? = nil
    var reason: String? = nil
    var state: MorningRowState
    var actions: Actions

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            mark.padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(task.title).font(.system(size: 13, weight: .medium)).foregroundStyle(state == .skipped ? Theme.inkSoft : Theme.ink)
                    .strikethrough(state == .skipped, color: Theme.inkSoft)
                HStack(spacing: 10) {
                    if let project = task.projectTitle { Text(project) }
                    if let minutes = task.estimateMinutes { Text("\(minutes) min") }
                    if let flag { Text(flag).foregroundStyle(kind == .must ? Theme.accentText : Theme.accentText).fontWeight(.medium) }
                }.font(.system(size: 11.5)).foregroundStyle(Theme.inkSoft)
                if let reason, state != .skipped {
                    Text(reason).font(.system(size: 12)).italic().foregroundStyle(Theme.inkSoft).padding(.top, 1).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 12).padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(state == .added && kind != .must ? Theme.accentLine : Theme.line))
        .opacity(state == .skipped ? 0.6 : 1)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("morning.row.\(task.id)")
    }

    @ViewBuilder private var mark: some View {
        switch kind {
        case .must: Circle().stroke(Theme.check, lineWidth: 1.6).frame(width: 20, height: 20)
        case .pick: Image(systemName: "sparkle").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accentText)
                .frame(width: 20, height: 20).background(Circle().fill(Theme.accentSoft))
        }
    }

    @ViewBuilder private var trailing: some View {
        switch (kind, state) {
        case (.must, _):
            Text("On Today").font(.system(size: 11.5)).foregroundStyle(Theme.inkSoft).padding(.top, 3)
        case (_, .pending):
            HStack(spacing: 6) {
                Button("Skip", action: actions.skip).buttonStyle(PillStyle()).accessibilityIdentifier("morning.skip.\(task.id)")
                Button("Add to Today", action: actions.add).buttonStyle(PillStyle(primary: true)).accessibilityIdentifier("morning.add.\(task.id)")
            }
        case (_, .added):
            Button("✓ On Today", action: actions.undoAdd).buttonStyle(PillStyle(tinted: true)).help("Undo: take it off Today").accessibilityIdentifier("morning.undoAdd.\(task.id)")
        case (_, .skipped):
            HStack(spacing: 6) {
                Text("Skipped for today").font(.system(size: 11.5)).foregroundStyle(Theme.inkSoft)
                Button("Undo", action: actions.undoSkip).buttonStyle(PillStyle()).accessibilityIdentifier("morning.undoSkip.\(task.id)")
            }
        }
    }
}

private struct SkeletonRow: View {
    var short = false
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Circle().fill(Theme.sidebar).frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 7) {
                RoundedRectangle(cornerRadius: 4).fill(Theme.sidebar).frame(width: short ? 180 : 220, height: 11)
                RoundedRectangle(cornerRadius: 4).fill(Theme.line).frame(width: short ? 110 : 140, height: 9)
            }
            Spacer()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.line, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
    }
}
