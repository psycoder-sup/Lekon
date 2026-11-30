import Foundation

/// Decides whether a debug-only test bridge may open the app's database. The bridge exposes the whole store over a socket.
public enum DatabaseIsolation {
    public struct Refusal: Error, Equatable, Sendable { public let message: String }

    /// On success the returned URL is the symlink-resolved path the store must open, so a symlink swapped after this check cannot redirect it.
    public static func verify(environment: [String: String], home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Result<URL, Refusal> {
        guard let instance = environment["E2E_INSTANCE"], !instance.isEmpty else { return .failure(Refusal(message: "E2E_INSTANCE is unset or empty")) }
        guard let path = environment["LEKON_DATABASE_PATH"], !path.isEmpty else { return .failure(Refusal(message: "LEKON_DATABASE_PATH is unset, so the app would open the real database")) }
        let requested = URL(fileURLWithPath: path)
        if refusesRealDatabase(requested, home: home) { return .failure(Refusal(message: "LEKON_DATABASE_PATH points at the real database")) }
        return .success(requested.resolvingSymlinksInPath().standardizedFileURL)
    }

    public static func refusesRealDatabase(_ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        [StoreLocation.developmentDataFolder, StoreLocation.releaseDataFolder].contains { sameFile(url, StoreLocation.databaseURL(dataFolder: $0, home: home)) }
    }

    // SQLite opens URL.path, which drops a trailing slash, so compare that spelling. When both files exist, device and inode decide (hard links). When either is missing, a case-folded comparison stands in, because the default volume ignores case.
    private static func sameFile(_ a: URL, _ b: URL) -> Bool {
        let left = a.resolvingSymlinksInPath().standardizedFileURL.path
        let right = b.resolvingSymlinksInPath().standardizedFileURL.path
        if left == right { return true }
        var first = stat(), second = stat()
        guard stat(left, &first) == 0, stat(right, &second) == 0 else { return folded(left) == folded(right) }
        return first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    private static func folded(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }
}
