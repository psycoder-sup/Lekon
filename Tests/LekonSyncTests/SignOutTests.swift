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

@Test func removingBacksUpFirstThenEmptiesWithoutTombstones() throws {
    let (_, mac, task) = try signedInDevice()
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
    let (_, mac, _) = try signedInDevice()
    let before = try mac.dump()
    let name = "Lekon-before-sign-out-clash.sqlite"
    FileManager.default.createFile(atPath: mac.store.syncDatabaseURL.deletingLastPathComponent().appendingPathComponent(name).path, contents: Data("x".utf8))
    #expect(throws: (any Error).self) { try mac.sync.removeLocalData(backupName: name) }
    #expect(try mac.dump() == before)
    #expect(try mac.sync.accountId() == "acc-1")
}

@Test func backupNamesAreDatedInUTC() {
    #expect(SyncReplica.backupName(reason: "sign-out", at: Date(timeIntervalSince1970: 1_796_342_400)) == "Lekon-before-sign-out-2026-12-04-000000.sqlite")
}
