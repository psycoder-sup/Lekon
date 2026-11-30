import Foundation

struct InvalidProposal: Error { var message: String }

enum LabelMatch {
    static func same(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(b.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }
}

struct ProposalWire: Codable {
    static let version = 1
    var v: Int?
    var kind: String
    var question: String?
    var title: String?
    var disposition: String?
    var today: Bool?
    var person: String?
    var reason: String?
    var projectId: String?
    var newProject: String?
    var contextIds: [String]?
    var newContexts: [String]?
    var due: String?
    var estimateMinutes: Int?
    var note: String?
    enum CodingKeys: String, CodingKey {
        case v, kind, question, title, disposition, today, person, reason, due, note
        case projectId = "project_id", newProject = "new_project", contextIds = "context_ids", newContexts = "new_contexts", estimateMinutes = "estimate_minutes"
    }

    init(kind: String) { self.kind = kind }

    init(_ body: ProposalBody) {
        self.init(kind: "")
        v = Self.version
        switch body {
        case .question(let text):
            kind = "question"; question = text
        case .clarify(let proposed):
            kind = "clarify"; title = proposed.title
            switch proposed.disposition {
            case .nextAction(let today): disposition = "next_action"; self.today = today
            case .scheduled: disposition = "scheduled"
            case .someday: disposition = "someday"
            case .waitingFor(let who): disposition = "waiting_for"; person = who
            case .drop(let why):
                disposition = "drop"; reason = why; note = proposed.note
                return
            }
            switch proposed.project {
            case .existing(let id)?: projectId = id
            case .create(let name)?: newProject = name
            case nil: break
            }
            contextIds = proposed.contexts.compactMap { if case .existing(let id) = $0 { id } else { nil } }
            newContexts = proposed.contexts.compactMap { if case .create(let label) = $0 { label } else { nil } }
            due = proposed.due; estimateMinutes = proposed.estimateMinutes; note = proposed.note
        }
    }

    func structured() throws -> ProposalBody {
        switch kind {
        case "question":
            guard let question else { throw InvalidProposal(message: "A question needs text.") }
            return .question(question)
        case "clarify":
            guard let title, let disposition else { throw InvalidProposal(message: "A clarification needs a title and a disposition.") }
            let proposed: ProposedDisposition
            switch disposition {
            case "next_action": proposed = .nextAction(today: today ?? false)
            case "scheduled": proposed = .scheduled
            case "someday": proposed = .someday
            case "waiting_for":
                guard let person, !person.isEmpty else { throw InvalidProposal(message: "Who is this waiting on?") }
                proposed = .waitingFor(person: person)
            case "drop":
                return .clarify(ProposedClarification(title: title, disposition: .drop(reason: reason ?? ""), note: note))
            default: throw InvalidProposal(message: "The suggestion had an unknown triage outcome. What should this item become?")
            }
            if disposition == "scheduled", due == nil { throw InvalidProposal(message: "When is this scheduled for?") }
            let project: ProposedProject? = projectId.map { .existing(id: $0) } ?? newProject.map { .create(title: $0) }
            let contexts = (contextIds ?? []).map { ProposedContext.existing(id: $0) } + (newContexts ?? []).map { ProposedContext.create(label: $0) }
            return .clarify(ProposedClarification(title: title, disposition: proposed, project: project, contexts: contexts, due: due, estimateMinutes: estimateMinutes, note: note))
        default:
            throw InvalidProposal(message: "The suggestion had an unknown kind. What should this item become?")
        }
    }
}

enum ProposalCodec {
    private static let encoder: JSONEncoder = { let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return encoder }()
    static func encode(_ body: ProposalBody) throws -> String { String(decoding: try encoder.encode(ProposalWire(body)), as: UTF8.self) }
    static func decode(_ text: String) throws -> ProposalBody {
        let wire = try JSONDecoder().decode(ProposalWire.self, from: Data(text.utf8))
        guard wire.v == ProposalWire.version else { throw InvalidProposal(message: "Unsupported proposal version.") }
        return try wire.structured()
    }
    static func canonical(_ body: ProposalBody) throws -> ProposalBody { try ProposalWire(body).structured() }
    static func sanitized(_ body: ProposalBody, now: Date, timeZone: TimeZone) throws -> ProposalBody {
        do { return try ProposalSanitizer.sanitize(ProposalWire(body), now: now, timeZone: timeZone).structured() }
        catch let invalid as InvalidProposal { return .question(invalid.message) }
    }
}

enum ProposalSanitizer {
    static let questionFallback = "What should this item become?"
    private static let invisible: Set<UInt32> = Set(0x202A...0x202E).union(0x2066...0x2069).union([0x200B, 0xFEFF])

    static func scrub(_ value: String?, limit: Int, field: String, keepNewlines: Bool = false) throws -> String? {
        guard let value else { return nil }
        let kept = String(String.UnicodeScalarView(value.unicodeScalars.filter {
            !invisible.contains($0.value) && ($0.properties.generalCategory != .control || (keepNewlines && $0 == "\n"))
        }))
        let trimmed = kept.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= limit else { throw InvalidProposal(message: "The suggested \(field) was too long. What should this item become?") }
        return trimmed.isEmpty ? nil : trimmed
    }

    static func sanitize(_ wire: ProposalWire, now: Date, timeZone: TimeZone) throws -> ProposalWire {
        switch wire.kind {
        case "question":
            var clean = ProposalWire(kind: "question")
            clean.v = ProposalWire.version
            clean.question = (try? scrub(wire.question, limit: 500, field: "question")) ?? questionFallback
            return clean
        case "clarify":
            break
        default:
            throw InvalidProposal(message: "The suggestion had an unknown kind. What should this item become?")
        }
        guard let title = try scrub(wire.title, limit: 500, field: "title") else { throw InvalidProposal(message: "The suggestion had no title. What should this item become?") }
        var clean = ProposalWire(kind: "clarify")
        clean.v = ProposalWire.version; clean.title = title
        clean.note = try scrub(wire.note, limit: 2000, field: "note", keepNewlines: true)
        switch wire.disposition {
        case "next_action": clean.disposition = "next_action"; clean.today = wire.today ?? false
        case "scheduled", "someday": clean.disposition = wire.disposition
        case "waiting_for":
            guard let person = try scrub(wire.person, limit: 200, field: "person") else { throw InvalidProposal(message: "Who is this waiting on?") }
            clean.disposition = "waiting_for"; clean.person = person
        case "drop":
            clean.disposition = "drop"; clean.reason = try scrub(wire.reason, limit: 500, field: "reason") ?? ""
            return clean
        default:
            throw InvalidProposal(message: "The suggestion had an unknown triage outcome. What should this item become?")
        }
        let resolver = DateResolver(timeZone: timeZone)
        if let due = try scrub(wire.due, limit: 100, field: "due date") {
            do { clean.due = resolver.text(try resolver.resolve(due, now: now)) }
            catch { throw InvalidProposal(message: "The suggested due date '\(due)' was not understood. When is this due?") }
        }
        clean.projectId = try scrub(wire.projectId, limit: 100, field: "project id")
        if clean.projectId == nil { clean.newProject = try scrub(wire.newProject, limit: 100, field: "project name") }
        clean.contextIds = try (wire.contextIds ?? []).compactMap { try scrub($0, limit: 100, field: "context id") }
        var created: [String] = []
        for label in try (wire.newContexts ?? []).compactMap({ try scrub($0, limit: 100, field: "context label") }) where !created.contains(where: { LabelMatch.same($0, label) }) { created.append(label) }
        clean.newContexts = created
        clean.estimateMinutes = wire.estimateMinutes.flatMap { $0 > 0 ? $0 : nil }
        return clean
    }
}

public enum ProposalValidator {
    public static func parse(_ data: Data, projects: [Project], contexts: [Context], now: Date, timeZone: TimeZone) -> ProposalBody {
        do {
            let wire = try JSONDecoder().decode(ProposalWire.self, from: data)
            return try body(try ProposalSanitizer.sanitize(wire, now: now, timeZone: timeZone), projects: projects, contexts: contexts)
        } catch let invalid as InvalidProposal {
            return .question(invalid.message)
        } catch {
            return .question("The suggestion could not be read. What should this item become?")
        }
    }

    private static func body(_ wire: ProposalWire, projects: [Project], contexts: [Context]) throws -> ProposalBody {
        guard wire.kind == "clarify", wire.disposition != "drop" else { return try wire.structured() }
        var clean = wire
        if let id = wire.projectId {
            guard projects.contains(where: { $0.id == id }) else { throw InvalidProposal(message: "The suggested project does not exist. Which project is this part of?") }
        } else if let name = wire.newProject, let match = projects.first(where: { LabelMatch.same($0.title, name) }) {
            clean.projectId = match.id; clean.newProject = nil
        }
        var existing: [String] = []
        for id in wire.contextIds ?? [] {
            guard contexts.contains(where: { $0.id == id }) else { throw InvalidProposal(message: "The suggested context does not exist. Where can this be done?") }
            existing.append(id)
        }
        var created: [String] = []
        for label in wire.newContexts ?? [] {
            if let match = contexts.first(where: { LabelMatch.same($0.label, label) }) { existing.append(match.id) } else { created.append(label) }
        }
        var seen = Set<String>()
        clean.contextIds = existing.filter { seen.insert($0).inserted }
        clean.newContexts = created
        return try clean.structured()
    }
}
