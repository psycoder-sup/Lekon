import Foundation
import Testing
@_spi(Sync) import LekonCore
@testable import LekonSync

/// SplitMix64, so a failing seed replays exactly.
private struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

private let labels = ["phone", "Phone", "home", "desk", "DESK", "errand"]
private let titles = ["Call the bank", "Book the plumber", "Renew passport", "Buy seeds", "Pay rent", "Email Kim", "Plan the trip"]
private let projectTitles = ["Garden", "Money", "Trip"]

/// One random edit through the store's public API, as the app, the MCP helper or quick capture would make it. A refusal by the store is a normal outcome.
private func randomEdit(_ device: Device, _ rng: inout Seeded) {
    let store = device.store
    let tasks = (try? store.list(TaskQuery(limit: 500)).items) ?? []
    let inbox = tasks.filter { $0.status == .inbox }, clarified = tasks.filter { $0.status != .inbox }
    let projects = (try? store.projects()) ?? [], contexts = (try? store.contexts()) ?? []
    func some<T>(_ values: [T]) -> T? { values.randomElement(using: &rng) }
    func tags() -> [String] { contexts.filter { _ in Bool.random(using: &rng) }.map(\.id) }
    func project() -> ProjectSelection? {
        switch Int.random(in: 0..<3, using: &rng) {
        case 0: return some(projects).map { .existing($0.id) }
        case 1: return .create(some(projectTitles)!)
        default: return nil
        }
    }
    func due() -> String { some(["today", "tomorrow", "2026-11-02", "2026-11-03T09:00:00+09:00"])! }
    _ = try? {
        switch Int.random(in: 0..<17, using: &rng) {
        case 0, 1: _ = try store.capture(Capture(title: some(titles)!, notes: Bool.random(using: &rng) ? "from \(device.name)" : nil))
        case 2, 3:
            guard let task = some(inbox) else { return }
            let disposition: Disposition = some([.nextAction, .someday, .waitingFor("Kim"), .scheduled(due())])!
            _ = try store.clarify(task.id, as: Clarification(disposition: disposition, project: project(), tags: tags(), estimateMinutes: Bool.random(using: &rng) ? 15 : nil, duplicates: .allow))
        case 4, 5:
            guard let task = some(clarified) else { return }
            var patch = TaskPatch()
            switch Int.random(in: 0..<8, using: &rng) {
            case 0: patch.title = some(titles)! + " (\(device.name))"
            case 1: patch.notes = Bool.random(using: &rng) ? .set("note from \(device.name)") : .clear
            case 2: patch.status = some([.nextAction, .someday, .done, .dropped])!
            case 3: patch.status = .waitingFor; patch.waitingOn = .set(some(["Kim", "Lee"])!)
            case 4: patch.status = .scheduled; patch.due = .set(due())
            case 5: patch.project = project().map { .set($0) } ?? .clear
            case 6: patch.tags = .set(tags())
            default: patch.estimateMinutes = Bool.random(using: &rng) ? .set(Int.random(in: 5...90, using: &rng)) : .clear
            }
            _ = try store.update(task.id, with: patch)
        case 6: if let task = some(clarified) { _ = try store.complete(task.id) }
        case 7: if let task = some(clarified) { _ = Bool.random(using: &rng) ? try store.commitToday(task.id) : try store.uncommitToday(task.id) }
        case 8: if let source = some(clarified), let target = some(clarified) { _ = try store.merge(source.id, into: target.id) }
        case 9:
            if let existing = some(projects), Bool.random(using: &rng) { _ = try store.saveProject(id: existing.id, title: some(projectTitles)!) }
            else { _ = try store.saveProject(title: some(projectTitles)!) }
        case 10: if let existing = some(projects) { try store.archiveProject(existing.id) }
        case 11:
            if let existing = some(contexts), Bool.random(using: &rng) { _ = try store.saveContext(id: existing.id, label: some(labels)!) }
            else { _ = try store.saveContext(label: some(labels)!) }
        case 12: if let existing = some(contexts) { try store.archiveContext(existing.id) }
        case 13, 14:
            // Quick capture commands, kept for Undo.
            var steps: [CommandStep] = []
            for _ in 0..<Int.random(in: 1...3, using: &rng) {
                switch Int.random(in: 0..<7, using: &rng) {
                case 0: steps.append(.capture(title: some(titles)!, notes: nil))
                case 1: steps.append(.createTask(CommandNewTask(title: some(titles)!, bucket: .nextAction, project: Bool.random(using: &rng) ? .create(some(projectTitles)!) : nil, contexts: tags(), today: Bool.random(using: &rng))))
                case 2: if let task = some(clarified) { steps.append(.editTask(id: task.id, CommandEdit(title: some(titles)!, bucket: some([.nextAction, .someday])))) }
                case 3: if let task = some(clarified) { steps.append(.complete(id: task.id)) }
                case 4: if let task = some(clarified) { steps.append(.commitToday(id: task.id)) }
                case 5: steps.append(.createProject(title: some(projectTitles)! + " \(device.name)"))
                default: if let existing = some(projects) { steps.append(.archiveProject(id: existing.id)) }
                }
            }
            device.undos.append(try store.apply(CommandPlan(steps: steps)).undo)
        case 15: _ = try store.carryOverToToday()
        default:
            guard !device.undos.isEmpty else { return }
            try store.undo(device.undos.removeLast())
        }
    }()
}

private func check(_ device: Device, _ context: String) throws {
    let problems = try device.violations()
    #expect(problems.isEmpty, "\(context): \(device.name): \(problems)")
}

/// Interleaved offline edits on three devices through one server: some offline, one with a skewed clock, one lapsed for a while.
/// After everyone syncs, every device and the server hold the same rows, and every store invariant held after every apply.
/// `SEED_BASE` shifts the seeds, so a longer hunt can run other ones: `SEED_BASE=1000 swift test --filter threeReplicasConverge`.
private let seedBase = UInt64(ProcessInfo.processInfo.environment["SEED_BASE"] ?? "") ?? 0
@Test(arguments: Array((seedBase + 1)...(seedBase + 12)))
func threeReplicasConverge(seed: UInt64) throws {
    var rng = Seeded(state: seed)
    let server = FakeServer()
    let devices = [try Device("mac", skew: 0, on: server), try Device("air", skew: -90, on: server), try Device("phone", skew: 45, on: server)]
    for step in 0..<400 {
        let device = devices.randomElement(using: &rng)!
        switch Int.random(in: 0..<20, using: &rng) {
        case 0, 1, 2:
            guard device.online else { continue }
            do { try device.sync(with: server) } catch SyncApplyError.pushFirst { #expect(device.skewed, "only a clock-skew refusal stops an apply") }
            try check(device, "seed \(seed) step \(step)")
        case 3: device.online.toggle()
        case 4: device.entitled = Bool.random(using: &rng) || !device.entitled
        case 5: device.skewed = Int.random(in: 0..<4, using: &rng) == 0
        case 6: device.clock.advance(Double(Int.random(in: 60...(30 * 3600), using: &rng)))
        default: randomEdit(device, &rng)
        }
    }
    for device in devices { device.online = true; device.entitled = true; device.skewed = false }
    var rounds = 0
    while true {
        rounds += 1
        let before = server.seq
        var changed = 0
        for device in devices {
            changed += try device.sync(with: server).changed
            try check(device, "seed \(seed) settling")
        }
        let pending = try devices.map { try $0.sync.pendingChanges().count }.reduce(0, +)
        if before == server.seq && changed == 0 && pending == 0 { break }
        try #require(rounds < 20, "seed \(seed) did not settle")
    }
    let dumps = try devices.map { try $0.dump() }
    #expect(dumps[0] == dumps[1] && dumps[1] == dumps[2], "seed \(seed): devices differ: \(Set(dumps[0]).symmetricDifference(dumps[1]).union(Set(dumps[1]).symmetricDifference(dumps[2])).sorted())")
    #expect(dumps[0].count > 10, "seed \(seed): the run made real data")
    let serverRows = server.liveRows
    for device in devices {
        let live = try device.sync.records().map(\.row).filter(\.isLive)
        #expect(live == serverRows, "seed \(seed): \(device.name) differs from the server: \(Set(live).symmetricDifference(serverRows).sorted { $0.key < $1.key })")
    }
}
