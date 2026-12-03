import Foundation
import GRDB
import Testing
@_spi(Sync) @testable import LekonCore
@testable import LekonSync

private func settle(_ server: FakeServer, _ devices: [Device]) throws {
    for _ in 0..<6 { for device in devices { try device.sync(with: server) } }
    for device in devices {
        #expect(try device.sync.pendingChanges().isEmpty, "\(device.name) has nothing left to push")
        let problems = try device.violations()
        #expect(problems.isEmpty, "\(device.name): \(problems)")
    }
}

private func clarify(_ store: LekonStore, _ title: String, project: ProjectSelection? = nil, tags: [String] = []) throws -> LekonTask {
    try store.clarify(try store.capture(Capture(title: title)).id, as: Clarification(disposition: .nextAction, project: project, tags: tags, duplicates: .allow))
}

@Test func theWireSchemaMatchesTheTriggers() {
    #expect(SyncTable.all.map(\.name).sorted() == SyncBookkeeping.tables.map(\.name).sorted())
    for local in SyncBookkeeping.tables {
        let wire = SyncTable.named(local.name)!
        #expect(wire.groupNames == local.groups.map(\.name) + (wire.hasTombstone ? [local.deleteGroup] : []), "\(local.name) groups")
        guard wire.hasTombstone else { #expect(local.deleteGroup == "present"); continue }
        for group in local.groups { #expect(wire.group(group.name)!.columns.map(\.local) == group.columns, "\(local.name).\(group.name)") }
    }
}

@Test func aPulledStoreMatchesAndMarksNothing() throws {
    let server = FakeServer(), mac = try Device("mac", on: server), air = try Device("air", on: server)
    let phone = try mac.store.saveContext(label: "phone")
    let task = try clarify(mac.store, "Call the bank", project: .create("Money"), tags: [phone.id])
    _ = try mac.store.commitToday(task.id)
    try mac.sync(with: server)
    #expect(try mac.sync.pendingChanges().isEmpty)
    let applied = try air.sync(with: server)
    #expect(applied.changed > 0 && applied.cursor == server.seq)
    #expect(try air.dump() == mac.dump())
    #expect(try air.sync.pendingChanges().isEmpty, "applying a pull marks nothing")
    #expect(try air.violations().isEmpty)
    // A write after the pull orders after every clock it pulled, even with a wall clock behind the other Mac's.
    let pulled = try air.sync.records().flatMap(\.row.clocks.values).max()!
    _ = try air.store.update(task.id, with: TaskPatch(title: "Call the bank today"))
    let stamped = try air.sync.records().first { $0.key == SyncKey("tasks", task.id) }!.row.clocks["title"]!
    #expect(stamped > pulled)
}

@Test func offlineEditsToDifferentGroupsBothSurvive() throws {
    let server = FakeServer(), mac = try Device("mac", on: server), air = try Device("air", skew: 30, on: server)
    let task = try clarify(mac.store, "Book the plumber")
    try settle(server, [mac, air])
    _ = try mac.store.update(task.id, with: TaskPatch(title: "Book the plumber for Monday"))
    _ = try air.store.complete(task.id)
    _ = try air.store.update(task.id, with: { var patch = TaskPatch(); patch.notes = .set("ask for a quote"); return patch }())
    try settle(server, [mac, air])
    let merged = try mac.store.show(task.id).task
    #expect(merged.title == "Book the plumber for Monday" && merged.status == .done && merged.notes == "ask for a quote")
    #expect(try mac.dump() == air.dump())
}

@Test func twoContextsWithOneLabelKeepTheSmallerIdAndItsTags() throws {
    let server = FakeServer(), mac = try Device("mac", on: server), air = try Device("air", on: server)
    let first = try mac.store.saveContext(label: "phone"), second = try air.store.saveContext(label: "Phone")
    let task = try clarify(air.store, "Call mum", tags: [second.id])
    try settle(server, [mac, air])
    let keep = min(first.id, second.id)
    for device in [mac, air] {
        #expect(try device.store.contexts().map(\.id) == [keep])
        #expect(try device.store.show(task.id).task.tags == [keep])
    }
    #expect(try mac.dump() == air.dump())
}

/// A project made by quick capture on one Mac, used on another, then undone on the first before it saw that use.
private func undoneProjectInUse() throws -> (server: FakeServer, mac: Device, air: Device, project: String, task: String) {
    let server = FakeServer(), mac = try Device("mac", on: server), air = try Device("air", on: server)
    let receipt = try mac.store.apply(CommandPlan(steps: [.createProject(title: "Garden")]))
    try settle(server, [mac, air])
    let project = try #require(try air.store.projects().first?.id)
    let task = try clarify(air.store, "Buy seeds", project: .existing(project))
    try air.sync(with: server)
    try mac.store.undo(receipt.undo)
    #expect(try mac.store.projects().isEmpty)
    return (server, mac, air, project, task.id)
}

@Test func aProjectUndoneWhileAnotherMacUsedItComesBackArchived() throws {
    let (server, mac, air, project, task) = try undoneProjectInUse()
    try settle(server, [mac, air])
    for device in [mac, air] {
        #expect(try device.store.show(task).task.project == project, "\(device.name) keeps the task in its project")
        #expect(try device.store.projects().isEmpty, "\(device.name) shows the project archived")
        #expect(try device.sync.records().first { $0.key == SyncKey("projects", project) }?.row.isLive == true)
    }
    #expect(try mac.dump() == air.dump())
}

@Test func aLapsedAccountStillAppliesAPullAndKeepsTheTask() throws {
    let (server, mac, air, project, task) = try undoneProjectInUse()
    mac.entitled = false
    try mac.sync(with: server)
    let kept = try mac.store.show(task).task
    #expect(kept.project == nil)
    #expect(kept.title == "Buy seeds" && kept.notes == SyncApply.projectRemovedNote)
    #expect(try mac.violations().isEmpty)
    #expect(try mac.sync.records().first { $0.key == SyncKey("projects", project) }?.dirty == ["deleted"], "the tombstone still waits to be pushed")
    // Entitled again: the Mac's edits push and every device agrees.
    mac.entitled = true
    try settle(server, [mac, air])
    #expect(try air.store.show(task).task.project == nil)
    #expect(try mac.dump() == air.dump())
}

@Test func aClockSkewRefusalStopsTheApplyUntilThePushGoesThrough() throws {
    let (server, mac, air, project, task) = try undoneProjectInUse()
    mac.skewed = true
    #expect(throws: SyncApplyError.pushFirst(SyncKey("projects", project))) { try mac.sync(with: server) }
    #expect(try mac.sync.pullCursor() > (try mac.store.syncRead { try Int64.fetchOne($0, sql: "SELECT cursor FROM sync_state")! }), "the pulled pages stay staged")
    #expect(throws: LekonError.self) { try mac.store.show(task) }
    mac.skewed = false
    try settle(server, [mac, air])
    #expect(try mac.store.show(task).task.project == project)
    #expect(try mac.dump() == air.dump())
}

@Test func aTaskUndoneOnOneMacTakesTheOtherMacsTagsAndCommitmentsWithIt() throws {
    let server = FakeServer(), mac = try Device("mac", on: server), air = try Device("air", on: server)
    let phone = try air.store.saveContext(label: "phone")
    let receipt = try mac.store.apply(CommandPlan(steps: [.createTask(CommandNewTask(title: "Renew passport", bucket: .nextAction))]))
    try settle(server, [mac, air])
    let task = try #require(receipt.undo.createdTasks.first)
    _ = try air.store.commitToday(task)
    _ = try air.store.update(task, with: { var patch = TaskPatch(); patch.tags = .set([phone.id]); return patch }())
    // The Undo comes after Air's edits. (An edit newer than the tombstone would bring the task back instead: merge.json pins that.)
    mac.clock.advance(3600)
    try mac.store.undo(receipt.undo)
    try settle(server, [mac, air])
    for device in [mac, air] {
        #expect(throws: LekonError.self) { try device.store.show(task) }
        #expect(try device.store.syncRead { try Int.fetchOne($0, sql: "SELECT (SELECT COUNT(*) FROM commitments) + (SELECT COUNT(*) FROM task_contexts)")! } == 0)
    }
    #expect(try mac.dump() == air.dump())
}

@Test func undoRefusesAfterAnotherMacEditedTheTask() throws {
    let server = FakeServer(), mac = try Device("mac", on: server), air = try Device("air", on: server)
    let task = try clarify(mac.store, "Pay rent")
    try settle(server, [mac, air])
    let receipt = try mac.store.apply(CommandPlan(steps: [.editTask(id: task.id, CommandEdit(title: "Pay rent by Friday"))]))
    try settle(server, [mac, air])
    _ = try air.store.update(task.id, with: { var patch = TaskPatch(); patch.notes = .set("transfer from savings"); return patch }())
    try settle(server, [mac, air])
    #expect(throws: LekonError.self) { try mac.store.undo(receipt.undo) }
}

@Test func undoOnOneMacSyncsToTheOther() throws {
    let server = FakeServer(), mac = try Device("mac", on: server), air = try Device("air", on: server)
    let task = try clarify(mac.store, "Pay rent")
    try settle(server, [mac, air])
    let receipt = try mac.store.apply(CommandPlan(steps: [.editTask(id: task.id, CommandEdit(title: "Pay rent by Friday")), .complete(id: task.id)]))
    try settle(server, [mac, air])
    #expect(try air.store.show(task.id).task.status == .done)
    try mac.store.undo(receipt.undo)
    try settle(server, [mac, air])
    let restored = try air.store.show(task.id).task
    #expect(restored.title == "Pay rent" && restored.status == .nextAction)
    #expect(try mac.dump() == air.dump())
}

@Test func aDedupedLabelNeverSplitsAcrossPushCalls() throws {
    let server = FakeServer(), mac = try Device("mac", on: server), air = try Device("air", on: server)
    let theirs = try air.store.saveContext(label: "desk")
    try air.sync(with: server)
    // Mac's own "Desk" has the smallest id, so the dedupe keeps it and archives Air's, and it sorts before the archive in a push.
    let mine = "00000000-0000-4000-8000-000000000000"
    try mac.store.syncWrite { try $0.execute(sql: "INSERT INTO contexts(id,label) VALUES (?, 'Desk')", arguments: [mine]) }
    try mac.sync(with: server, pushPage: 1)
    #expect(mac.lastPush == .refusedConflict, "Mac had not seen Air's context yet")
    #expect(try mac.sync.pendingChanges(limit: 1).map(\.id) == [theirs.id], "the archive goes first, on its own: it can never make a duplicate")
    try mac.sync(with: server, pushPage: 1)
    #expect(mac.lastPush == .accepted)
    try settle(server, [mac, air])
    #expect(try air.store.contexts().map(\.id) == [mine])
}

@Test func twoMacsCarryOverTheSameDayAndKeepOneCommitmentEach() throws {
    let server = FakeServer(), mac = try Device("mac", on: server), air = try Device("air", skew: 20, on: server)
    let tasks = try ["Write the report", "Call the bank"].map { try clarify(mac.store, $0) }
    for task in tasks { _ = try mac.store.commitToday(task.id) }
    try settle(server, [mac, air])
    server.world.advance(24 * 3600)
    let carried = try (mac.store.carryOverToToday(), air.store.carryOverToToday())
    #expect(Set(carried.0.map(\.id)) == Set(tasks.map(\.id)) && Set(carried.1.map(\.id)) == Set(tasks.map(\.id)), "each Mac carried both tasks on its own")
    try settle(server, [mac, air])
    for device in [mac, air] {
        let days = try device.store.syncRead { try Row.fetchAll($0, sql: "SELECT task_id, local_day FROM commitments ORDER BY local_day, task_id").map { "\($0["task_id"] as String) \($0["local_day"] as String)" } }
        #expect(days.count == 4, "\(device.name): one commitment per task per day: \(days)")
        #expect(try device.store.today().committed.count == 2)
        #expect(try device.store.carryOverToToday().isEmpty, "\(device.name): nothing left to carry")
    }
    #expect(try mac.dump() == air.dump())
}

/// The reviewer's sequence: Air removes the project through a pulled tombstone, then pulls the task that uses it before Phone pushes its revival.
@Test func aTaskPulledAfterItsProjectsTombstoneKeepsTheProject() throws {
    let server = FakeServer(), mac = try Device("mac", on: server), air = try Device("air", on: server), phone = try Device("phone", on: server)
    let receipt = try mac.store.apply(CommandPlan(steps: [.createProject(title: "Garden")]))
    try settle(server, [mac, air, phone])
    let project = try #require(try phone.store.projects().first?.id)
    let task = try clarify(phone.store, "Buy seeds", project: .existing(project))
    try mac.store.undo(receipt.undo)
    try mac.sync(with: server)
    try air.sync(with: server)
    #expect(try air.store.projects().isEmpty && air.store.syncRead { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM projects")! } == 0, "Air removed the project")
    try phone.sync(with: server)
    #expect(try phone.sync.pendingChanges().contains { $0.key == SyncKey("projects", project) }, "Phone brought the project back but has not pushed that yet")
    try air.sync(with: server)
    let onAir = try air.store.show(task.id).task
    #expect(onAir.project == project && onAir.notes == nil, "Air brought the project back from the columns it kept")
    try settle(server, [mac, air, phone])
    for device in [mac, air, phone] {
        let kept = try device.store.show(task.id).task
        #expect(kept.project == project && kept.notes == nil, "\(device.name)")
    }
    #expect(try mac.dump() == air.dump() && air.dump() == phone.dump())
}

@Test func aMalformedPulledRowIsRefusedBeforeItIsStaged() throws {
    let device = try Device("mac", on: FakeServer())
    let kept = try device.store.saveProject(title: "Keep")
    let clock = "1793329200000-0000-aaaaaaaa-0000-4000-8000-00000000000a"
    let crafted = SyncRow(table: "projects WHERE 1 = 1; --", id: kept.id, clocks: ["deleted": clock])
    let unsplit = SyncRow(table: "task_contexts", id: "11111111-1111-4111-8111-111111111111", fields: ["present": .bool(true)], clocks: ["present": clock])
    let huge = SyncRow(table: "tasks", id: "11111111-1111-4111-8111-111111111111", fields: ["estimate_minutes": .number(1e300)], clocks: ["estimate": clock])
    let fine = SyncRow(table: "projects", id: "22222222-2222-4222-8222-222222222222", fields: ["title": .text("Fine"), "archived": .bool(false)], clocks: ["title": clock, "archived": clock])
    for bad in [crafted, unsplit, huge] {
        #expect(throws: SyncInputError.self) { try device.sync.stage([PulledRow(row: fine, serverSeq: 1), PulledRow(row: bad, serverSeq: 2)]) }
    }
    #expect(try device.sync.pullCursor() == 0, "nothing from a bad page is staged")
    try device.sync.applyStaged(lastPush: .accepted)
    #expect(try device.store.projects().map(\.id) == [kept.id])
}

@Test func aHostileClockNeverBlocksLocalWrites() throws {
    let server = FakeServer(), device = try Device("mac", on: server)
    let far = "9999999999999-ffff-aaaaaaaa-0000-4000-8000-00000000000a"
    let hostile = SyncRow(table: "projects", id: "22222222-2222-4222-8222-222222222222", fields: ["title": .text("Far"), "archived": .bool(false)], clocks: ["title": far, "archived": far])
    let error = #expect(throws: SyncInputError.self) { try device.sync.stage([PulledRow(row: hostile, serverSeq: 1)]) }
    #expect(error?.reason.contains("ahead") == true)
    #expect(try device.sync.pullCursor() == 0)
    _ = try device.store.capture(Capture(title: "still works"))
    // Even a last_hlc that got past every check, unreadable or at the end of the clock's range, never stops a local write.
    for bad in [far, "garbage"] {
        try device.store.syncWrite { try $0.execute(sql: "UPDATE sync_state SET last_hlc = ?", arguments: [bad]) }
        let task = try device.store.capture(Capture(title: "after \(bad)"))
        _ = try device.store.clarify(task.id, as: Clarification(disposition: .nextAction, duplicates: .allow))
        let stamped = try device.store.syncRead { try String.fetchOne($0, sql: "SELECT last_hlc FROM sync_state")! }
        #expect(HLC.parse(stamped) != nil, "the write stamped a readable clock")
    }
}

@Test func aPulledRowThatBreaksTheStoresRulesIsRefusedAndTheStoreStaysUsable() throws {
    let server = FakeServer(), device = try Device("mac", on: server)
    let clock = "1793329200000-0000-aaaaaaaa-0000-4000-8000-00000000000a"
    var fields: [String: SyncValue] = ["title": .text("Wait for Kim"), "notes": .null, "status": .text("waiting_for"), "project_id": .null, "estimate_minutes": .null,
                                      "updated_at": .number(1), "created_at": .number(1), "source": .text("mac_app")]
    for column in ["completed_at", "dropped_at", "merged_into", "waiting_on", "waiting_since", "due_day", "due_at", "due_timezone"] { fields[column] = .null }
    let clocks = Dictionary(uniqueKeysWithValues: ["title", "notes", "state", "project", "estimate", "meta"].map { ($0, clock) })
    let id = "11111111-1111-4111-8111-111111111111"
    for broken in [SyncRow(table: "tasks", id: id, fields: fields, clocks: clocks),
                   SyncRow(table: "tasks", id: id, fields: ["title": .text("Partial")], clocks: ["title": clock])] {
        #expect(throws: SyncInputError.self) { try device.sync.stage([PulledRow(row: broken, serverSeq: 1)]) }
    }
    fields["waiting_on"] = .text("Kim")
    try device.sync.stage([PulledRow(row: SyncRow(table: "tasks", id: id, fields: fields, clocks: clocks), serverSeq: 1)])
    try device.sync.applyStaged(lastPush: .accepted)
    #expect(try device.store.show(id).task.waitingOn == "Kim")
}

@Test func aLocalRowThatBreaksTheInputRulesIsNeverPushed() throws {
    let server = FakeServer(), device = try Device("mac", on: server)
    _ = try device.store.capture(Capture(title: "fine"))
    try device.store.syncWrite { try $0.execute(sql: "INSERT INTO projects(id,title) VALUES ('p1','Hand-made')") }
    let error = #expect(throws: SyncLocalRowError.self) { try device.sync.pendingChanges() }
    #expect(error?.id == "p1")
    #expect(throws: SyncLocalRowError.self) { try device.sync(with: server) }
    #expect(server.seq == 0, "nothing reached the server")
}

@Test func keptTombstoneColumnsArePurgedOnTheServersSchedule() throws {
    let server = FakeServer(), mac = try Device("mac", on: server), air = try Device("air", on: server)
    let receipt = try mac.store.apply(CommandPlan(steps: [.createProject(title: "Garden")]))
    try settle(server, [mac, air])
    try mac.store.undo(receipt.undo)
    try mac.sync(with: server)
    try air.sync(with: server)
    func kept() throws -> [Row] { try air.store.syncRead { try Row.fetchAll($0, sql: "SELECT tbl, stored_at FROM sync_tombstones") } }
    #expect(try kept().map { $0["tbl"] as String } == ["projects"], "Air keeps the project's columns")
    #expect(try air.sync.purgeTombstones() == 0, "a fresh tombstone stays")
    air.clock.advance(SyncReplica.tombstoneHorizon - 60)
    #expect(try air.sync.purgeTombstones() == 0, "it stays until the horizon")
    air.clock.advance(120)
    #expect(try air.sync.purgeTombstones() == 1, "past the horizon it goes, as on the server")
    #expect(try kept().isEmpty)
}

@Test func archivedContextsSplitAcrossCallsAndActiveOnesTravelTogether() throws {
    let device = try Device("mac", on: FakeServer())
    var archived: [String] = []
    for label in ["old one", "old two", "old three"] {
        let context = try device.store.saveContext(label: label)
        try device.store.archiveContext(context.id)
        archived.append(context.id)
    }
    let active = try ["home", "phone", "desk"].map { try device.store.saveContext(label: $0).id }
    let first = try device.sync.pendingChanges(limit: 2)
    #expect(first.map(\.id) == archived.sorted().prefix(2).map { $0 }, "archived contexts go first and split by the limit")
    try device.sync.acknowledge(first)
    let second = try device.sync.pendingChanges(limit: 2)
    #expect(second.map(\.id) == archived.sorted().suffix(1) + active.sorted(), "the active contexts all travel in one call, past the limit")
}
