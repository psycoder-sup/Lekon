import Foundation
import GRDB
import Testing
@testable import LekonCore

private func temporaryDatabase() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("lekon-tests-\(UUID().uuidString)/db.sqlite")
}

/// Stands in for a newer Lekon: records a migration this build has never heard of.
private func upgradeElsewhere(_ url: URL, identifier: String = "v999") throws {
    let queue = try DatabaseQueue(path: url.path)
    try queue.write { try $0.execute(sql: "INSERT INTO grdb_migrations(identifier) VALUES (?)", arguments: [identifier]) }
}

private func taskCount(_ url: URL) throws -> Int {
    try DatabaseQueue(path: url.path).read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tasks")! }
}

@Test func openRefusesADatabaseWithUnknownMigrations() throws {
    let url = temporaryDatabase()
    _ = try LekonStore.open(databaseURL: url, origin: "tests").capture(Capture(title: "kept"))
    try upgradeElsewhere(url)
    let error = #expect(throws: NewerSchemaError.self) { try LekonStore.open(databaseURL: url, origin: "tests") }
    #expect(error?.unknownMigrations == ["v999"])
    #expect(error?.localizedDescription.contains("newer version of Lekon") == true)
    #expect(error?.localizedDescription.contains("v999") == true)
    #expect(try taskCount(url) == 1)
}

@Test func anOpenStoreStopsWritingOnceTheSchemaMovesAhead() throws {
    let url = temporaryDatabase()
    let store = try LekonStore.open(databaseURL: url, origin: "tests")
    let task = try store.capture(Capture(title: "before the upgrade"))
    try upgradeElsewhere(url)
    #expect(throws: NewerSchemaError.self) { try store.capture(Capture(title: "after the upgrade")) }
    #expect(throws: NewerSchemaError.self) { try store.clarify(task.id, as: Clarification(disposition: .nextAction)) }
    #expect(throws: NewerSchemaError.self) { try store.saveProject(title: "after the upgrade") }
    #expect(try taskCount(url) == 1)
    #expect(try store.show(task.id).task.status == .inbox)
}

@Test func aKnownSchemaReopensAndWrites() throws {
    let url = temporaryDatabase()
    _ = try LekonStore.open(databaseURL: url, origin: "tests").capture(Capture(title: "one"))
    _ = try LekonStore.open(databaseURL: url, origin: "tests").capture(Capture(title: "two"))
    #expect(try taskCount(url) == 2)
}
