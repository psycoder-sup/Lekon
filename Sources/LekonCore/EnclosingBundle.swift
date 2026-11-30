import Foundation

/// The app bundle an executable runs from. The MCP helper is a bare executable in Contents/Helpers, so Bundle.main does not describe the app around it.
public struct EnclosingBundle: Equatable, Sendable {
    public let url: URL
    public let identifier: String?
    public let version: String?
    /// The Application Support folder this bundle keeps its data in, when it names one.
    public let dataFolder: String?

    public static let current = find(executable: Bundle.main.executableURL)

    /// Finds `<name>.app/Contents/<any folder>/<executable>`. A symlink to the helper resolves to the bundle it points into.
    public static func find(executable: URL?) -> EnclosingBundle? {
        guard let executable else { return nil }
        let contents = executable.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
        let bundle = contents.deletingLastPathComponent()
        guard contents.lastPathComponent == "Contents", bundle.pathExtension == "app",
              let data = try? Data(contentsOf: contents.appendingPathComponent("Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        let folder = (info[StoreLocation.dataFolderKey] as? String).flatMap { StoreLocation.isFolderName($0) ? $0 : nil }
        return EnclosingBundle(url: bundle, identifier: info["CFBundleIdentifier"] as? String, version: info["CFBundleShortVersionString"] as? String, dataFolder: folder)
    }
}
