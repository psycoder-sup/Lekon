import Foundation
import Testing
@testable import LekonCore

@Suite struct StoreLocationTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-bundle-\(UUID().uuidString)", isDirectory: true)
    let home = URL(fileURLWithPath: "/tmp/h", isDirectory: true)

    private func makeApp(_ name: String = "Lekon.app", info: [String: Any]) throws -> URL {
        let app = root.appendingPathComponent(name, isDirectory: true)
        for folder in ["Contents/MacOS", "Contents/Helpers"] {
            try FileManager.default.createDirectory(at: app.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data().write(to: app.appendingPathComponent("Contents/Helpers/LekonMCP"))
        try Data().write(to: app.appendingPathComponent("Contents/MacOS/LekonApp"))
        return app
    }

    @Test func theHelperAndTheAppFindTheSameReleaseBundle() throws {
        let app = try makeApp(info: ["CFBundleIdentifier": "app.lekon.mac", "CFBundleShortVersionString": "1.2.3", StoreLocation.dataFolderKey: StoreLocation.releaseDataFolder])
        let helper = EnclosingBundle.find(executable: app.appendingPathComponent("Contents/Helpers/LekonMCP"))
        #expect(helper?.identifier == "app.lekon.mac")
        #expect(helper?.version == "1.2.3")
        #expect(helper?.dataFolder == "app.lekon.mac")
        #expect(helper == EnclosingBundle.find(executable: app.appendingPathComponent("Contents/MacOS/LekonApp")))
        #expect(StoreLocation.databaseURL(dataFolder: helper?.dataFolder, home: home).path == "/tmp/h/Library/Application Support/app.lekon.mac/lekon.sqlite")
    }

    @Test func aSymlinkToTheHelperResolvesIntoItsBundle() throws {
        let app = try makeApp(info: [StoreLocation.dataFolderKey: StoreLocation.releaseDataFolder])
        let link = root.appendingPathComponent("lekon-mcp")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app.appendingPathComponent("Contents/Helpers/LekonMCP"))
        #expect(EnclosingBundle.find(executable: link)?.dataFolder == StoreLocation.releaseDataFolder)
    }

    @Test func developmentAndAlphaBundlesKeepTheSharedDatabase() throws {
        let alpha = try makeApp("(alpha) Lekon.app", info: ["CFBundleIdentifier": "app.lekon.mac.alpha"])
        let found = EnclosingBundle.find(executable: alpha.appendingPathComponent("Contents/Helpers/LekonMCP"))
        #expect(found?.identifier == "app.lekon.mac.alpha")
        #expect(found?.dataFolder == nil)
        #expect(StoreLocation.databaseURL(dataFolder: found?.dataFolder, home: home).path == "/tmp/h/Library/Application Support/Lekon/lekon.sqlite")
    }

    @Test func aBareExecutableHasNoBundle() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("debug"), withIntermediateDirectories: true)
        #expect(EnclosingBundle.find(executable: root.appendingPathComponent("debug/LekonMCP")) == nil)
        #expect(EnclosingBundle.find(executable: nil) == nil)
    }

    @Test(arguments: ["", ".", "..", "../Lekon", "a/b", " padded "])
    func aDataFolderThatIsNotOneNameIsIgnored(folder: String) throws {
        let app = try makeApp(info: [StoreLocation.dataFolderKey: folder])
        #expect(EnclosingBundle.find(executable: app.appendingPathComponent("Contents/Helpers/LekonMCP"))?.dataFolder == nil)
    }

    @Test func theReleaseDatabaseCountsAsReal() {
        #expect(DatabaseIsolation.refusesRealDatabase(StoreLocation.databaseURL(dataFolder: StoreLocation.releaseDataFolder, home: home), home: home))
        #expect(DatabaseIsolation.refusesRealDatabase(StoreLocation.databaseURL(dataFolder: nil, home: home), home: home))
        #expect(!DatabaseIsolation.refusesRealDatabase(home.appendingPathComponent("Library/Application Support/app.lekon.mac/other.sqlite"), home: home))
    }
}
