import Foundation
import GRDB
import Testing
@_spi(Sync) @testable import LekonCore

private let zone = TimeZone(identifier: "Asia/Seoul")!
private let stamp = ISO8601DateFormatter().date(from: "2026-10-30T03:00:00Z")!
private func databaseURL() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("lekon-sync-\(UUID().uuidString)/db.sqlite") }
/// Moves one second per reading, so every write gets a new updated_at, as it would in use.
private final class Ticker: @unchecked Sendable {
    private let lock = NSLock()
    private var current = stamp
    func next() -> Date { lock.withLock { current = current.addingTimeInterval(1); return current } }
}
private func fresh(_ url: URL = databaseURL()) throws -> LekonStore { let ticker = Ticker(); return try .open(databaseURL: url, origin: "tests", now: { ticker.next() }, timeZone: zone) }

private let taskGroups: Set<String> = ["title", "notes", "state", "project", "estimate", "meta"]
private func groups(_ table: String, _ row: String, _ names: Set<String>) -> Set<String> { Set(names.map { "\(table)/\(row)/\($0)" }) }

private func clocks(_ store: LekonStore) throws -> [String: String] {
    try store.pool.read { db in
        Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT tbl, row_id, grp, hlc FROM sync_clocks").map { ("\($0["tbl"] as String)/\($0["row_id"] as String)/\($0["grp"] as String)", $0["hlc"] as String) })
    }
}

/// The (table/row/group) clocks a write stamped: new ones and ones whose clock moved. Each must also be dirty.
private func marked<T>(_ store: LekonStore, _ write: () throws -> T) throws -> (T, Set<String>) {
    let before = try clocks(store)
    let value = try write()
    let after = try clocks(store)
    let changed = Set(after.filter { before[$0.key] != $0.value }.keys)
    for key in changed { #expect(after[key]! > (before[key] ?? ""), "\(key) clock moves forward") }
    let clean = try store.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_clocks WHERE dirty != 1")! }
    #expect(clean == 0)
    return (value, changed)
}
private func marks(_ store: LekonStore, _ write: () throws -> Void) throws -> Set<String> { try marked(store, write).1 }

@Test func captureMarksEveryTaskGroupAndAnEditOnlyItsOwn() throws {
    let store = try fresh()
    let (task, created) = try marked(store) { try store.capture(Capture(title: "cake")) }
    #expect(created == groups("tasks", task.id, taskGroups))
    let clarified = try marks(store) { _ = try store.clarify(task.id, as: Clarification(disposition: .nextAction, estimateMinutes: 10)) }
    #expect(clarified == groups("tasks", task.id, ["state", "estimate", "meta"]))
    #expect(try marks(store) { _ = try store.update(task.id, with: TaskPatch(title: "Call the bakery")) } == groups("tasks", task.id, ["title", "meta"]))
    #expect(try marks(store) { _ = try store.update(task.id, with: { var p = TaskPatch(); p.notes = .set("ask about Sunday"); return p }()) } == groups("tasks", task.id, ["notes", "meta"]))
    #expect(try marks(store) { _ = try store.update(task.id, with: TaskPatch(title: "Call the bakery")) }.isEmpty, "an edit that changes nothing marks nothing")
}

@Test func tagsAreDiffedSoOnlyAddedAndRemovedLinksAreMarked() throws {
    let store = try fresh()
    let (home, phone, desk) = (try store.saveContext(label: "home"), try store.saveContext(label: "phone"), try store.saveContext(label: "desk"))
    let task = try store.capture(Capture(title: "Plan the week"))
    let clarified = try marks(store) { _ = try store.clarify(task.id, as: Clarification(disposition: .nextAction, project: .create("Planning"), tags: [home.id, phone.id])) }
    let project = try #require(try store.show(task.id).task.project)
    #expect(clarified == groups("tasks", task.id, ["state", "project", "meta"]).union(groups("projects", project, ["title", "archived"])).union(["task_contexts/\(task.id)|\(home.id)/present", "task_contexts/\(task.id)|\(phone.id)/present"]))
    #expect(try marks(store) { _ = try store.update(task.id, with: TaskPatch(title: "Plan next week")) } == groups("tasks", task.id, ["title", "meta"]), "tags left alone keep their clocks")
    let retagged = try marks(store) { _ = try store.update(task.id, with: { var p = TaskPatch(); p.tags = .set([phone.id, desk.id]); return p }()) }
    #expect(retagged == groups("tasks", task.id, ["meta"]).union(["task_contexts/\(task.id)|\(home.id)/present", "task_contexts/\(task.id)|\(desk.id)/present"]))
    #expect(try store.show(task.id).task.tags == [desk.id, phone.id].sorted())
}

@Test func commitmentsMarkEachTimestampSeparately() throws {
    let store = try fresh()
    let task = try store.clarify(try store.capture(Capture(title: "Book the plumber")).id, as: Clarification(disposition: .nextAction))
    let row = "\(task.id)|2026-10-30"
    #expect(try marks(store) { _ = try store.commitToday(task.id) } == groups("commitments", row, ["committed", "withdrawn", "completed"]))
    #expect(try marks(store) { _ = try store.commitToday(task.id) }.isEmpty)
    #expect(try marks(store) { _ = try store.uncommitToday(task.id) } == groups("commitments", row, ["withdrawn"]))
    #expect(try marks(store) { _ = try store.commitToday(task.id) } == groups("commitments", row, ["withdrawn"]), "recommitting goes through the upsert's update")
    #expect(try marks(store) { _ = try store.complete(task.id) } == groups("tasks", task.id, ["state", "meta"]).union(groups("commitments", row, ["completed"])))
    #expect(try marks(store) { _ = try store.complete(task.id) }.isEmpty)
}

@Test func mergeMarksBothTasksAndTheWithdrawnCommitment() throws {
    let store = try fresh()
    let keep = try store.clarify(try store.capture(Capture(title: "Call the bank")).id, as: Clarification(disposition: .nextAction, duplicates: .allow))
    let duplicate = try store.clarify(try store.capture(Capture(title: "Phone the bank", notes: "about the card")).id, as: Clarification(disposition: .nextAction, duplicates: .allow))
    _ = try store.commitToday(duplicate.id)
    let merged = try marks(store) { _ = try store.merge(duplicate.id, into: keep.id) }
    #expect(merged == groups("tasks", keep.id, ["notes", "meta"]).union(groups("tasks", duplicate.id, ["state", "meta"])).union(groups("commitments", "\(duplicate.id)|2026-10-30", ["withdrawn"])))
}

@Test func projectsAndContextsMarkTheirOwnGroups() throws {
    let store = try fresh()
    let (project, created) = try marked(store) { try store.saveProject(title: "Home") }
    #expect(created == groups("projects", project.id, ["title", "archived"]))
    #expect(try marks(store) { _ = try store.saveProject(id: project.id, title: "House") } == groups("projects", project.id, ["title"]))
    #expect(try marks(store) { try store.archiveProject(project.id) } == groups("projects", project.id, ["archived"]))
    let (context, made) = try marked(store) { try store.saveContext(label: "phone") }
    #expect(made == groups("contexts", context.id, ["label", "archived"]))
    #expect(try marks(store) { _ = try store.saveContext(id: context.id, label: "calls") } == groups("contexts", context.id, ["label"]))
    #expect(try marks(store) { try store.archiveContext(context.id) } == groups("contexts", context.id, ["archived"]))
    // NOCASE columns: a rename that changes only the case is still a change, or devices would keep different spellings.
    #expect(try marks(store) { _ = try store.saveContext(id: context.id, label: "Calls") } == groups("contexts", context.id, ["label"]))
    #expect(try marks(store) { _ = try store.saveProject(id: project.id, title: "HOUSE") } == groups("projects", project.id, ["title"]))
}

@Test func version6StampsCaseOnlyRenamesInAVersion5Database() throws {
    let url = databaseURL()
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var config = Configuration()
    let clock = SyncBookkeeping.clockFunction(now: { stamp })
    config.prepareDatabase { $0.add(function: clock) }
    let old = try DatabaseQueue(path: url.path, configuration: config)
    try LekonStore.migrator().migrate(old, upTo: "v5")
    try old.write { try $0.execute(sql: "INSERT INTO contexts(id,label) VALUES ('c1','phone')") }
    // The v5 triggers as they shipped miss a case-only rename: the label changes and its clock does not.
    func labelClock(_ db: Database) throws -> String? { try String.fetchOne(db, sql: "SELECT hlc FROM sync_clocks WHERE tbl = 'contexts' AND row_id = 'c1' AND grp = 'label'") }
    let before = try old.read(labelClock)
    try old.write { try $0.execute(sql: "UPDATE contexts SET label = 'Phone' WHERE id = 'c1'") }
    #expect(try old.read(labelClock) == before)
    try old.close()
    let store = try fresh(url)
    #expect(try store.pool.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name = 'sync_tombstones')") } == true)
    #expect(try marks(store) { _ = try store.saveContext(id: "c1", label: "PHONE") } == groups("contexts", "c1", ["label"]))
}

@Test func proposalsMarkNothingUntilAcceptedAndAcceptMarksTheFiling() throws {
    let store = try fresh()
    let task = try store.capture(Capture(title: "bakery"))
    let (proposal, saved) = try marked(store) { try store.saveProposal(taskId: task.id, body: .clarify(ProposedClarification(title: "Call the bakery", disposition: .nextAction(today: true), contexts: [.create(label: "phone")])), agent: .claudeCode, model: "haiku") }
    #expect(saved.isEmpty, "proposals are per device and never sync")
    let accepted = try marks(store) { _ = try store.accept(proposalId: proposal.id) }
    let context = try #require(try store.contexts().first)
    #expect(accepted == groups("tasks", task.id, ["title", "state", "meta"]).union(groups("contexts", context.id, ["label", "archived"])).union(["task_contexts/\(task.id)|\(context.id)/present"]).union(groups("commitments", "\(task.id)|2026-10-30", ["committed", "withdrawn", "completed"])))
    let other = try store.capture(Capture(title: "dentist"))
    let question = try store.saveProposal(taskId: other.id, body: .question("Which dentist?"), agent: .codex, model: "m")
    #expect(try marks(store) { try store.dismiss(proposalId: question.id) }.isEmpty)
}

@Test func quickCommandsAndTheirUndoMarkExactlyWhatTheyChange() throws {
    let store = try fresh()
    let plumber = try store.clarify(try store.capture(Capture(title: "Book the plumber")).id, as: Clarification(disposition: .nextAction))
    _ = try store.commitToday(plumber.id)
    // An older commitment the plan never touches, which Undo must leave alone.
    try store.pool.write { try $0.execute(sql: "INSERT INTO commitments(task_id,local_day,time_zone,committed_at) VALUES (?,?,?,?)", arguments: [plumber.id, "2026-10-29", zone.identifier, stamp.timeIntervalSince1970 - 86400]) }
    let bank = try store.clarify(try store.capture(Capture(title: "Call the bank")).id, as: Clarification(disposition: .nextAction))
    let (receipt, applied) = try marked(store) {
        try store.apply(CommandPlan(steps: [
            .complete(id: plumber.id),
            .editTask(id: bank.id, CommandEdit(title: "Call the bank about the card")),
            .createTask(CommandNewTask(title: "Renew passport", bucket: .nextAction, project: .create("Travel"), today: true)),
        ]), reference: "ref-1", text: "done plumber; bank about card; renew passport")
    }
    let created = try #require(receipt.undo.createdTasks.first), project = try #require(receipt.undo.createdProjects.first)
    #expect(applied == groups("tasks", plumber.id, ["state", "meta"]).union(groups("commitments", "\(plumber.id)|2026-10-30", ["completed"]))
        .union(groups("tasks", bank.id, ["title", "meta"]))
        .union(groups("tasks", created, taskGroups)).union(groups("projects", project, ["title", "archived"])).union(groups("commitments", "\(created)|2026-10-30", ["committed", "withdrawn", "completed"])))
    let undone = try marks(store) { try store.undo(receipt.undo) }
    #expect(undone == groups("tasks", plumber.id, ["state", "meta"]).union(groups("commitments", "\(plumber.id)|2026-10-30", ["completed"]))
        .union(groups("tasks", bank.id, ["title", "meta"]))
        .union(groups("tasks", created, ["deleted"])).union(groups("projects", project, ["deleted"])).union(groups("commitments", "\(created)|2026-10-30", ["deleted"])))
    #expect(try store.show(plumber.id).commitments.count == 2)
}

@Test func undoOfACreatedTaskMarksItsTagLinksAsRemoved() throws {
    let store = try fresh()
    let phone = try store.saveContext(label: "phone")
    let receipt = try store.apply(CommandPlan(steps: [.createTask(CommandNewTask(title: "Call mom", bucket: .nextAction, contexts: [phone.id]))]))
    let created = try #require(receipt.undo.createdTasks.first)
    #expect(try marks(store) { try store.undo(receipt.undo) } == groups("tasks", created, ["deleted"]).union(["task_contexts/\(created)|\(phone.id)/present"]))
}

@Test func writesWhileApplyingMarkNothing() throws {
    let store = try fresh()
    let task = try store.capture(Capture(title: "from another device"))
    let project = try store.saveProject(title: "Remote")
    let stamped = try marks(store) {
        try store.pool.write { db in
            try db.execute(sql: "UPDATE sync_state SET applying = 1")
            try db.execute(sql: "UPDATE tasks SET title = 'renamed remotely', project = ? WHERE id = ?", arguments: [project.id, task.id])
            try db.execute(sql: "INSERT INTO contexts(id,label) VALUES ('c1','remote')")
            try db.execute(sql: "INSERT INTO task_contexts VALUES (?, 'c1')", arguments: [task.id])
            try db.execute(sql: "INSERT INTO commitments(task_id,local_day,time_zone,committed_at) VALUES (?,'2026-10-30','Asia/Seoul',0)", arguments: [task.id])
            try db.execute(sql: "DELETE FROM commitments")
            try db.execute(sql: "DELETE FROM task_contexts")
            try db.execute(sql: "UPDATE projects SET archived = 1")
            try db.execute(sql: "UPDATE sync_state SET applying = 0")
        }
    }
    #expect(stamped.isEmpty)
    #expect(try marks(store) { _ = try store.clarify(task.id, as: Clarification(disposition: .someday)) } == groups("tasks", task.id, ["state", "project", "meta"]), "tracking resumes once applying is cleared")
}

@Test func aConnectionWithoutTheClockFunctionFailsLoudly() throws {
    let url = databaseURL()
    let store = try fresh(url)
    let task = try store.capture(Capture(title: "kept"))
    let home = try store.saveProject(title: "Home")
    let raw = try DatabaseQueue(path: url.path)
    for sql in ["UPDATE tasks SET title = 'unclocked' WHERE id = '\(task.id)'", "INSERT INTO projects(id,title) VALUES ('p','unclocked')", "DELETE FROM projects WHERE id = '\(home.id)'"] {
        let error = #expect(throws: DatabaseError.self) { try raw.write { try $0.execute(sql: sql) } }
        #expect(error?.message?.contains("lekon_hlc") == true)
    }
    #expect(try store.show(task.id).task.title == "kept")
    #expect(try store.projects() == [home])
}

@Test func aMissingSyncStateRowStopsWritesInsteadOfSkippingTheClock() throws {
    let store = try fresh()
    try store.pool.write { try $0.execute(sql: "DELETE FROM sync_state") }
    #expect(throws: DatabaseError.self) { try store.capture(Capture(title: "unclocked")) }
    #expect(try store.tasks(with: TaskStatus.allCases).isEmpty)
}

@Test func clocksAreFixedWidthMonotonicAndCarryTheDevice() throws {
    let device = "0f8e6d1c-2b3a-4c5d-8e9f-a0b1c2d3e4f5"
    let first = try HLC.next(after: nil, device: device, now: stamp)
    #expect(first == "1793329200000-0000-\(device)")
    let second = try HLC.next(after: first, device: device, now: stamp)
    #expect(second == "1793329200000-0001-\(device)")
    #expect(try HLC.next(after: second, device: device, now: stamp.addingTimeInterval(-60)) == "1793329200000-0002-\(device)", "a clock set back never goes backwards")
    #expect(try HLC.next(after: "1793329200000-ffff-\(device)", device: device, now: stamp) == "1793329200001-0000-\(device)")
    #expect(try HLC.next(after: second, device: device, now: stamp.addingTimeInterval(1)) == "1793329201000-0000-\(device)")
    // An unreadable previous clock is refused, never replaced by the wall clock, which could go backwards.
    for bad in ["garbage", "1793329200000-000A-\(device)", "1793329200000-+00a-\(device)", "+793329200000-0000-\(device)", "1793329200000-0000-"] {
        #expect(HLC.parse(bad) == nil, "\(bad)")
        #expect(throws: LekonError.self) { try HLC.next(after: bad, device: device, now: stamp) }
    }
    let store = try fresh()
    _ = try store.capture(Capture(title: "one"))
    let state = try store.pool.read { try Row.fetchOne($0, sql: "SELECT * FROM sync_state")! }
    let deviceID: String = state["device_id"]
    #expect(UUID(uuidString: deviceID) != nil && deviceID == deviceID.lowercased())
    #expect(state["account_id"] as String? == nil && state["cursor"] as Int == 0 && state["applying"] as Int == 0)
    #expect((state["last_hlc"] as String).hasSuffix("-\(deviceID)"))
}

@Test func aVersion4DatabaseMigratesWithItsDataIntact() throws {
    let url = databaseURL()
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let old = try DatabaseQueue(path: url.path)
    try LekonStore.migrator().migrate(old, upTo: "v4")
    try old.write { db in
        try db.execute(sql: """
            INSERT INTO projects VALUES ('p1','Home',0),('p2','Old',1);
            INSERT INTO contexts VALUES ('c1','phone',0),('c2','errands',1);
            INSERT INTO tasks(id,title,notes,status,project,due_day,due_timezone,source,created_at,updated_at) VALUES ('t1','Fix the sink','washer','scheduled','p1','2026-11-02','Asia/Seoul','mac_app',1,2);
            INSERT INTO tasks(id,title,status,source,created_at,updated_at,merged_into) VALUES ('t2','Fix sink','dropped','mcp:claude',1,3,'t1');
            INSERT INTO task_contexts VALUES ('t1','c1'),('t1','c2');
            INSERT INTO commitments VALUES ('t1','2026-10-29','Asia/Seoul',5,NULL,6);
            INSERT INTO capture_requests VALUES ('mcp:claude','r1','Fix sink',NULL,'t2');
            INSERT INTO proposals VALUES ('x','t1',2,'{}','codex','m','dismissed',7);
            """)
    }
    func dump(_ db: Database) throws -> [String] {
        try ["projects", "contexts", "tasks", "task_contexts", "commitments", "capture_requests", "proposals"].flatMap { table in
            try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY 1, 2").map { "\(table) \($0)" }
        }
    }
    let before = try old.read(dump)
    try old.close()
    let store = try fresh(url)
    #expect(try store.pool.read(dump) == before)
    #expect(try store.pool.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier") } == ["v1", "v2", "v3", "v4", "v5", "v6", "v7"])
    #expect(try clocks(store).isEmpty, "first sign-in marks existing rows, not the migration")
    #expect(try store.pool.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check") }.isEmpty)
    #expect(try store.show("t1").task.tags == ["c1", "c2"])
    // Active labels stay unique; an archived duplicate, as sync may apply one, is allowed.
    #expect(throws: DatabaseError.self) { try store.pool.write { try $0.execute(sql: "INSERT INTO contexts(id,label) VALUES ('c3','PHONE')") } }
    try store.pool.write { try $0.execute(sql: "INSERT INTO contexts(id,label,archived) VALUES ('c3','Phone',1)") }
    #expect(try marks(store) { _ = try store.update("t1", with: TaskPatch(title: "Fix the kitchen sink")) } == groups("tasks", "t1", ["title", "meta"]))
}

@Test func savingAContextStillRefusesALabelAnArchivedContextHolds() throws {
    let store = try fresh()
    let errands = try store.saveContext(label: "errands")
    try store.archiveContext(errands.id)
    #expect(throws: LekonError.self) { try store.saveContext(label: "Errands") }
    let phone = try store.saveContext(label: "phone")
    #expect(throws: LekonError.self) { try store.saveContext(id: phone.id, label: "errands") }
    #expect(try store.saveContext(id: phone.id, label: "Phone").label == "Phone")
}

@Test func aBuildThatStopsAtVersion4RefusesTheSyncSchema() throws {
    let url = databaseURL()
    let store = try fresh(url)
    _ = try store.capture(Capture(title: "kept"))
    let olderBuild = Set(LekonStore.migrator().migrations.filter { $0 <= "v4" })
    let error = #expect(throws: NewerSchemaError.self) { try store.pool.read { try LekonStore.refuseNewerSchema($0, known: olderBuild) } }
    #expect(error?.unknownMigrations == ["v5", "v6", "v7"])
}

@Test func carryOverMarksOnlyTheCommitmentsItCreates() throws {
    let url = databaseURL()
    let monday = try LekonStore.open(databaseURL: url, origin: "tests", now: { ISO8601DateFormatter().date(from: "2026-11-02T01:00:00Z")! }, timeZone: zone)
    let open = try monday.clarify(try monday.capture(Capture(title: "open")).id, as: Clarification(disposition: .nextAction))
    let removed = try monday.clarify(try monday.capture(Capture(title: "removed today")).id, as: Clarification(disposition: .nextAction))
    let finished = try monday.clarify(try monday.capture(Capture(title: "finished")).id, as: Clarification(disposition: .nextAction))
    for task in [open, removed, finished] { _ = try monday.commitToday(task.id) }
    _ = try monday.complete(finished.id)
    let tuesday = try LekonStore.open(databaseURL: url, origin: "tests", now: { ISO8601DateFormatter().date(from: "2026-11-03T01:00:00Z")! }, timeZone: zone)
    // The user takes one task off today before the carry runs, so its row today exists and must keep its clocks.
    _ = try tuesday.commitToday(removed.id); _ = try tuesday.uncommitToday(removed.id)
    let (carried, changed) = try marked(tuesday) { try tuesday.carryOverToToday() }
    #expect(carried.map(\.id) == [open.id])
    // One new commitment row, every group stamped; no task, Monday commitment or withdrawn row is touched.
    #expect(changed == groups("commitments", "\(open.id)|2026-11-03", ["committed", "withdrawn", "completed"]))
    #expect(try marks(tuesday) { _ = try tuesday.carryOverToToday() }.isEmpty, "a second run changes nothing")
}

@Test func version7DatesTheTombstoneColumnsAVersion6DatabaseKept() throws {
    let url = databaseURL()
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let old = try DatabaseQueue(path: url.path)
    try LekonStore.migrator().migrate(old, upTo: "v6")
    try old.write { try $0.execute(sql: "INSERT INTO sync_tombstones(tbl,row_id,body) VALUES ('projects','p1','{\"title\":\"Garden\",\"archived\":false}')") }
    try old.close()
    let before = Date().timeIntervalSince1970
    let store = try fresh(url)
    let storedAt = try store.pool.read { try Double.fetchOne($0, sql: "SELECT stored_at FROM sync_tombstones WHERE row_id = 'p1'") }
    // Kept before v7, so its purge horizon counts from the migration.
    #expect(try #require(storedAt) >= before - 1 && storedAt! <= Date().timeIntervalSince1970 + 1)
}
