import Foundation

/// The Supabase project a build syncs with (docs/design/sync.md §8, "Open source and secrets"). Neither the URL nor the publishable key is
/// committed: an official release gets both in its Info.plist from `scripts/release.sh`, and any other build has none, so it runs local-only and
/// makes no network call. A debug build may instead read `LEKON_SUPABASE_URL` and `LEKON_SUPABASE_ANON_KEY`, for the local stack or a
/// developer's own project; a release build ignores the environment.
public struct AccountConfiguration: Equatable, Sendable {
    public let projectURL: URL
    public let publishableKey: String

    public static let urlInfoKey = "LekonSupabaseURL"
    public static let keyInfoKey = "LekonSupabasePublishableKey"
    public static let urlEnvironmentKey = "LEKON_SUPABASE_URL"
    public static let keyEnvironmentKey = "LEKON_SUPABASE_ANON_KEY"

    /// True only in a build compiled with DEBUG. Every debug-only path checks it, and tests pass `false` to see what a release build does.
    public static let isDebugBuild: Bool = {
        #if DEBUG
        true
        #else
        false
        #endif
    }()

    /// This build's project, or nil when it has none and sync is unavailable.
    public static func current(info: [String: Any] = Bundle.main.infoDictionary ?? [:], environment: [String: String] = ProcessInfo.processInfo.environment) -> AccountConfiguration? {
        resolve(info: info, environment: environment, debugBuild: isDebugBuild)
    }

    /// The environment wins in a debug build, when it names both values; a release build reads only the Info.plist.
    public static func resolve(info: [String: Any], environment: [String: String], debugBuild: Bool) -> AccountConfiguration? {
        if debugBuild, let url = environment[urlEnvironmentKey], let key = environment[keyEnvironmentKey] {
            return make(url: url, key: key, debugBuild: debugBuild)
        }
        guard let url = info[urlInfoKey] as? String, let key = info[keyInfoKey] as? String else { return nil }
        return make(url: url, key: key, debugBuild: debugBuild)
    }

    /// HTTPS with a host and no path, query or credentials. Plain HTTP only in a debug build and only to this Mac (the local stack).
    static func make(url text: String, key: String, debugBuild: Bool) -> AccountConfiguration? {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.allSatisfy({ $0.isASCII && !$0.isWhitespace }),
              var components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/" else { return nil }
        switch components.scheme?.lowercased() {
        case "https": break
        case "http" where debugBuild && isLoopback(host: host): break
        default: return nil
        }
        components.path = ""
        guard let url = components.url else { return nil }
        return AccountConfiguration(projectURL: url, publishableKey: key)
    }

    /// Strictly this Mac: 127.0.0.1, ::1 or localhost. Nothing else counts, not even another 127.x address or a name that resolves there.
    public static func isLoopback(host: String) -> Bool {
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        return ["127.0.0.1", "::1", "localhost"].contains(bare.lowercased())
    }

    public var isLoopback: Bool { projectURL.host.map(Self.isLoopback(host:)) ?? false }

    /// The local stack runs with CAPTCHA off, so a debug build pointed at it skips the Turnstile check. A release build, or any other host,
    /// always shows it (sync.md §4, "Details settled when phase 4 was built").
    public func skipsCaptcha(debugBuild: Bool = AccountConfiguration.isDebugBuild) -> Bool {
        #if DEBUG
        debugBuild && isLoopback
        #else
        false
        #endif
    }
}
