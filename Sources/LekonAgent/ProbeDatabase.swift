import Foundation
import LekonCore

public enum ProbeDatabase {
    public static func url(_ path: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> URL {
        let url = URL(fileURLWithPath: path)
        guard !DatabaseIsolation.refusesRealDatabase(url, home: home) else { throw LekonError("--db points at the real database. Pass a temporary --db path.") }
        return url.resolvingSymlinksInPath().standardizedFileURL
    }
}
