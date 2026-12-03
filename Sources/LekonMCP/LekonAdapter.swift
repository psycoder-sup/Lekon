import Foundation
import LekonCore
import MCP

actor LekonAdapter {
    private var store: LekonStore?
    private var refusal: String?
    /// The local day carry-over last ran for, so an assistant calling while the Mac app is closed still sees carried tasks on Today.
    private var carriedOverDay: String?

    func initialize(clientName: String) throws {
        guard store == nil, refusal == nil else { throw MCPError.invalidRequest("This Lekon connection is already initialized.") }
        guard !clientName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPError.invalidParams("clientInfo.name must identify the MCP client so captures have trustworthy provenance.")
        }
        // A failed initialize only tells the client that the server did not start. Connecting and answering every call with the reason lets the assistant tell the user what to do.
        do { store = try LekonStore.open(origin: clientName) }
        catch let error as NewerSchemaError { refusal = error.localizedDescription }
    }

    private func initializedStore() throws -> LekonStore {
        if let refusal { throw LekonError(refusal) }
        guard let store else { throw LekonError("Initialize the MCP connection before using Lekon.") }
        return store
    }

    func call(_ parameters: CallTool.Parameters) -> CallTool.Result {
        do {
            guard let tool = ToolCatalog.tools.first(where: { $0.name == parameters.name }),
                  let properties = tool.inputSchema.objectValue?["properties"]?.objectValue else {
                throw LekonError("Unknown tool '\(parameters.name)'. Call tools/list to discover Lekon's tools.")
            }
            let arguments = Arguments(values: parameters.arguments ?? [:])
            let unknown = Set(arguments.values.keys).subtracting(properties.keys).sorted()
            guard unknown.isEmpty else {
                throw LekonError("Unexpected argument(s): \(unknown.joined(separator: ", ")). Use only the fields in tools/list; source is always taken from the MCP client identity.")
            }
            let store = try initializedStore()
            carryOver(store)
            switch parameters.name {
            case "capture":
                return try result(store.capture(Capture(title: arguments.requiredString("title"), notes: arguments.string("notes", nullable: true), clientReference: arguments.string("client_ref", nullable: true))))
            case "clarify":
                let status = try arguments.requiredString("status")
                let waitingOn = try arguments.string("waiting_on", nullable: true)
                let due = try arguments.string("due", nullable: true)
                let disposition: Disposition
                switch status {
                case "next_action": disposition = .nextAction
                case "someday": disposition = .someday
                case "waiting_for":
                    guard let waitingOn else { throw LekonError("waiting_for requires waiting_on. Who is this blocked on, and have you asked them?") }
                    disposition = .waitingFor(waitingOn)
                case "scheduled":
                    guard let due else { throw LekonError("scheduled requires due. Supply a date or time; Lekon will resolve it in your timezone.") }
                    disposition = .scheduled(due)
                default: throw LekonError("clarify status must be next_action, waiting_for, scheduled, or someday.")
                }
                return try result(store.clarify(arguments.requiredString("id"), as: Clarification(
                    title: arguments.string("title"), disposition: disposition, notes: arguments.stringPatch("notes"), project: arguments.projectSelection(),
                    tags: arguments.strings("tags", nullable: true) ?? [], due: due,
                    estimateMinutes: arguments.integer("estimate_minutes", nullable: true),
                    duplicates: arguments.boolean("confirm_distinct") == true ? .allow : .refuse
                )))
            case "update":
                var patch = TaskPatch(title: try arguments.string("title"), status: try arguments.taskStatus("status", allowInbox: false))
                patch.notes = try arguments.stringPatch("notes")
                patch.due = try arguments.stringPatch("due")
                patch.waitingOn = try arguments.stringPatch("waiting_on")
                patch.tags = try arguments.patch("tags") { try arguments.strings("tags")! }
                patch.estimateMinutes = try arguments.patch("estimate_minutes") { try arguments.integer("estimate_minutes")! }
                let selection = try arguments.projectSelection()
                if let selection { patch.project = .set(selection) }
                else if arguments.values["project"] == .null { patch.project = .clear }
                return try result(store.update(arguments.requiredString("id"), with: patch))
            case "merge": return try result(store.merge(arguments.requiredString("id"), into: arguments.requiredString("into")))
            case "complete": return try result(store.complete(arguments.requiredString("id")))
            case "commit_today": return try result(store.commitToday(arguments.requiredString("id")))
            case "uncommit_today": return try result(store.uncommitToday(arguments.requiredString("id")))
            case "archive_project": return try result(store.archiveProject(arguments.requiredString("id")))
            case "today": return try result(store.today())
            case "list":
                return try result(store.list(TaskQuery(
                    status: arguments.taskStatus("status"), project: arguments.string("project"),
                    tag: arguments.string("tag"), dueBefore: arguments.string("due_before"),
                    limit: arguments.integer("limit") ?? 100, cursor: arguments.string("cursor")
                )))
            case "show": return try result(store.show(arguments.requiredString("id")))
            case "search": return try result(store.search(arguments.requiredString("query")))
            case "review": return try result(store.review())
            default: throw LekonError("Unknown tool. Call tools/list to discover Lekon's tools.")
            }
        } catch {
            return .init(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    /// Once a local day, before the first call answers (decision 0004, amended). A failure is retried on the next call and never fails this one.
    private func carryOver(_ store: LekonStore) {
        let day = DateResolver(timeZone: .autoupdatingCurrent).day(Date())
        guard carriedOverDay != day, (try? store.carryOverToToday()) != nil else { return }
        carriedOverDay = day
    }

    func readResource(_ uri: String) throws -> ReadResource.Result {
        let store = try initializedStore()
        let text: String
        switch uri {
        case "lekon://projects": text = try json(store.projects())
        case "lekon://contexts": text = try json(store.contexts())
        default: throw MCPError.invalidParams("Unknown resource '\(uri)'. Read lekon://projects or lekon://contexts.")
        }
        return .init(contents: [.text(text, uri: uri, mimeType: "application/json")])
    }

    private func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private func result<T: Encodable>(_ value: T) throws -> CallTool.Result {
        let text = try json(value)
        return .init(content: [.text(text: text, annotations: nil, _meta: nil)], isError: false)
    }
}

private struct Arguments {
    let values: [String: Value]

    func requiredString(_ key: String) throws -> String {
        guard let value = try string(key) else { throw LekonError("\(key) is required and must be a string.") }
        return value
    }

    func string(_ key: String, nullable: Bool = false) throws -> String? {
        guard let value = values[key] else { return nil }
        if nullable && value == .null { return nil }
        guard case .string(let string) = value else { throw LekonError("\(key) must be a string\(nullable ? " or null" : "").") }
        return string
    }

    func integer(_ key: String, nullable: Bool = false) throws -> Int? {
        guard let value = values[key] else { return nil }
        if nullable && value == .null { return nil }
        guard case .int(let number) = value else { throw LekonError("\(key) must be an integer\(nullable ? " or null" : "").") }
        if key == "estimate_minutes" && number <= 0 { throw LekonError("estimate_minutes must be a positive integer.") }
        return number
    }

    func strings(_ key: String, nullable: Bool = false) throws -> [String]? {
        guard let value = values[key] else { return nil }
        if nullable && value == .null { return nil }
        guard case .array(let array) = value else { throw LekonError("\(key) must be an array of strings\(nullable ? " or null" : "").") }
        return try array.map { element in
            guard case .string(let string) = element else { throw LekonError("Every \(key) entry must be a context id or label string. Read lekon://contexts.") }
            return string
        }
    }

    func boolean(_ key: String) throws -> Bool? {
        guard let value = values[key] else { return nil }
        guard case .bool(let flag) = value else { throw LekonError("\(key) must be true or false.") }
        return flag
    }

    func taskStatus(_ key: String, allowInbox: Bool = true) throws -> TaskStatus? {
        guard let raw = try string(key) else { return nil }
        guard let value = TaskStatus(rawValue: raw), allowInbox || value != .inbox else {
            throw LekonError("\(key) must be one of \((allowInbox ? ToolCatalog.allStatuses : ToolCatalog.clarifiedStatuses + ["done", "dropped"]).joined(separator: ", ")).")
        }
        return value
    }

    func projectSelection() throws -> ProjectSelection? {
        let project = try string("project", nullable: true)
        let title = try string("create_project", nullable: true)
        guard project == nil || title == nil else { throw LekonError("Choose project OR create_project, not both. Read lekon://projects to reuse an existing project.") }
        if let project { return .existing(project) }
        if let title { return .create(title) }
        return nil
    }

    func patch<T: Sendable>(_ key: String, parse: () throws -> T) rethrows -> FieldChange<T> {
        guard let value = values[key] else { return .unchanged }
        if value == .null { return .clear }
        return .set(try parse())
    }

    func stringPatch(_ key: String) throws -> FieldChange<String> {
        try patch(key) { try requiredString(key) }
    }
}
