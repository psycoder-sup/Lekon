import Foundation
import Testing
@testable import LekonCore

private struct StandInHome {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-iso-\(UUID().uuidString)")
    var real: URL { home.appendingPathComponent("Library/Application Support/Lekon/lekon.sqlite") }
    init() throws {
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: real)
    }
    func refusal(_ path: String?, instance: String? = "t") -> String? {
        var environment: [String: String] = [:]
        if let instance { environment["E2E_INSTANCE"] = instance }
        if let path { environment["LEKON_DATABASE_PATH"] = path }
        if case .failure(let refusal) = DatabaseIsolation.verify(environment: environment, home: home) { return refusal.message }
        return nil
    }
}

@Test func isolationRefusesMissingInstanceAndPath() throws {
    let stand = try StandInHome()
    #expect(stand.refusal("/tmp/other.sqlite", instance: nil) != nil)
    #expect(stand.refusal("/tmp/other.sqlite", instance: "") != nil)
    #expect(stand.refusal(nil) != nil)
    #expect(stand.refusal("") != nil)
}

@Test func isolationRefusesEveryAliasOfTheRealDatabase() throws {
    let stand = try StandInHome()
    #expect(stand.refusal(stand.real.path) != nil)
    #expect(stand.refusal(stand.real.path + "/") != nil)
    #expect(stand.refusal(stand.real.path + "//") != nil)
    #expect(stand.refusal(stand.real.deletingLastPathComponent().path + "/../Lekon/lekon.sqlite") != nil)
    let link = stand.home.appendingPathComponent("link.sqlite")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: stand.real)
    #expect(stand.refusal(link.path) != nil)
    let hard = stand.home.appendingPathComponent("hard.sqlite")
    try FileManager.default.linkItem(at: stand.real, to: hard)
    #expect(stand.refusal(hard.path) != nil)
}

@Test func isolationAllowsAnotherDatabase() throws {
    let stand = try StandInHome()
    #expect(stand.refusal(stand.home.appendingPathComponent("e2e.sqlite").path) == nil)
}

@Test func isolationReturnsTheResolvedPathTheStoreMustOpen() throws {
    let stand = try StandInHome()
    let target = stand.home.appendingPathComponent("isolated.sqlite")
    try Data("y".utf8).write(to: target)
    let link = stand.home.appendingPathComponent("selected.sqlite")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    let result = DatabaseIsolation.verify(environment: ["E2E_INSTANCE": "t", "LEKON_DATABASE_PATH": link.path], home: stand.home)
    let resolved = try result.get()
    #expect(resolved.path == target.resolvingSymlinksInPath().path)
    #expect(resolved.path != link.path)
}

@Test func theIdentityCheckRefusesAliasesOfTheRealDatabase() throws {
    let stand = try StandInHome()
    let hard = stand.home.appendingPathComponent("hard.sqlite")
    try FileManager.default.linkItem(at: stand.real, to: hard)
    #expect(DatabaseIsolation.refusesRealDatabase(stand.real, home: stand.home))
    #expect(DatabaseIsolation.refusesRealDatabase(hard, home: stand.home))
    #expect(!DatabaseIsolation.refusesRealDatabase(stand.home.appendingPathComponent("other.sqlite"), home: stand.home))
}

@Test func theIdentityCheckRefusesACaseVariantOfARealStoreThatDoesNotExistYet() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-iso-\(UUID().uuidString)")
    let variant = home.appendingPathComponent("Library/Application Support/LEKON/Lekon.SQLITE")
    #expect(DatabaseIsolation.refusesRealDatabase(variant, home: home))
    #expect(DatabaseIsolation.refusesRealDatabase(home.appendingPathComponent("library/application support/lekon/lekon.sqlite"), home: home))
    #expect(!DatabaseIsolation.refusesRealDatabase(home.appendingPathComponent("Library/Application Support/Lekon/lekon-e2e.sqlite"), home: home))
}
