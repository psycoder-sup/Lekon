import Foundation

/// What Settings → Account shows.
public enum AccountState: Equatable, Sendable {
    /// This build has no Supabase project: sync is unavailable and nothing is ever sent.
    case unconfigured
    case signedOut
    case signedIn(AccountUser)
}

/// How a sign-up ended.
public enum SignUpOutcome: Equatable, Sendable {
    /// Confirm email is off: the account exists and this device is signed in to it.
    case signedIn(AccountUser)
    /// Confirm email is on: a confirmation link went to `email`, and nothing is signed in until it is followed and the person signs in.
    case confirmationPending(email: String)

    /// The signed-in user, or nil while the confirmation is pending.
    public var user: AccountUser? { if case .signedIn(let user) = self { user } else { nil } }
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
    private var refreshing: (token: String, task: Task<AuthSession, Error>)?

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
    public func signUp(email: String, password: String, captchaToken: String?, noticeAccepted: Bool) async throws -> SignUpOutcome {
        let client = try configured()
        if let problem = Self.problem(email: email, password: password, signingUp: true, noticeAccepted: noticeAccepted) { throw problem }
        let email = try Self.checked(email: email)
        switch try await client.signUp(email: email, password: password, captchaToken: captcha(captchaToken)) {
        case .signedIn(let session): return .signedIn(try keep(session))
        case .confirmationPending(let address): return .confirmationPending(email: address)
        }
    }

    /// Sends the sign-up confirmation link to `email` again, behind the CAPTCHA. Signed-in state is untouched.
    public func resendConfirmation(email: String, captchaToken: String?) async throws {
        let client = try configured()
        let email = try Self.checked(email: email)
        try await client.resendConfirmation(email: email, captchaToken: captcha(captchaToken))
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
    /// A refresh belongs to the session it started from: if a sign-in or sign-out replaced that session while it ran, its result (a new pair
    /// or the end of the old session) is dropped and the current state wins.
    /// `rejecting` is an access token a server refused (HTTP 401) although this Mac's clock says it is still good, for example because the clock
    /// is wrong: if it is still the current one, the session is refreshed anyway. The sync loop passes it after its RPC calls are refused.
    public func validSession(rejecting rejected: String? = nil) async throws -> AuthSession {
        let client = try configured()
        guard case .signedIn = try state(), let session = current else { throw AccountError.notSignedIn }
        guard session.needsRefresh(now: now()) || (rejected != nil && rejected == session.accessToken) else { return session }
        let task: Task<AuthSession, Error>
        if let refreshing, refreshing.token == session.refreshToken {
            task = refreshing.task
        } else {
            task = Task { try await client.refresh(session.refreshToken) }
            refreshing = (session.refreshToken, task)
        }
        let result = await task.result
        if refreshing?.token == session.refreshToken { refreshing = nil }
        // Another caller waiting on the same refresh already kept its result.
        if case .success(let fresh) = result, let current, current.refreshToken == fresh.refreshToken { return current }
        guard current?.refreshToken == session.refreshToken else {
            // Stale: the session this refresh started from is gone.
            guard current != nil else { throw AccountError.notSignedIn }
            return try await validSession(rejecting: rejected)
        }
        switch result {
        case .success(let fresh):
            try store.save(fresh)
            current = fresh
            return fresh
        case .failure(AccountError.sessionEnded):
            try? store.remove()
            current = nil
            throw AccountError.sessionEnded
        case .failure(let error):
            throw error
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
            // Only the session this call used; a sign-in meanwhile keeps its own.
            if current?.accessToken == session.accessToken {
                try? store.remove()
                current = nil
                refreshing = nil
            }
            throw AccountError.sessionEnded
        }
    }

    /// Deletes the account on the server (sync.md §4, "Account deletion"): signs in again with `password` (and the CAPTCHA), so only the person
    /// who knows the password can do it and the server sees a fresh password sign-in, then calls the `delete-account` function with that new
    /// session. The account's rows, its devices and every session go with it. On success the session is removed from this device and the state
    /// is signed out; on failure nothing changed and this device stays signed in.
    public func deleteAccount(password: String, captchaToken: String?) async throws {
        let client = try configured()
        guard case .signedIn = try state(), let session = current else { throw AccountError.notSignedIn }
        guard !password.isEmpty else { throw AccountError.invalidCredentials }
        let fresh = try await client.signIn(email: session.user.email, password: password, captchaToken: captcha(captchaToken))
        // The password must be this account's: an email address that now names another user cannot delete it.
        guard fresh.user.id == session.user.id else {
            try? await client.signOut(accessToken: fresh.accessToken)
            throw AccountError.invalidCredentials
        }
        do {
            try await client.deleteAccount(accessToken: fresh.accessToken)
        } catch {
            try? await client.signOut(accessToken: fresh.accessToken)
            throw error
        }
        // Gone on the server, so gone here: only the session this deletion started from, if a sign-in replaced it meanwhile.
        if current?.user.id == session.user.id {
            try? store.remove()
            current = nil
            refreshing = nil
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
        refreshing = nil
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
        refreshing = nil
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
