import Darwin
import Foundation
import LekonAgent
import LekonCore
import SQLite3

let usage = """
usage:
  LekonAgentProbe seed --db <path> [--project <title>]... [--context <label>]... [--task <title>]...
  LekonAgentProbe propose --db <path> --task <id> [--cold] [--warm-seconds <s>]
  LekonAgentProbe suggest --db <path> --draft <text> [--cold] [--warm-seconds <s>]
  LekonAgentProbe command --db <path> --text <text> [--apply]   (prints the validated quick capture plan; --apply runs it)
  LekonAgentProbe bench [--db <path>] --runs <n>
  LekonAgentProbe bench [--db <path>] --backlog <n> [--max-workers <n>] [--warm-seconds <s>] [--linger <s>]
  LekonAgentProbe arguments --agent <claude_code|codex> --dir <agent folder> [--model <id>]   (prints {"arguments", "environment"})
"""

struct Options {
    private static let seconds: Set<String> = ["--warm-seconds", "--linger"]
    private static let counts: Set<String> = ["--runs", "--backlog", "--max-workers"]
    private var values: [String: [String]] = [:]
    private var flags: Set<String> = []
    init(_ arguments: [String]) {
        var index = 0
        while index < arguments.count {
            let key = arguments[index]
            if key == "--cold" || key == "--apply" { flags.insert(key); index += 1; continue }
            guard key.hasPrefix("--"), index + 1 < arguments.count else { fail("Unexpected argument \(key).\n\(usage)") }
            values[key, default: []].append(arguments[index + 1])
            index += 2
        }
        for key in Self.seconds.union(Self.counts) {
            for text in values[key] ?? [] {
                guard let number = Double(text), number.isFinite, number >= 0, number <= 86_400 else { fail("\(key) needs a number from 0 to 86400.") }
                if Self.counts.contains(key) { guard number >= 1, number == number.rounded() else { fail("\(key) needs a whole number of at least 1.") } }
            }
        }
    }
    func all(_ key: String) -> [String] { values[key] ?? [] }
    func one(_ key: String) -> String? { values[key]?.last }
    func required(_ key: String) -> String {
        guard let value = one(key) else { fail("Missing \(key).\n\(usage)") }
        return value
    }
    func number(_ key: String, default value: Double) -> Double {
        guard let text = one(key) else { return value }
        guard let number = Double(text) else { fail("\(key) needs a number.") }
        return number
    }
    func has(_ flag: String) -> Bool { flags.contains(flag) }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

func seconds(_ from: Date, _ to: Date) -> String { String(format: "%.2f", to.timeIntervalSince(from)) }

func openStore(_ path: String) throws -> LekonStore {
    try LekonStore.open(databaseURL: ProbeDatabase.url(path), origin: "agent_probe")
}

func describe(_ availability: AgentAvailability) -> String {
    switch availability {
    case .ready(let url, let version): "ready \(url.path) \(version)"
    case .notInstalled: "not_installed"
    case .notSignedIn: "not_signed_in. Run claude in Terminal and sign in, then try again."
    case .unsupportedVersion(let version): "unsupported_version \(version)"
    case .failed(let detail): "failed \(detail)"
    }
}

func pretty(_ text: String) -> String {
    guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)), let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return text }
    return String(decoding: data, as: UTF8.self)
}

func storedBody(_ path: String, proposalId: String) -> String {
    var database: OpaquePointer?
    defer { sqlite3_close(database) }
    guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return "unreadable" }
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_prepare_v2(database, "SELECT body FROM proposals WHERE id = ?", -1, &statement, nil) == SQLITE_OK else { return "unreadable" }
    sqlite3_bind_text(statement, 1, proposalId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return "missing" }
    return pretty(String(cString: text))
}

func draftJSON(_ body: ProposalBody) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try! encoder.encode(body), as: UTF8.self)
}

func startEngine(_ store: LekonStore, maxWorkers: Int? = nil) async -> ProposalEngine {
    var configuration = ProposalEngine.Configuration()
    configuration.environment.merge(ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("FAKE_AGENT_") }) { $1 }
    if let maxWorkers { configuration.maxWorkers = maxWorkers }
    let engine = ProposalEngine(store: store, configuration: configuration)
    let availability = await engine.start()
    print("availability \(describe(availability))")
    guard case .ready = availability else { exit(1) }
    return engine
}

func awaitStored(_ engine: ProposalEngine, count: Int, onStored: (Proposal, ProposalEngine.Timing) -> Void) async {
    var stored = 0
    for await event in engine.events {
        switch event {
        case .stored(let proposal, let timing):
            onStored(proposal, timing)
            stored += 1
            if stored == count { return }
        case .skipped(let taskId, let reason):
            fail("skipped \(taskId): \(reason)")
        case .availability(let availability):
            guard case .ready = availability else { fail("availability \(describe(availability))") }
        case .rateLimited(let until):
            print("rate_limited_until \(ISO8601DateFormatter().string(from: until))")
        }
    }
}

func agentChildren() -> Int {
    var pids = [pid_t](repeating: 0, count: 256)
    let count = proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    return max(Int(count), 0)
}

func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return .nan }
    return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
}

func percentile90(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return .nan }
    return sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.9).rounded(.up)) - 1)]
}

func propose(_ options: Options) async throws {
    let path = options.required("--db")
    let store = try openStore(path)
    let taskId = options.required("--task")
    let task = try store.show(taskId).task
    print("task \(task.id) \(task.title)")
    let engine = await startEngine(store, maxWorkers: 1)
    if !options.has("--cold") { try await Task.sleep(for: .seconds(options.number("--warm-seconds", default: 5))) }
    await engine.enqueue(taskId)
    await awaitStored(engine, count: 1) { proposal, timing in
        print("spawn_to_dispatch_s \(seconds(timing.workerSpawned, timing.dispatched))")
        print("result_s \(seconds(timing.dispatched, timing.answered))")
        print("stored_s \(seconds(timing.enqueued, timing.stored))")
        print("model \(proposal.model)")
        print("proposal \(proposal.id) state \(proposal.state.rawValue)")
        print("body \(storedBody(path, proposalId: proposal.id))")
    }
    await engine.stop()
}

func suggest(_ options: Options) async throws {
    let store = try openStore(options.required("--db"))
    let draft = options.required("--draft")
    let engine = await startEngine(store)
    if !options.has("--cold") {
        await engine.prepareBar()
        try await Task.sleep(for: .seconds(options.number("--warm-seconds", default: 5)))
    }
    let started = Date()
    let body = try await engine.suggest(draft: draft)
    print("result_s \(seconds(started, Date()))")
    print("body \(draftJSON(body))")
    await engine.stop()
}

func command(_ options: Options) async throws {
    let store = try openStore(options.required("--db"))
    let engine = await startEngine(store)
    let started = Date()
    let plan = try await engine.command(text: options.required("--text"))
    print("result_s \(seconds(started, Date()))")
    for step in plan.steps { print("step \(step)") }
    print("needs_confirmation \(plan.needsConfirmation)")
    if options.has("--apply"), !plan.isEmpty {
        for applied in try store.apply(plan).applied { print("applied \(applied.kind.rawValue) \(applied.title) \(applied.status?.rawValue ?? "")") }
    }
    await engine.stop()
}

func bench(_ options: Options) async throws {
    let path = options.one("--db") ?? FileManager.default.temporaryDirectory.appendingPathComponent("lekon-probe-\(UUID().uuidString)/db.sqlite").path
    print("db \(path)")
    let store = try openStore(path)
    if options.one("--backlog") != nil {
        let backlog = Int(options.number("--backlog", default: 1))
        let maxWorkers = Int(options.number("--max-workers", default: 3))
        let tasks = try (1...backlog).map { try store.capture(Capture(title: "bench backlog \($0): call dentist about cleaning next week")) }
        let engine = await startEngine(store, maxWorkers: maxWorkers)
        try await Task.sleep(for: .seconds(options.number("--warm-seconds", default: 5)))
        let sampling = Task {
            var peak = 0
            while !Task.isCancelled {
                peak = max(peak, agentChildren())
                try? await Task.sleep(for: .milliseconds(100))
            }
            return peak
        }
        let started = Date()
        for task in tasks { await engine.enqueue(task.id) }
        await awaitStored(engine, count: backlog) { proposal, timing in
            print("stored \(proposal.taskId) result_s \(seconds(timing.dispatched, timing.answered)) since_start_s \(seconds(started, timing.stored))")
        }
        let total = Date().timeIntervalSince(started)
        sampling.cancel()
        print("backlog \(backlog) max_workers \(maxWorkers) total_s \(String(format: "%.2f", total)) peak_agent_processes \(await sampling.value)")
        print("pending_rows \(try store.pendingProposals().count) distinct_tasks \(Set(try store.pendingProposals().map(\.taskId)).count)")
        for second in 0..<Int(options.number("--linger", default: 0)) {
            try await Task.sleep(for: .seconds(1))
            let snapshot = await engine.snapshot()
            print("linger \(second + 1)s workers \(snapshot.workers) idle \(snapshot.idleWorkers) in_flight \(snapshot.inFlight) queued \(snapshot.queued) agent_processes \(agentChildren())")
        }
        await engine.stop()
        return
    }
    let runs = Int(options.number("--runs", default: 0))
    guard runs > 0 else { fail("Pass --runs or --backlog.\n\(usage)") }
    var warm: [Double] = [], cold: [Double] = []
    for run in 0..<runs {
        let isWarm = run % 2 == 0
        let task = try store.capture(Capture(title: "bench run \(run): call dentist about cleaning next week"))
        let engine = await startEngine(store, maxWorkers: 1)
        if isWarm { try await Task.sleep(for: .seconds(5)) }
        await engine.enqueue(task.id)
        await awaitStored(engine, count: 1) { _, timing in
            let elapsed = timing.stored.timeIntervalSince(timing.enqueued)
            if isWarm { warm.append(elapsed) } else { cold.append(elapsed) }
            print("run \(run) \(isWarm ? "warm" : "cold") enqueue_to_stored_s \(String(format: "%.2f", elapsed))")
        }
        await engine.stop()
    }
    print(String(format: "warm n %d median_s %.2f p90_s %.2f", warm.count, median(warm), percentile90(warm)))
    print(String(format: "cold n %d median_s %.2f p90_s %.2f", cold.count, median(cold), percentile90(cold)))
}

let arguments = Array(CommandLine.arguments.dropFirst())
let options = Options(Array(arguments.dropFirst()))
do {
    switch arguments.first {
    case "seed":
        let store = try openStore(options.required("--db"))
        for title in options.all("--project") { let project = try store.saveProject(title: title); print("project \(project.id) \(project.title)") }
        for label in options.all("--context") { let context = try store.saveContext(label: label); print("context \(context.id) \(context.label)") }
        for title in options.all("--task") { let task = try store.capture(Capture(title: title)); print("task \(task.id) \(task.title)") }
    case "propose": try await propose(options)
    case "suggest": try await suggest(options)
    case "command": try await command(options)
    case "bench": try await bench(options)
    case "arguments":
        guard let kind = AgentKind(rawValue: options.required("--agent")), let backend = AgentManifest.bundled.backend(kind) else { fail("--agent needs claude_code or codex.") }
        let directory = URL(fileURLWithPath: options.required("--dir"), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let environment = AgentEnvironment.withoutSecrets(AgentEnvironment.child(from: ProcessInfo.processInfo.environment))
        let line = try backend.launch(workingDirectory: directory, systemPrompt: AgentManifest.bundled.systemPrompt, model: options.one("--model"), environment: environment)
        print(String(decoding: try JSONSerialization.data(withJSONObject: ["arguments": line.arguments, "environment": line.environment], options: [.withoutEscapingSlashes, .sortedKeys]), as: UTF8.self))
    default: fail(usage)
    }
} catch {
    fail("error: \(error.localizedDescription)")
}
