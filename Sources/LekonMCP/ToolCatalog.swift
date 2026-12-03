import MCP

enum ToolCatalog {
    static func string(_ description: String, nullable: Bool = false) -> Value {
        .object(["type": nullable ? .array(["string", "null"]) : "string", "description": .string(description)])
    }

    static func status(_ values: [String]) -> Value {
        .object(["type": "string", "enum": .array(values.map(Value.string))])
    }

    static let id = string("Task id returned by capture, list, search, or show.")
    static let date = string("Lekon resolves this in the user's timezone: ISO date, RFC3339 instant, today, tomorrow, or next fri, optionally with a time such as tomorrow 9am. Do not calculate a date yourself.", nullable: true)
    static let contexts: Value = .object([
        "type": ["array", "null"], "items": ["type": "string"],
        "description": "Context ids or labels from lekon://contexts. Null clears all tags on update.",
    ])
    static let estimate: Value = .object([
        "type": ["integer", "null"], "minimum": 1,
        "description": "Positive estimate in minutes; null clears it on update.",
    ])
    static let clarifiedStatuses = ["next_action", "waiting_for", "scheduled", "someday"]
    static let allStatuses = ["inbox", "next_action", "waiting_for", "scheduled", "someday", "done", "dropped"]

    static func schema(_ properties: [String: Value] = [:], required: [String] = []) -> Value {
        .object([
            "type": "object", "properties": .object(properties),
            "required": .array(required.map(Value.string)), "additionalProperties": false,
        ])
    }

    static func tool(_ name: String, _ description: String, _ properties: [String: Value] = [:], required: [String] = [], readOnly: Bool = false, destructive: Bool? = nil) -> Tool {
        Tool(name: name, description: description, inputSchema: schema(properties, required: required),
             annotations: .init(readOnlyHint: readOnly, destructiveHint: destructive, openWorldHint: false))
    }

    static let clarificationFields: [String: Value] = [
        "id": id,
        "title": string("A concrete action title, if the captured title needs clarification."),
        "notes": string("Task notes. Omit to preserve; null clears.", nullable: true),
        "status": status(clarifiedStatuses),
        "project": string("Existing active project id or title from lekon://projects. Cannot be combined with create_project.", nullable: true),
        "create_project": string("Create a project with this title and assign the task atomically. Use when the outcome needs several actions; cannot be combined with project.", nullable: true),
        "tags": contexts,
        "due": date,
        "waiting_on": string("Who you have already asked and are now waiting for. Required for waiting_for.", nullable: true),
        "estimate_minutes": estimate,
    ]

    static var clarifyFields: [String: Value] {
        var fields = clarificationFields
        fields["confirm_distinct"] = .object(["type": "boolean", "description": "true only after the user said this is different work from the duplicate candidates clarify returned."])
        return fields
    }

    static var updateFields: [String: Value] {
        var fields = clarificationFields
        fields["status"] = status(clarifiedStatuses + ["done", "dropped"])
        return fields
    }

    static let tools: [Tool] = [
        tool("capture", "Capture freely: anything the user mentions can go into inbox without deciding what it means. Always creates an inbox item; use clarify later to choose a bucket. client_ref makes a retry idempotent for this MCP client; reuse it only with the original title and notes. Provenance comes from the connected client identity, never an argument.", [
            "title": string("The scrap or thought to capture."),
            "notes": string("Optional supporting detail.", nullable: true),
            "client_ref": string("Optional stable idempotency key for this capture, scoped to the connected client.", nullable: true),
        ], required: ["title"]),
        tool("clarify", "Turn one inbox scrap into a concrete action in one decision. next_action means executable work; scheduled requires a real due date; waiting_for requires waiting_on and comes AFTER asking someone. Someday is a judgment about the user's life: ask the user before choosing it. Read the projects and contexts resources. create_project creates and assigns a project atomically. Does not commit to today. If an active task has a similar title, Lekon changes nothing and returns the candidates: show them to the user and ask whether this is the same work. Same work: call merge. Different work: repeat clarify with confirm_distinct: true. Never set confirm_distinct without asking.", clarifyFields, required: ["id", "status"]),
        tool("update", "Edit a task that has already been clarified. Omitted fields stay unchanged; explicit null clears nullable fields (notes, project, tags, due, waiting_on, estimate_minutes). Scheduled still requires due; waiting_for still requires waiting_on. Never decide to drop or delete the user's work: propose dropping and let the user decide before setting status to dropped. Use complete for finishing and commit_today for an explicit intention today.", updateFields, required: ["id"]),
        tool("merge", "Fold a duplicate into the task the user keeps, ONLY after the user confirmed in this conversation that both are the same work; never merge on your own judgment. The kept task's notes gain the duplicate's title and notes, so nothing is lost. The duplicate becomes dropped with merged_into set to the kept task. This is not a completion: nothing counts as done and today's completion counts do not change. Both tasks must be active. Returns {task, merged}.", [
            "id": string("The duplicate to fold away."),
            "into": string("The task to keep."),
        ], required: ["id", "into"]),
        tool("complete", "Mark a task done after the user says it is finished. Repeating completion is safe. Preserves its commitment history and updates today's completion counts.", ["id": id], required: ["id"]),
        tool("commit_today", "Commit a next_action task to today ONLY when the user explicitly said in this conversation they will do it today. Never infer this intention from urgency or a due date. The task's status does not change and history is preserved. If it is still unfinished when the day ends, Lekon carries it over to the next day's Today on its own; uncommit_today takes it off.", ["id": id], required: ["id"]),
        tool("uncommit_today", "Withdraw today's intention for this task without changing its status or deleting commitment history.", ["id": id], required: ["id"]),
        tool("archive_project", "Remove a project from Lekon, ONLY after the user asked in this conversation to delete, remove, or archive that specific project; never archive on your own judgment, for example because review lists it as stalled. This is the same Archive the Lekon app's Projects page offers, and Lekon has no other way to delete a project. The project disappears from lekon://projects, project pickers, list filters, and review. Its tasks are NOT deleted or moved: they keep their status and still name the archived project, and no task can be newly assigned to it. Takes the exact project id from lekon://projects, never a title. Repeating it is safe. Returns the archived project.", [
            "id": string("Exact project id from lekon://projects. Titles are not accepted."),
        ], required: ["id"], destructive: true),
        tool("today", "Answer what to do now with the server's three disjoint bands: must (due today or overdue), committed (today's explicit intentions, including finished work), and available next actions. Includes total and done commitment counts, including committed must work. Today uses the user's local timezone; never assemble it from list calls.", readOnly: true),
        tool("list", "Browse task lists. Defaults to all active buckets, including inbox. Results are items plus next_cursor: keep fetching with identical filters until next_cursor is absent to see the full backlog. The cursor bounds the traversal so new captures do not shift pages. Use show for commitment history.", [
            "status": status(allStatuses),
            "project": string("Filter by active project id or title."),
            "tag": string("Filter by context id or label from lekon://contexts."),
            "due_before": string("Exclusive due boundary, resolved server-side using the same date grammar as due. A timed boundary compares instants; a date-only boundary starts at local midnight."),
            "limit": .object(["type": "integer", "minimum": 1, "maximum": 500, "default": 100]),
            "cursor": string("Opaque next_cursor from the previous page; preserve the same filters."),
        ], readOnly: true),
        tool("show", "Read every field of one task and its full per-day commitment history. Use list or search first if its id is unknown.", ["id": id], required: ["id"], readOnly: true),
        tool("search", "Find tasks by literal case-insensitive text in titles or notes, across all statuses. Returns every match without silent truncation; this does not modify the tasks.", ["query": string("Nonempty literal search text.")], required: ["query"], readOnly: true),
        tool("review", "Guide a weekly review using one complete payload: active projects with no next action, waiting_for items older than 14 days, someday items unchanged for 30 days, and seven-day commitment completion and repeated-commitment statistics. Stale someday means unchanged, not proof that the user has not reviewed it. Surface choices to the user; never drop, defer, or commit work automatically.", readOnly: true),
    ]
}
