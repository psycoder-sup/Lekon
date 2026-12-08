import Foundation

/// A signed-in session: Supabase Auth's access and refresh tokens. Only the app process holds it, in the Keychain (`SessionStore`).
public struct AuthSession: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var user: AccountUser

    public init(accessToken: String, refreshToken: String, expiresAt: Date, user: AccountUser) {
        self.accessToken = accessToken; self.refreshToken = refreshToken; self.expiresAt = expiresAt; self.user = user
    }

    /// Refreshed a minute early, so a call never starts with a token that expires on the way.
    public func needsRefresh(now: Date) -> Bool { expiresAt.timeIntervalSince(now) < 60 }
}

public struct AccountUser: Codable, Equatable, Sendable {
    public var id: String
    public var email: String
    public init(id: String, email: String) { self.id = id; self.email = email }
}

/// Every way an account call can fail, typed so the app (and phase 5's sync loop) can react to each one. `message` is the text the app shows.
public enum AccountError: Error, Equatable, Sendable {
    /// This build has no Supabase project (a build from source). Nothing was sent.
    case notConfigured
    case notSignedIn
    /// Create account needs the privacy notice accepted first. Nothing was sent.
    case noticeNotAccepted
    /// The Turnstile check has not run, or Supabase refused its token.
    case captchaRequired
    case captchaFailed
    case invalidEmail
    case weakPassword(String)
    case invalidCredentials
    /// The project has Confirm email on and this address has not followed its confirmation link yet.
    case emailNotConfirmed
    case emailTaken
    /// Sign-up is closed, for example by the 400 MB stop (sync.md §7). Carries the server's words.
    case signupsClosed(String)
    case rateLimited
    /// The refresh token was used twice, revoked or expired, so the session is over and has been removed from this Mac.
    case sessionEnded
    /// The Mac login check before setting a new password did not pass. Nothing was sent.
    case ownerCheckFailed(String)
    case network(String)
    case keychain(Int32)
    case server(status: Int, code: String?, message: String)

    public var message: String {
        switch self {
        case .notConfigured: "Sync is available in official Lekon releases."
        case .notSignedIn: "You are not signed in."
        case .noticeNotAccepted: "Read and accept the notice before you create an account."
        case .captchaRequired: "Lekon needs a quick check that you are a person. Try again."
        case .captchaFailed: "The check that you are a person did not pass. Try again."
        case .invalidEmail: "That doesn't look like an email address."
        case .weakPassword(let detail): detail.isEmpty ? PasswordRule.description : "\(PasswordRule.description) (\(detail))"
        case .invalidCredentials: "The email address or password is wrong."
        case .emailNotConfirmed: "Confirm your email first. Check your inbox for the link from Lekon or Supabase."
        case .emailTaken: "That email address already has an account. Sign in instead."
        case .signupsClosed(let detail): detail.isEmpty ? "Lekon is not taking new accounts right now." : detail
        case .rateLimited: "Too many attempts. Wait a few minutes, then try again."
        case .sessionEnded: "Your session ended. Sign in again."
        case .ownerCheckFailed(let detail): detail.isEmpty ? "This Mac could not confirm it's you." : "This Mac could not confirm it's you: \(detail)"
        case .network(let detail): "Lekon could not reach the sync server: \(detail)"
        case .keychain(let status): "The Keychain refused to keep your session (error \(status))."
        case .server(let status, _, let message): message.isEmpty ? "The sync server answered with an error (\(status))." : message
        }
    }
}

/// The password rule the hosted project enforces (sync.md §4), checked here first so the user hears it before any call.
/// Mirrors GoTrue's "lowercase, uppercase letters, digits and symbols" setting exactly: length counts Unicode scalars
/// (GoTrue counts runes), and each class is GoTrue's literal ASCII set, so a non-ASCII letter fills none of them.
public enum PasswordRule {
    public static let minimumLength = 10
    public static let description = "Use at least \(minimumLength) characters, with a lowercase letter, an uppercase letter, a digit, and a symbol."

    /// GoTrue's required-character sets for this setting, the symbols copied from the Supabase dashboard's value.
    static let requiredSets: [Set<Unicode.Scalar>] = [
        "abcdefghijklmnopqrstuvwxyz",
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ",
        "0123456789",
        #"!@#$%^&*()_+-=[]{};'\:"|<>?,./`~"#,
    ].map { Set($0.unicodeScalars) }

    public static func accepts(_ password: String) -> Bool {
        let scalars = password.unicodeScalars
        return scalars.count >= minimumLength && requiredSets.allSatisfy { set in scalars.contains(where: set.contains) }
    }
}

/// Supabase Auth (GoTrue) over plain HTTP: the calls phase 4 makes, and the id-token grant the iPhone app adds for Sign in with Apple.
/// Stateless; `AccountSession` owns the session and the Keychain.
public struct AuthClient: Sendable {
    public let configuration: AccountConfiguration
    let http: URLSession
    let now: @Sendable () -> Date

    public init(configuration: AccountConfiguration, http: URLSession = .shared, now: @escaping @Sendable () -> Date = { Date() }) {
        self.configuration = configuration; self.http = http; self.now = now
    }

    /// What sign-up answers: a session when the project has Confirm email off, or a new user and no session when it is on.
    public enum SignUpReply: Equatable, Sendable {
        case signedIn(AuthSession)
        /// GoTrue sent a confirmation link to this address; sign-in works once it is followed. GoTrue answers the same way for an address that
        /// already has a confirmed account (so a sign-up cannot tell who is registered), and then sends nothing.
        case confirmationPending(email: String)
    }

    public func signUp(email: String, password: String, captchaToken: String?) async throws -> SignUpReply {
        let data = try await send("signup", body: credentials(email: email, password: password, captchaToken: captchaToken))
        if let pending = Self.pendingConfirmation(data) { return .confirmationPending(email: pending.isEmpty ? email : pending) }
        return .signedIn(try session(from: data))
    }

    /// Sends the sign-up confirmation link again (`POST /resend`, type `signup`). Behind the CAPTCHA like sign-up.
    public func resendConfirmation(email: String, captchaToken: String?) async throws {
        var body: [String: Any] = ["type": "signup", "email": email]
        if let captchaToken { body["gotrue_meta_security"] = ["captcha_token": captchaToken] }
        _ = try await send("resend", body: body)
    }

    public func signIn(email: String, password: String, captchaToken: String?) async throws -> AuthSession {
        try await session(from: send("token", query: [URLQueryItem(name: "grant_type", value: "password")], body: credentials(email: email, password: password, captchaToken: captchaToken)))
    }

    /// Sign in with Apple on the iPhone (`signInWithIdToken`): Apple's identity token and the raw nonce whose hash it carries.
    public func signIn(idToken: String, provider: String, nonce: String?) async throws -> AuthSession {
        var body: [String: Any] = ["provider": provider, "id_token": idToken]
        if let nonce { body["nonce"] = nonce }
        return try await session(from: send("token", query: [URLQueryItem(name: "grant_type", value: "id_token")], body: body))
    }

    /// Exchanges the refresh token for a new pair. Supabase rotates it: the old one is spent, and using it again past the short reuse window
    /// revokes the whole session. Only a refusal of the token itself ends the session (`sessionEnded`): 400, 401 or 403. Anything else (a rate
    /// limit, another 4xx such as a proxy's 407 or a timeout's 408, a 5xx, a network failure, an answer Lekon cannot read) keeps the session,
    /// to try again later.
    public func refresh(_ refreshToken: String) async throws -> AuthSession {
        try session(from: await send("token", query: [URLQueryItem(name: "grant_type", value: "refresh_token")], body: ["refresh_token": refreshToken], failure: Self.refreshError))
    }

    static func refreshError(status: Int, body: Data) -> AccountError {
        switch status {
        case 400, 401, 403: .sessionEnded
        case 429: .rateLimited
        default:
            switch error(status: status, body: body) {
            case .server(let status, let code, let message): .server(status: status, code: code, message: message)
            default: .server(status: status, code: nil, message: "")
            }
        }
    }

    public func updatePassword(_ password: String, accessToken: String) async throws {
        _ = try await send("user", method: "PUT", body: ["password": password], bearer: accessToken)
    }

    /// Deletes the account behind `accessToken` through the `delete-account` Edge Function (sync.md §4, "Account deletion"). The token must come
    /// from a password sign-in made in the last five minutes; the function checks it with Supabase Auth and deletes the user with the service role,
    /// which cascades to every row of the account.
    public func deleteAccount(accessToken: String) async throws {
        var request = URLRequest(url: configuration.projectURL.appendingPathComponent("functions/v1/delete-account"), timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(configuration.publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data("{}".utf8)
        request.httpShouldHandleCookies = false
        let data: Data, response: URLResponse
        do { (data, response) = try await http.data(for: request) } catch let error as URLError {
            throw AccountError.network(error.localizedDescription)
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw AccountError.network("no HTTP response") }
        guard !(200..<300).contains(status) else { return }
        let code = (((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? [String: Any])?["code"] as? String
        switch (status, code) {
        case (429, _): throw AccountError.rateLimited
        case (_, "reauthentication_needed"): throw AccountError.server(status: status, code: code, message: "Lekon could not confirm your password. Try again.")
        case (540, _): throw AccountError.server(status: status, code: code, message: "The sync server is asleep, so your account cannot be deleted right now. Try again later.")
        default: throw AccountError.server(status: status, code: code, message: "The sync server could not delete your account (\(code ?? String(status))). Nothing was deleted. Try again later.")
        }
    }

    /// Revokes this session only (`scope=local`); other devices stay signed in.
    public func signOut(accessToken: String) async throws {
        _ = try await send("logout", query: [URLQueryItem(name: "scope", value: "local")], body: [:], bearer: accessToken)
    }

    // MARK: HTTP

    private func credentials(email: String, password: String, captchaToken: String?) -> [String: Any] {
        var body: [String: Any] = ["email": email, "password": password]
        if let captchaToken { body["gotrue_meta_security"] = ["captcha_token": captchaToken] }
        return body
    }

    private func send(_ path: String, method: String = "POST", query: [URLQueryItem] = [], body: [String: Any], bearer: String? = nil,
                      failure: (Int, Data) -> AccountError = AuthClient.error) async throws -> Data {
        var components = URLComponents(url: configuration.projectURL.appendingPathComponent("auth/v1/\(path)"), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!, timeoutInterval: 30)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(configuration.publishableKey, forHTTPHeaderField: "apikey")
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.httpShouldHandleCookies = false
        let data: Data, response: URLResponse
        do {
            (data, response) = try await http.data(for: request)
        } catch let error as URLError {
            throw AccountError.network(error.localizedDescription)
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw AccountError.network("no HTTP response") }
        guard (200..<300).contains(status) else { throw failure(status, data) }
        return data
    }

    private func session(from data: Data) throws -> AuthSession {
        struct Wire: Decodable {
            var access_token: String?
            var refresh_token: String?
            var expires_at: Double?
            var expires_in: Double?
            var user: User?
            struct User: Decodable { var id: String; var email: String? }
        }
        guard let wire = try? JSONDecoder().decode(Wire.self, from: data) else { throw AccountError.server(status: 200, code: nil, message: "The sync server sent an answer Lekon could not read.") }
        guard let access = wire.access_token, let refresh = wire.refresh_token, let user = wire.user, !access.isEmpty, !refresh.isEmpty else {
            throw AccountError.server(status: 200, code: nil, message: "The sync server did not sign you in. Try signing in again.")
        }
        let expiry = wire.expires_at.map { Date(timeIntervalSince1970: $0) } ?? now().addingTimeInterval(wire.expires_in ?? 3600)
        return AuthSession(accessToken: access, refreshToken: refresh, expiresAt: expiry, user: AccountUser(id: user.id.lowercased(), email: user.email ?? ""))
    }

    /// With Confirm email on, sign-up answers with the new user itself (`{"id", "email", ...}`, no tokens): its email, or "" when it has none.
    /// Nil when the answer carries a session, or is no user at all.
    static func pendingConfirmation(_ data: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], object["access_token"] == nil else { return nil }
        let user = (object["user"] as? [String: Any]) ?? object
        guard user["id"] is String else { return nil }
        return user["email"] as? String ?? ""
    }

    /// GoTrue answers `{"code", "error_code", "msg"}`, or for the token endpoint the OAuth form `{"error", "error_description"}`.
    static func error(status: Int, body: Data) -> AccountError {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let code = (object["error_code"] as? String) ?? (object["error"] as? String)
        let message = (object["msg"] as? String) ?? (object["message"] as? String) ?? (object["error_description"] as? String) ?? ""
        switch code {
        case "captcha_failed": return .captchaFailed
        case "invalid_credentials": return .invalidCredentials
        case "email_not_confirmed": return .emailNotConfirmed
        case "invalid_grant" where message.localizedCaseInsensitiveContains("credentials"): return .invalidCredentials
        case "invalid_grant" where message.localizedCaseInsensitiveContains("not confirmed"): return .emailNotConfirmed
        case "user_already_exists", "email_exists": return .emailTaken
        case "weak_password": return .weakPassword(message)
        case "email_address_invalid", "email_address_not_authorized": return .invalidEmail
        case "signup_disabled", "email_provider_disabled": return .signupsClosed(message)
        case "over_request_rate_limit", "over_email_send_rate_limit": return .rateLimited
        case "refresh_token_not_found", "refresh_token_already_used", "session_not_found", "session_expired", "bad_jwt", "no_authorization": return .sessionEnded
        default: break
        }
        if status == 429 { return .rateLimited }
        // The Before User Created hook refuses a sign-up near the size stop with this text (supabase/ migrations).
        if message.contains("not taking new accounts") { return .signupsClosed(message) }
        if code == "invalid_grant", message.localizedCaseInsensitiveContains("refresh token") { return .sessionEnded }
        return .server(status: status, code: code, message: message)
    }
}
