import SwiftUI
import LekonAgent
import LekonCore

/// Colors from the Tauri prototype's main window, which the morning window follows.
private extension Color {
    init(hex: UInt32) { self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255) }
    static let mIvory = Color(hex: 0xFBF6EA)
    static let mIvoryDeep = Color(hex: 0xF4EAD3)
    static let mCard = Color(hex: 0xFFFDF7)
    static let mLine = Color(hex: 0xE8DCC2)
    static let mInk = Color(hex: 0x3F2A1D)
    static let mInkSoft = Color(hex: 0x7D6552)
    static let mTerra = Color(hex: 0xC4602F)
    static let mTerraSoft = Color(hex: 0xF3DCCD)
    static let mTerraRim = Color(hex: 0xE7C2AB)
    static let mWarn = Color(hex: 0xB5562A)
    static let mRing = Color(hex: 0xB9A284)
    static let mReason = Color(hex: 0x8A5A3C)
}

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
                        Text(error).font(.system(size: 12)).foregroundStyle(Color.mWarn).padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 9).fill(Color.mTerraSoft)).padding(.bottom, 14)
                    }
                    if !model.must.isEmpty {
                        SectionHead(title: "Must", sub: "Already on Today: due or overdue")
                        VStack(spacing: 8) { ForEach(model.must) { MorningRow(kind: .must, task: $0, flag: mustFlag($0), state: .added, actions: rowActions($0.id)) } }
                            .padding(.bottom, 22)
                    }
                    if !model.carried.isEmpty {
                        SectionHead(title: "Carried from yesterday", sub: "Unfinished commitments. They return only if you add them.")
                        VStack(spacing: 8) {
                            ForEach(model.carried, id: \.task.id) { item in
                                MorningRow(kind: .carried, task: item.task, flag: carriedFlag(item), hint: item.day >= 3 ? "Offered \(Self.spelled(item.day)) days running. It may be more than one action." : nil, state: model.state(of: item.task.id), actions: rowActions(item.task.id))
                            }
                        }.padding(.bottom, 22)
                    }
                    picksSection
                }
                .padding(.horizontal, 28).padding(.top, 40).padding(.bottom, 22)
            }
            footer
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 420)
        .background(Color.mIvory)
        .environment(\.colorScheme, .light)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text("Good morning").font(.system(size: 26, weight: .bold)).foregroundStyle(Color.mInk).accessibilityIdentifier("morning.title")
                Spacer()
                Text(progress).font(.system(size: 13)).foregroundStyle(Color.mInkSoft).accessibilityIdentifier("morning.progress")
            }
            Text(Date().formatted(.dateTime.weekday(.wide).month(.wide).day().year())).font(.system(size: 13)).foregroundStyle(Color.mInkSoft)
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
                .font(.system(size: 11.5)).foregroundStyle(Color.mInkSoft).padding(.top, 8)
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
            Image(systemName: icon).font(.system(size: 14)).foregroundStyle(Color.mInkSoft).frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.mInk)
                Text(detail).font(.system(size: 12)).foregroundStyle(Color.mInkSoft).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(button, action: action).buttonStyle(PillStyle()).accessibilityIdentifier(id)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.mIvoryDeep.opacity(0.6)))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(summary).font(.system(size: 11.5)).foregroundStyle(Color.mInkSoft).accessibilityIdentifier("morning.summary")
            Spacer()
            if model.counts.left > 0 {
                Button("Skip the rest") { model.skipRest() }.buttonStyle(PillStyle()).accessibilityIdentifier("morning.skipRest")
            }
            Button(action: actions.openToday) { Text("Open Today  ⏎") }
                .buttonStyle(PillStyle(primary: true)).keyboardShortcut(.defaultAction).accessibilityIdentifier("morning.openToday")
        }
        .padding(.horizontal, 28).padding(.vertical, 14)
        .background(Color.mIvoryDeep.opacity(0.5))
        .overlay(alignment: .top) { Rectangle().fill(Color.mLine).frame(height: 1) }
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
        MorningRow.Actions(add: { model.add(id) }, skip: { model.skip(id) }, undoAdd: { model.undoAdd(id) }, undoSkip: { model.undoSkip(id) }, split: { actions.edit(id) })
    }

    private func mustFlag(_ task: LekonTask) -> String? {
        guard let due = task.due else { return nil }
        let today = DateResolver(timeZone: .autoupdatingCurrent).day(Date())
        if let instant = due.instant, DateResolver(timeZone: .autoupdatingCurrent).day(instant) == today { return "Today \(instant.formatted(date: .omitted, time: .shortened))" }
        let day = due.day ?? DateResolver(timeZone: .autoupdatingCurrent).day(due.instant!)
        guard day < today, let date = try? DateResolver(timeZone: .autoupdatingCurrent).date(day) else { return "Due today" }
        return "Overdue · due \(date.formatted(.dateTime.weekday(.abbreviated)))"
    }

    private func carriedFlag(_ item: CarriedTask) -> String {
        let resolver = DateResolver(timeZone: .autoupdatingCurrent)
        guard let since = try? resolver.date(item.since) else { return "" }
        let days = resolver.calendar.dateComponents([.day], from: since, to: resolver.calendar.startOfDay(for: Date())).day ?? 0
        let label = days < 7 ? since.formatted(.dateTime.weekday(.abbreviated)) : since.formatted(.dateTime.month(.abbreviated).day())
        return item.day >= 3 ? "since \(label) · \(Self.ordinal(item.day)) day" : "since \(label)"
    }

    static func ordinal(_ n: Int) -> String {
        let suffix = (11...13).contains(n % 100) ? "th" : [1: "st", 2: "nd", 3: "rd"][n % 10] ?? "th"
        return "\(n)\(suffix)"
    }

    static func spelled(_ n: Int) -> String {
        n < 10 ? ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"][n] : "\(n)"
    }
}

private struct SectionHead: View {
    var title: String
    var sub: String
    var aside: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.system(size: 17, weight: .bold)).foregroundStyle(Color.mInk)
                Spacer()
                if let aside { Text(aside).font(.system(size: 11.5)).foregroundStyle(Color.mInkSoft) }
            }
            Text(sub).font(.system(size: 13)).foregroundStyle(Color.mInkSoft)
        }.padding(.bottom, 8)
    }
}

private struct PillStyle: ButtonStyle {
    var primary = false
    var tinted = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: primary ? .semibold : .regular))
            .foregroundStyle(primary ? Color.white : tinted ? Color.mWarn : Color.mInk)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 7).fill(primary ? Color.mTerra : tinted ? Color.mTerraSoft : Color.mIvory))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(primary ? Color.mTerra : tinted ? Color.mTerraRim : Color.mLine))
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Rectangle())
    }
}

struct MorningRow: View {
    enum Kind { case must, carried, pick }
    struct Actions { var add: () -> Void; var skip: () -> Void; var undoAdd: () -> Void; var undoSkip: () -> Void; var split: () -> Void }

    var kind: Kind
    var task: LekonTask
    var flag: String? = nil
    var reason: String? = nil
    var hint: String? = nil
    var state: MorningRowState
    var actions: Actions

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            mark.padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(task.title).font(.system(size: 13, weight: .medium)).foregroundStyle(state == .skipped ? Color.mInkSoft : Color.mInk)
                    .strikethrough(state == .skipped, color: .mInkSoft)
                HStack(spacing: 10) {
                    if let project = task.projectTitle { Text(project) }
                    if let minutes = task.estimateMinutes { Text("\(minutes) min") }
                    if let flag { Text(flag).foregroundStyle(kind == .must ? Color.mWarn : Color.mTerra).fontWeight(.medium) }
                }.font(.system(size: 11.5)).foregroundStyle(Color.mInkSoft)
                if let reason, state != .skipped {
                    Text(reason).font(.system(size: 12)).italic().foregroundStyle(Color.mReason).padding(.top, 1).fixedSize(horizontal: false, vertical: true)
                }
                if let hint, state == .pending {
                    HStack(spacing: 6) {
                        Image(systemName: "scissors").font(.system(size: 10))
                        Text(hint)
                        Button("Split…", action: actions.split).buttonStyle(.plain).underline().accessibilityIdentifier("morning.split.\(task.id)")
                    }.font(.system(size: 11.5)).foregroundStyle(Color.mWarn).padding(.top, 2).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 12).padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.mCard))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(state == .added && kind != .must ? Color.mTerraRim : Color.mLine))
        .opacity(state == .skipped ? 0.6 : 1)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("morning.row.\(task.id)")
    }

    @ViewBuilder private var mark: some View {
        switch kind {
        case .must: Circle().stroke(Color.mRing, lineWidth: 1.6).frame(width: 20, height: 20)
        case .carried: Image(systemName: "arrow.uturn.forward.circle").font(.system(size: 19, weight: .light)).foregroundStyle(Color.mRing)
        case .pick: Image(systemName: "sparkle").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.mTerra)
                .frame(width: 20, height: 20).background(Circle().fill(Color.mTerraSoft))
        }
    }

    @ViewBuilder private var trailing: some View {
        switch (kind, state) {
        case (.must, _):
            Text("On Today").font(.system(size: 11.5)).foregroundStyle(Color.mInkSoft).padding(.top, 3)
        case (_, .pending):
            HStack(spacing: 6) {
                Button("Skip", action: actions.skip).buttonStyle(PillStyle()).accessibilityIdentifier("morning.skip.\(task.id)")
                Button("Add to Today", action: actions.add).buttonStyle(PillStyle(primary: true)).accessibilityIdentifier("morning.add.\(task.id)")
            }
        case (_, .added):
            Button("✓ On Today", action: actions.undoAdd).buttonStyle(PillStyle(tinted: true)).help("Undo: take it off Today").accessibilityIdentifier("morning.undoAdd.\(task.id)")
        case (_, .skipped):
            HStack(spacing: 6) {
                Text("Skipped for today").font(.system(size: 11.5)).foregroundStyle(Color.mInkSoft)
                Button("Undo", action: actions.undoSkip).buttonStyle(PillStyle()).accessibilityIdentifier("morning.undoSkip.\(task.id)")
            }
        }
    }
}

private struct SkeletonRow: View {
    var short = false
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Circle().fill(Color.mIvoryDeep).frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 7) {
                RoundedRectangle(cornerRadius: 4).fill(Color.mIvoryDeep).frame(width: short ? 180 : 220, height: 11)
                RoundedRectangle(cornerRadius: 4).fill(Color.mIvoryDeep.opacity(0.7)).frame(width: short ? 110 : 140, height: 9)
            }
            Spacer()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.mCard))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.mLine, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
    }
}
