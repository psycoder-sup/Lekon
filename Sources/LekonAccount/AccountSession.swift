import Foundation

/// What Settings → Account shows.
public enum AccountState: Equatable, Sendable {
    /// This build has no Supabase project: sync is unavailable and nothing is ever sent.
    case unconfigured
    case signedOut
    case signedIn(AccountUser)
}

/// The account on this device: sign-up, sign-in, the session in a `SessionStore`, its refresh, a new password and sign-out.
/// Nothing reaches the network while the build is unconfigured or nobody is signed in; loading the state reads only the Keychain.
public actor AccountSession {
    public nonisolated let configuration: AccountConfiguration?
    private let client: AuthClient?
    private let store: SessionStore
    private let now: @Sendable () -> Date
    private var current: AuthSession?
    private var loaded = false
    /// One refresh at a time: a second caller waits for the first one's result instead of spending the same refresh token again.
    private var refreshing: Task<AuthSession, Error>?

    public init(configuration: AccountConfiguration?, store: SessionStore, http: URLSession = .shared, now: @escaping @Sendable () -> Date = { Date() }) {
        self.configuration = configuration
        self.client = configuration.map { AuthClient(configuration: $0, http: http, now: now) }
        self.store = store
        self.now = now
    }

    /// The state from the Keychain alone. A stored session is shown as signed in even when its access token has expired; it is refreshed
    /// only when a call needs it.
    public func state() throws -> AccountState {
        guard client != nil else { return .unconfigured }
        if !loaded {
            current = try store.load()
            loaded = true
        }
        return current.map { .signedIn($0.user) } ?? .signedOut
    }

    /// `noticeAccepted` is the privacy notice's checkbox (sync.md §8). The notice, the password rule and the CAPTCHA are checked before
    /// anything is sent.
    @discardableResult
    public func signUp(email: String, password: String, captchaToken: String?, noticeAccepted: Bool) async throws -> AccountUser {
        let client = try configured()
        if let problem = Self.problem(email: email, password: password, signingUp: true, noticeAccepted: noticeAccepted) { throw problem }
        let email = try Self.checked(email: email)
        return try await keep(client.signUp(email: email, password: password, captchaToken: captcha(captchaToken)))
    }

    @discardableResult
    public func signIn(email: String, password: String, captchaToken: String?) async throws -> AccountUser {
        let client = try configured()
        if let problem = Self.problem(email: email, password: password, signingUp: false, noticeAccepted: true) { throw problem }
        let email = try Self.checked(email: email)
        return try await keep(client.signIn(email: email, password: password, captchaToken: captcha(captchaToken)))
    }

    /// A session whose access token is good for at least another minute, refreshed first when it is not. A refresh token that was revoked,
    /// expired or already used ends the session here: it is removed from the Keychain and the state becomes signed out.
    public func validSession() async throws -> AuthSession {
        let client = try configured()
        guard case .signedIn = try state(), let session = current else { throw AccountError.notSignedIn }
        guard session.needsRefresh(now: now()) else { return session }
        if let refreshing { return try await refreshing.value }
        let task = Task { try await client.refresh(session.refreshToken) }
        refreshing = task
        defer { refreshing = nil }
        do {
            let fresh = try await task.value
            try store.save(fresh)
            current = fresh
            return fresh
        } catch AccountError.sessionEnded {
            try? store.remove()
            current = nil
            throw AccountError.sessionEnded
        }
    }

    /// Sets a new password without the old one (sync.md §4, owner's decision N5): `owner` confirms the person at the device first, and
    /// nothing is sent unless it does.
    public func setPassword(_ password: String, owner: OwnerCheck) async throws {
        let client = try configured()
        guard case .signedIn = try state() else { throw AccountError.notSignedIn }
        guard PasswordRule.accepts(password) else { throw AccountError.weakPassword("") }
        try await owner.confirm(reason: "set a new password for your Lekon sync account")
        let session = try await validSession()
        do {
            try await client.updatePassword(password, accessToken: session.accessToken)
        } catch AccountError.sessionEnded {
            try? store.remove()
            current = nil
            throw AccountError.sessionEnded
        }
    }

    public struct SignOutResult: Equatable, Sendable {
        /// False when the server could not be told (offline, or the session had already ended). The session is gone from this device anyway.
        public var revoked: Bool
    }

    /// Revokes this device's session on the server when it can, and always removes it from the Keychain. Signed out, it sends nothing.
    @discardableResult
    public func signOut() async throws -> SignOutResult {
        let client = try configured()
        guard case .signedIn = try state(), let session = current else { return SignOutResult(revoked: false) }
        var revoked = false
        if !session.needsRefresh(now: now()) {
            revoked = (try? await client.signOut(accessToken: session.accessToken)) != nil
        } else if let fresh = try? await validSession() {
            revoked = (try? await client.signOut(accessToken: fresh.accessToken)) != nil
        }
        try store.remove()
        current = nil
        return SignOutResult(revoked: revoked)
    }

    // MARK: Helpers

    private func configured() throws -> AuthClient {
        guard let client else { throw AccountError.notConfigured }
        return client
    }

    /// The Turnstile token, unless this build skips the check (a debug build on the local stack).
    private func captcha(_ token: String?) throws -> String? {
        if configuration?.skipsCaptcha() == true { return token }
        guard let token, !token.isEmpty else { throw AccountError.captchaRequired }
        return token
    }

    private func keep(_ session: AuthSession) throws -> AccountUser {
        try store.save(session)
        current = session
        loaded = true
        return session.user
    }

    /// What is wrong with the form before anything is sent, in the order the user should hear it; nil when it may go ahead to the CAPTCHA.
    public static func problem(email: String, password: String, signingUp: Bool, noticeAccepted: Bool) -> AccountError? {
        if signingUp, !noticeAccepted { return .noticeNotAccepted }
        if (try? checked(email: email)) == nil { return .invalidEmail }
        if signingUp ? !PasswordRule.accepts(password) : password.isEmpty { return signingUp ? .weakPassword("") : .invalidCredentials }
        return nil
    }

    static func checked(email raw: String) throws -> String {
        let email = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."), !parts[1].hasPrefix("."), !parts[1].hasSuffix("."),
              !email.contains(where: \.isWhitespace), email.count <= 320 else { throw AccountError.invalidEmail }
        return email
    }
}
