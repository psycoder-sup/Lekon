import Foundation
import GRDB
import Testing
@_spi(Sync) @testable import LekonCore
@testable import LekonSync

/// Sign-out's two answers (docs/design/sync.md §4): keep a detached copy, or back up and remove.
private func signedInDevice() throws -> (FakeServer, Device, LekonTask) {
    let server = FakeServer(), mac = try Device("mac", on: server)
    let phone = try mac.store.saveContext(label: "phone")
    let task = try mac.store.clarify(try mac.store.capture(Capture(title: "Call the bank")).id,
                                     as: Clarification(disposition: .nextAction, project: .create("Money"), tags: [phone.id], duplicates: .allow))
    _ = try mac.store.commitToday(task.id)
    try mac.sync(with: server)
    try mac.store.syncWrite { try $0.execute(sql: "UPDATE sync_state SET account_id = 'acc-1' WHERE id = 1") }
    _ = try mac.store.update(task.id, with: TaskPatch(title: "Call the bank today"))
    return (server, mac, task)
}

@Test func keepingACopyDetachesTheFileAndKeepsEveryRow() throws {
    let (_, mac, task) = try signedInDevice()
    let before = try mac.dump()
    let device = try mac.sync.deviceId()
    try mac.store.syncWrite { try $0.execute(sql: "INSERT INTO sync_incoming(tbl, row_id, body, server_seq) VALUES ('tasks', 'x', '{}', 99)") }
    #expect(try mac.sync.accountId() == "acc-1")
    try mac.sync.detach()
    #expect(try mac.sync.accountId() == nil)
    #expect(try mac.dump() == before)
    #expect(try mac.sync.deviceId() == device)
    #expect(try mac.sync.pullCursor() == 0)
    #expect(try mac.store.show(task.id).task.title == "Call the bank today")
    // The unpushed edit stays dirty, ready for the next first sign-in.
    #expect(try mac.sync.pendingChanges().contains { $0.table == "tasks" && $0.id == task.id })
}

/// Signed in with every change pushed, so Remove is allowed.
private func syncedDevice() throws -> (Device, LekonTask) {
    let (server, mac, task) = try signedInDevice()
    try mac.sync(with: server)
    #expect(try mac.sync.removalRefusal() == nil)
    return (mac, task)
}

private func backups(beside store: LekonStore) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: store.syncDatabaseURL.deletingLastPathComponent().path).filter { $0.hasPrefix("Lekon-before-") }
}

@Test func removingIsRefusedUnlessEveryRowIsInTheAccount() throws {
    // Never signed in (phase 4 never sets account_id): the account holds none of these tasks.
    let server = FakeServer(), local = try Device("local", on: server)
    _ = try local.store.capture(Capture(title: "Only here"))
    #expect(try local.sync.removalRefusal() == .notInAccount)
    #expect(throws: SyncReplica.RemovalRefusal.notInAccount) { try local.sync.removeLocalData() }
    #expect(try local.store.list().items.map(\.title) == ["Only here"])
    #expect(try backups(beside: local.store).isEmpty)

    // In an account, with an edit not yet pushed.
    let (_, mac, task) = try signedInDevice()
    let before = try mac.dump()
    guard case .unsyncedChanges(let count) = try #require(try mac.sync.removalRefusal()) else { Issue.record("expected unsynced changes"); return }
    #expect(count > 0)
    #expect(throws: SyncReplica.RemovalRefusal.self) { try mac.sync.removeLocalData() }
    #expect(try mac.dump() == before)
    #expect(try mac.store.show(task.id).task.title == "Call the bank today")
    #expect(try backups(beside: mac.store).isEmpty)
}

@Test func aWriteBetweenTheBackupAndTheDeletesIsNeverLost() throws {
    let (mac, _) = try syncedDevice()
    // A second store on the same file stands in for the MCP helper, writing just after the copy was taken.
    let helper = try LekonStore.open(databaseURL: mac.store.syncDatabaseURL, origin: "helper")
    var wrote = false
    #expect {
        try mac.sync.removeLocalData(backupName: "Lekon-before-sign-out-race.sqlite") { _ in
            guard !wrote else { return }
            wrote = true
            _ = try helper.capture(Capture(title: "Written meanwhile"))
        }
    } throws: { error in
        if case SyncReplica.RemovalRefusal.unsyncedChanges = error { true } else { false }
    }
    // The copy that missed the write was discarded, the retry saw the unsynced capture, and nothing was removed.
    #expect(Set(try mac.store.list().items.map(\.title)) == ["Call the bank today", "Written meanwhile"])
    #expect(try backups(beside: mac.store).isEmpty)
}

@Test func aWriteToLocalOnlyRowsRetriesAndThenRemoves() throws {
    let (mac, _) = try syncedDevice()
    let helper = try LekonStore.open(databaseURL: mac.store.syncDatabaseURL, origin: "helper")
    var attempts = 0
    let backup = try mac.sync.removeLocalData(backupName: "Lekon-before-sign-out-retry.sqlite") { _ in
        attempts += 1
        // The capture journal is not synced, so this write moves data_version without leaving anything unpushed.
        if attempts == 1 { try helper.syncWrite { try $0.execute(sql: "INSERT INTO capture_requests(source, client_ref, title, task_id) SELECT 'mcp', 'race', title, id FROM tasks LIMIT 1") } }
    }
    #expect(attempts == 2)
    #expect(try mac.store.list().items.isEmpty)
    let copy = try LekonStore.open(databaseURL: backup)
    #expect(try copy.syncRead { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM capture_requests WHERE client_ref = 'race'") } == 1, "the retried copy has the write")
}

@Test func removingBacksUpFirstThenEmptiesWithoutTombstones() throws {
    let (mac, task) = try syncedDevice()
    let device = try mac.sync.deviceId()
    let backup = try mac.sync.removeLocalData(backupName: "Lekon-before-sign-out-test.sqlite")
    #expect(backup.deletingLastPathComponent().standardizedFileURL == mac.store.syncDatabaseURL.deletingLastPathComponent().standardizedFileURL)
    let attributes = try FileManager.default.attributesOfItem(atPath: backup.path)
    #expect((attributes[.posixPermissions] as? Int) == 0o600)

    // The store is empty, marks nothing to push, and belongs to no account under a fresh device id.
    #expect(try mac.store.list().items.isEmpty)
    #expect(try mac.store.projects().isEmpty && mac.store.contexts().isEmpty)
    #expect(try mac.sync.pendingChanges().isEmpty)
    #expect(try mac.sync.records().isEmpty)
    #expect(try mac.sync.accountId() == nil)
    #expect(try mac.sync.pullCursor() == 0)
    #expect(try mac.sync.deviceId() != device)
    #expect(try mac.store.syncRead { try Int.fetchOne($0, sql: "SELECT applying FROM sync_state") } == 0)

    // The backup holds everything as it was.
    let copy = try LekonStore.open(databaseURL: backup)
    #expect(try copy.show(task.id).task.title == "Call the bank today")
    #expect(try copy.projects().map(\.title) == ["Money"])
    #expect(try SyncReplica(store: copy).accountId() == "acc-1")

    // The emptied store keeps working, and a new write is clocked as usual.
    let fresh = try mac.store.capture(Capture(title: "Buy milk"))
    #expect(try mac.sync.pendingChanges().map(\.id) == [fresh.id])
}

@Test func aFailedBackupRemovesNothing() throws {
    let (mac, _) = try syncedDevice()
    let before = try mac.dump()
    let name = "Lekon-before-sign-out-clash.sqlite"
    let clash = mac.store.syncDatabaseURL.deletingLastPathComponent().appendingPathComponent(name)
    FileManager.default.createFile(atPath: clash.path, contents: Data("x".utf8))
    #expect(throws: (any Error).self) { try mac.sync.removeLocalData(backupName: name) }
    #expect(try mac.dump() == before)
    #expect(try Data(contentsOf: clash) == Data("x".utf8), "an existing file is never written over")
    #expect(try mac.sync.accountId() == "acc-1")
}

@Test func backupNamesAreDatedInUTC() {
    #expect(SyncReplica.backupName(reason: "sign-out", at: Date(timeIntervalSince1970: 1_796_342_400)) == "Lekon-before-sign-out-2026-12-04-000000.sqlite")
}
