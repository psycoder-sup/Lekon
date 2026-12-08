import Foundation

/// The Cloudflare Turnstile check before sign-up and sign-in (sync.md §7). The widget lives on one static page on the owner's site; a web view
/// loads exactly that page and takes a message from it only while it shows that page in its main frame.
public enum Turnstile {
    /// The page in `psycoder-sup/psycoder-home` (`public/lekon/turnstile.html`). Workers static assets answer `/lekon/turnstile.html` with a
    /// redirect here, so the app loads and checks this address and allows no other navigation in the main frame.
    public static let pageURL = URL(string: "https://psycoder.dev/lekon/turnstile")!
    /// The page calls `window.webkit.messageHandlers.lekonTurnstile.postMessage(...)` with exactly one of `{token}` or `{error[, code]}`.
    public static let messageHandlerName = "lekonTurnstile"

    public enum Message: Equatable, Sendable {
        case token(String)
        case failure(Failure)
    }

    /// The page's `error` values. It never retries by itself after one; the app offers Try Again, which reloads the page.
    public enum Failure: Equatable, Sendable {
        /// A token posted earlier expired unused.
        case expired
        /// The person did not finish an interactive challenge in time.
        case timeout
        /// Turnstile reported an error, with its client-side error code.
        case failed(code: String)
        /// Turnstile's script could not load (offline, or blocked).
        case unavailable
        /// The page still carries a placeholder site key.
        case notConfigured
        /// A value this build does not know, from a newer page.
        case other(String)

        public var message: String {
            switch self {
            case .expired: "The check expired before it was used. Try again."
            case .timeout: "The check timed out. Try again."
            case .failed(let code): code.isEmpty ? "The check did not pass. Try again." : "The check did not pass (error \(code)). Try again."
            case .unavailable: "The check could not load. Check your internet connection, then try again."
            case .notConfigured: "The check is not set up on Lekon's site yet, so sign-up and sign-in are unavailable for now."
            case .other(let value): value.isEmpty ? "The check did not pass. Try again." : "The check did not pass (\(value)). Try again."
            }
        }

        /// Try Again can help, except when the page itself is not set up.
        public var canRetry: Bool { self != .notConfigured }
    }

    /// The page's message, or nil when it does not come from the page's main frame or has neither a usable token nor an error.
    public static func message(body: Any, frameURL: URL?, isMainFrame: Bool) -> Message? {
        guard isMainFrame, let frameURL, isPage(frameURL), let body = body as? [String: Any] else { return nil }
        if let token = body["token"] as? String {
            // Turnstile tokens are opaque ASCII of about two kilobytes.
            guard !token.isEmpty, token.utf8.count <= 4096, token.allSatisfy({ $0.isASCII && !$0.isWhitespace && !$0.isNewline }) else { return nil }
            return .token(token)
        }
        guard let raw = body["error"] else { return nil }
        let value = String((raw as? String ?? "").prefix(100))
        switch value {
        case "expired": return .failure(.expired)
        case "timeout": return .failure(.timeout)
        case "failed": return .failure(.failed(code: String(((body["code"] as? String) ?? (body["code"] as? NSNumber)?.stringValue ?? "").prefix(40))))
        case "unavailable": return .failure(.unavailable)
        case "not-configured": return .failure(.notConfigured)
        default: return .failure(.other(value))
        }
    }

    /// The page itself: https, the same host and path, no port, credentials or other path; any query or fragment aside.
    public static func isPage(_ url: URL) -> Bool {
        guard let page = URLComponents(url: pageURL, resolvingAgainstBaseURL: false),
              let other = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return other.scheme?.lowercased() == page.scheme && other.host?.lowercased() == page.host && other.port == page.port
            && other.percentEncodedPath == page.percentEncodedPath && other.user == nil && other.password == nil
    }
}

/// Fixed text and links of Settings → Account (sync.md §4 and §8). Public-facing, so shared with the iPhone app later.
public enum AccountText {
    public static let syncTitle = "Sync (beta)"
    public static let unavailable = "Sync is available in official Lekon releases."
    public static let unavailableDetail = "This copy of Lekon was built without a sync server, so it keeps everything on this Mac and never connects to one."
    /// Settings → Account with the sync switch off (sync.md, "Turning sync off").
    public static let syncOffSignedOut = "Sync is off. Lekon keeps everything on this Mac and does not connect to the sync server. Turn sync on to sign in or create an account."
    public static let syncOffSignedIn = "Sync is off. Lekon does not connect to the sync server, and you stay signed in. Changes you make on this Mac wait here and go to your account when you turn sync on again."
    public static let privacyURL = URL(string: "https://psycoder.dev/lekon/privacy")!
    public static let termsURL = URL(string: "https://psycoder.dev/lekon/terms")!

    public static let noticeTitle = "Before you turn on sync"
    /// The privacy notice of sync.md §8, word for word. Shown on Create account, which needs it accepted, and always in Settings → Account.
    public static let noticeParagraphs: [String] = [
        "Your tasks, projects and contexts are copied to a server run by Lekon's developer, on Supabase in Seoul, South Korea, so your other devices can get them. They are encrypted on the way and on the server's disks, but they are **not end-to-end encrypted: Lekon's developer can read them.** They are used only to sync your devices: never sold, shared, analysed, or used to train AI.",
        "Delete your account in Settings at any time to remove your data from the server. Without sync, nothing leaves this Mac.",
        "Sync is in **beta**: free while the beta lasts, and it may change or stop. Your tasks on this Mac keep working whatever happens to sync.",
    ]
    /// The two extra points Create account asks the user to accept with the notice (sync.md §4).
    public static let signUpPoints: [String] = [
        "There is no password reset yet. Keep this password in a password manager.",
        "Lekon does not check that this email address is yours yet; it is your sign-in name.",
    ]
    public static let acceptNotice = "I have read this notice and accept the terms."

    /// Settings → Account → Delete Account (sync.md §4, "Account deletion").
    public static let deleteSummary = "Deleting your account removes it and everything in it from the sync server. The tasks on this Mac stay here."
    public static let deleteDetail = "Lekon deletes your account and every task, project and context in it from the sync server. Your other devices are signed out and keep their own copies. The tasks on this Mac stay here as a local copy that no longer belongs to any account. Enter your password to confirm."
    public static let deleteQuestion = "Delete your Lekon account?"
    public static let deleteWarning = "This cannot be undone. Your account and everything in it are deleted from the sync server. Your tasks stay on this Mac."
    public static let deleted = "Your account is deleted from the sync server. Your tasks stay on this Mac, which works on its own."
}
