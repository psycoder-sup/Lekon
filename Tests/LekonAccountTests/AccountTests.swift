import Foundation
import Testing
@testable import LekonAccount

private let remote = AccountConfiguration(projectURL: URL(string: "https://example.supabase.co")!, publishableKey: "sb_publishable_test")
private let local = AccountConfiguration(projectURL: URL(string: "http://127.0.0.1:54421")!, publishableKey: "sb_publishable_local")
private let user = AccountUser(id: "6f1b6a7e-0000-4000-8000-000000000001", email: "me@example.com")
private let strong = "Correct horse 42!"

private func storedSession(expiresAt: Date = Date(timeIntervalSince1970: 4_000_000_000)) -> AuthSession {
    AuthSession(accessToken: "access-0", refreshToken: "refresh-0", expiresAt: expiresAt, user: user)
}

private struct Owner: OwnerCheck {
    var passes: Bool
    func confirm(reason: String) async throws { if !passes { throw AccountError.ownerCheckFailed("cancelled") } }
}

@Suite struct ConfigurationTests {
    @Test func aBuildWithoutTheKeysIsUnconfigured() {
        #expect(AccountConfiguration.resolve(info: [:], environment: [:], debugBuild: false) == nil)
        #expect(AccountConfiguration.resolve(info: [AccountConfiguration.urlInfoKey: "https://x.supabase.co"], environment: [:], debugBuild: false) == nil)
    }

    @Test func infoPlistNamesTheProject() {
        let info = [AccountConfiguration.urlInfoKey: "https://abc.supabase.co/", AccountConfiguration.keyInfoKey: "sb_publishable_x"]
        let configuration = AccountConfiguration.resolve(info: info, environment: [:], debugBuild: false)
        #expect(configuration?.projectURL.absoluteString == "https://abc.supabase.co")
        #expect(configuration?.publishableKey == "sb_publishable_x")
    }

    @Test func releaseBuildsIgnoreTheEnvironment() {
        let environment = [AccountConfiguration.urlEnvironmentKey: "http://127.0.0.1:54421", AccountConfiguration.keyEnvironmentKey: "k"]
        #expect(AccountConfiguration.resolve(info: [:], environment: environment, debugBuild: false) == nil)
        #expect(AccountConfiguration.resolve(info: [:], environment: environment, debugBuild: true)?.projectURL.absoluteString == "http://127.0.0.1:54421")
    }

    @Test func plainHTTPOnlyToThisMacInDebug() {
        for url in ["http://127.0.0.1:54421", "http://localhost:54421", "http://[::1]:54421"] {
            #expect(AccountConfiguration.make(url: url, key: "k", debugBuild: true) != nil, "\(url)")
            #expect(AccountConfiguration.make(url: url, key: "k", debugBuild: false) == nil, "\(url)")
        }
        for url in ["http://127.0.0.2:54421", "http://example.com", "http://localhost.example.com", "ftp://x.supabase.co", "https://u:p@x.supabase.co",
                    "https://x.supabase.co/rest", "https://x.supabase.co?a=1", "x.supabase.co", ""] {
            #expect(AccountConfiguration.make(url: url, key: "k", debugBuild: true) == nil, "\(url)")
        }
        #expect(AccountConfiguration.make(url: "https://x.supabase.co", key: " ", debugBuild: false) == nil)
        #expect(AccountConfiguration.make(url: "https://x.supabase.co", key: "a b", debugBuild: false) == nil)
    }

    @Test func releaseAlwaysShowsTheCaptcha() {
        #expect(!local.skipsCaptcha(debugBuild: false))
        #expect(!remote.skipsCaptcha(debugBuild: false))
        #expect(!remote.skipsCaptcha(debugBuild: true))
        #expect(local.skipsCaptcha(debugBuild: true) == AccountConfiguration.isDebugBuild)
        let lookalike = AccountConfiguration(projectURL: URL(string: "https://127.0.0.1.example.com")!, publishableKey: "k")
        #expect(!lookalike.skipsCaptcha(debugBuild: true))
    }
}

@Suite struct AccountTextTests {
    /// The hosted project keeps no backups (docs/SYNC_OPERATIONS.md, "Backups"), so nothing the user reads may promise one.
    @Test func promisesNoBackups() {
        let shown = AccountText.noticeParagraphs + [AccountText.deleteSummary, AccountText.deleteDetail, AccountText.deleteWarning, AccountText.deleted]
        for text in shown { #expect(!text.localizedCaseInsensitiveContains("backup"), "\(text)") }
        #expect(AccountText.noticeParagraphs[1] == "Delete your account in Settings at any time to remove your data from the server. Without sync, nothing leaves this Mac.")
    }
}

@Suite struct TurnstileTests {
    let page = Turnstile.pageURL

    @Test func takesATokenOnlyFromThePagesMainFrame() {
        #expect(Turnstile.message(body: ["token": "0.abc_DEF-123"], frameURL: page, isMainFrame: true) == .token("0.abc_DEF-123"))
        #expect(Turnstile.message(body: ["token": "abc"], frameURL: page, isMainFrame: false) == nil)
        #expect(Turnstile.message(body: ["token": "abc"], frameURL: URL(string: "https://challenges.cloudflare.com/x")!, isMainFrame: true) == nil)
        #expect(Turnstile.message(body: ["token": "abc"], frameURL: URL(string: "http://psycoder.dev/lekon/turnstile")!, isMainFrame: true) == nil)
        #expect(Turnstile.message(body: ["token": "abc"], frameURL: URL(string: "https://psycoder.dev/lekon/other.html")!, isMainFrame: true) == nil)
        #expect(Turnstile.message(body: ["token": "abc"], frameURL: URL(string: "https://psycoder.dev.evil.com/lekon/turnstile")!, isMainFrame: true) == nil)
        #expect(Turnstile.message(body: ["token": "abc"], frameURL: nil, isMainFrame: true) == nil)
        #expect(Turnstile.message(body: ["token": "abc"], frameURL: URL(string: "https://psycoder.dev/lekon/turnstile#x")!, isMainFrame: true) == .token("abc"))
    }

    @Test func refusesMalformedBodies() {
        #expect(Turnstile.message(body: "abc", frameURL: page, isMainFrame: true) == nil)
        #expect(Turnstile.message(body: ["token": ""], frameURL: page, isMainFrame: true) == nil)
        #expect(Turnstile.message(body: ["token": "a b"], frameURL: page, isMainFrame: true) == nil)
        #expect(Turnstile.message(body: ["token": String(repeating: "a", count: 4097)], frameURL: page, isMainFrame: true) == nil)
        #expect(Turnstile.message(body: ["token": 5], frameURL: page, isMainFrame: true) == nil)
        #expect(Turnstile.message(body: [:], frameURL: page, isMainFrame: true) == nil)
    }

    @Test func everyErrorThePagePostsIsTyped() {
        func failure(_ body: [String: Any]) -> Turnstile.Failure? {
            if case .failure(let failure) = Turnstile.message(body: body, frameURL: page, isMainFrame: true) { failure } else { nil }
        }
        #expect(failure(["error": "expired"]) == .expired)
        #expect(failure(["error": "timeout"]) == .timeout)
        #expect(failure(["error": "failed", "code": "110200"]) == .failed(code: "110200"))
        #expect(failure(["error": "failed", "code": 300010]) == .failed(code: "300010"))
        #expect(failure(["error": "failed"]) == .failed(code: ""))
        #expect(failure(["error": "unavailable"]) == .unavailable)
        #expect(failure(["error": "not-configured"]) == .notConfigured)
        #expect(failure(["error": "something-new"]) == .other("something-new"))
        #expect(failure(["error": 5]) == .other(""))
        #expect(Turnstile.Failure.notConfigured.canRetry == false && Turnstile.Failure.expired.canRetry)
        #expect(Turnstile.message(body: ["error": "expired"], frameURL: page, isMainFrame: false) == nil)
        #expect(Turnstile.isPage(URL(string: "https://psycoder.dev/lekon/turnstile.html")!) == false, "the old address redirects here; only the target is the page")
        #expect(Turnstile.isPage(URL(string: "https://psycoder.dev:8443/lekon/turnstile")!) == false)
    }
}

@Suite struct AuthCallTests {
    @Test func theCaptchaTokenReachesSignUpAndSignIn() async throws {
        let http = StubHTTP { _ in AuthReply.session() }
        let account = AccountSession(configuration: remote, store: MemorySessionStore(), http: http.session)
        try await account.signUp(email: " me@example.com ", password: strong, captchaToken: "turnstile-1", noticeAccepted: true)
        try await account.signOut()
        try await account.signIn(email: "me@example.com", password: strong, captchaToken: "turnstile-2")
        let calls = http.requests
        let signUp = try #require(calls.first)
        #expect(signUp.method == "POST")
        #expect(signUp.url.absoluteString == "https://example.supabase.co/auth/v1/signup")
        #expect(signUp.headers["apikey"] == "sb_publishable_test")
        #expect(signUp.json["email"] as? String == "me@example.com")
        #expect(signUp.json["password"] as? String == strong)
        #expect((signUp.json["gotrue_meta_security"] as? [String: String])?["captcha_token"] == "turnstile-1")
        let signIn = try #require(calls.last)
        #expect(signIn.url.absoluteString == "https://example.supabase.co/auth/v1/token?grant_type=password")
        #expect((signIn.json["gotrue_meta_security"] as? [String: String])?["captcha_token"] == "turnstile-2")
    }

    @Test func noCaptchaNoCall() async {
        let http = StubHTTP { _ in AuthReply.session() }
        let account = AccountSession(configuration: remote, store: MemorySessionStore(), http: http.session)
        await #expect(throws: AccountError.captchaRequired) { try await account.signIn(email: "me@example.com", password: strong, captchaToken: nil) }
        await #expect(throws: AccountError.captchaRequired) { try await account.signUp(email: "me@example.com", password: strong, captchaToken: "", noticeAccepted: true) }
        #expect(http.requests.isEmpty)
    }

    @Test func theNoticeMustBeAcceptedBeforeSignUp() async throws {
        let http = StubHTTP { _ in AuthReply.session() }
        let store = MemorySessionStore()
        let account = AccountSession(configuration: remote, store: store, http: http.session)
        await #expect(throws: AccountError.noticeNotAccepted) { try await account.signUp(email: "me@example.com", password: strong, captchaToken: "t", noticeAccepted: false) }
        #expect(http.requests.isEmpty)
        #expect(try store.load() == nil)
        #expect(AccountSession.problem(email: "me@example.com", password: strong, signingUp: true, noticeAccepted: false) == .noticeNotAccepted)
        #expect(AccountSession.problem(email: "me@example.com", password: strong, signingUp: true, noticeAccepted: true) == nil)
        try await account.signUp(email: "me@example.com", password: strong, captchaToken: "t", noticeAccepted: true)
        #expect(http.requests.count == 1)
    }

    @Test func thePasswordRuleMatchesTheHostedProject() {
        #expect(PasswordRule.accepts(strong))
        #expect(PasswordRule.accepts(#"Aa1\aaaaaa"#), "a backslash is one of GoTrue's symbols")
        #expect(PasswordRule.accepts("Aa1:aaaaaa"), "so is a colon, escaped in the setting")
        #expect(!PasswordRule.accepts("Aa1!aaaaa"), "nine characters is one short")
        #expect(!PasswordRule.accepts("Correct horse 42"), "only misses a symbol; a space is not one")
        #expect(!PasswordRule.accepts("correct horse 42!"), "only misses an uppercase letter")
        #expect(!PasswordRule.accepts("CORRECT HORSE 42!"), "only misses a lowercase letter")
        #expect(!PasswordRule.accepts("Correct horse!!!"), "only misses a digit")
        #expect(!PasswordRule.accepts("Ünïcödé 42!"), "letters outside ASCII fill neither letter class")
        #expect(!PasswordRule.accepts("Aa1!€€€€€"), "length counts Unicode scalars, as GoTrue counts runes")
        #expect(PasswordRule.accepts("Aa1!€€€€€€"))
    }

    @Test func formProblemsAreCaughtBeforeAnyCall() async {
        let http = StubHTTP { _ in AuthReply.session() }
        let account = AccountSession(configuration: remote, store: MemorySessionStore(), http: http.session)
        await #expect(throws: AccountError.invalidEmail) { try await account.signUp(email: "me@example", password: strong, captchaToken: "t", noticeAccepted: true) }
        await #expect(throws: AccountError.weakPassword("")) { try await account.signUp(email: "me@example.com", password: "short1", captchaToken: "t", noticeAccepted: true) }
        await #expect(throws: AccountError.weakPassword("")) { try await account.signUp(email: "me@example.com", password: "onlyletterslong", captchaToken: "t", noticeAccepted: true) }
        await #expect(throws: AccountError.weakPassword("")) { try await account.signUp(email: "me@example.com", password: "Correct horse 42", captchaToken: "t", noticeAccepted: true) }
        await #expect(throws: AccountError.weakPassword("")) { try await account.signUp(email: "me@example.com", password: "correct horse 42!", captchaToken: "t", noticeAccepted: true) }
        await #expect(throws: AccountError.invalidCredentials) { try await account.signIn(email: "me@example.com", password: "", captchaToken: "t") }
        #expect(http.requests.isEmpty)
    }

    @Test func debugOnTheLocalStackSkipsTheCaptcha() async throws {
        let http = StubHTTP { _ in AuthReply.session() }
        let account = AccountSession(configuration: local, store: MemorySessionStore(), http: http.session)
        if AccountConfiguration.isDebugBuild {
            try await account.signIn(email: "me@example.com", password: strong, captchaToken: nil)
            #expect(http.requests.first?.json["gotrue_meta_security"] == nil)
        } else {
            await #expect(throws: AccountError.captchaRequired) { try await account.signIn(email: "me@example.com", password: strong, captchaToken: nil) }
        }
    }

    @Test func serverErrorsAreTyped() {
        func map(_ reply: (Int, Data)) -> AccountError { AuthClient.error(status: reply.0, body: reply.1) }
        #expect(map(AuthReply.error(400, code: "invalid_credentials", message: "Invalid login credentials")) == .invalidCredentials)
        #expect(map((400, Data(#"{"error":"invalid_grant","error_description":"Invalid login credentials"}"#.utf8))) == .invalidCredentials)
        #expect(map(AuthReply.error(422, code: "user_already_exists")) == .emailTaken)
        #expect(map(AuthReply.error(422, code: "weak_password", message: "too short")) == .weakPassword("too short"))
        #expect(map(AuthReply.error(400, code: "captcha_failed")) == .captchaFailed)
        #expect(map(AuthReply.error(429, code: "over_request_rate_limit")) == .rateLimited)
        #expect(map((429, Data())) == .rateLimited)
        #expect(map(AuthReply.error(400, code: "refresh_token_already_used")) == .sessionEnded)
        #expect(map(AuthReply.error(403, code: "unexpected_failure", message: "Lekon is not taking new accounts right now.")) == .signupsClosed("Lekon is not taking new accounts right now."))
        #expect(map((500, Data("oops".utf8))) == .server(status: 500, code: nil, message: ""))
    }

    @Test func offlineIsANetworkError() async throws {
        let http = StubHTTP { _ in (0, Data()) }
        let account = AccountSession(configuration: remote, store: MemorySessionStore(), http: http.session)
        await #expect { try await account.signIn(email: "me@example.com", password: strong, captchaToken: "t") } throws: { error in
            if case AccountError.network = error { true } else { false }
        }
        #expect(try await account.state() == .signedOut)
    }
}

@Suite struct SessionStateTests {
    @Test func unconfiguredSendsNothingAndReadsNothing() async throws {
        let http = StubHTTP { _ in AuthReply.session() }
        let store = MemorySessionStore(storedSession())
        let account = AccountSession(configuration: nil, store: store, http: http.session)
        #expect(try await account.state() == .unconfigured)
        await #expect(throws: AccountError.notConfigured) { try await account.signIn(email: "me@example.com", password: strong, captchaToken: "t") }
        await #expect(throws: AccountError.notConfigured) { try await account.signUp(email: "me@example.com", password: strong, captchaToken: "t", noticeAccepted: true) }
        await #expect(throws: AccountError.notConfigured) { try await account.validSession() }
        await #expect(throws: AccountError.notConfigured) { try await account.setPassword(strong, owner: Owner(passes: true)) }
        await #expect(throws: AccountError.notConfigured) { try await account.signOut() }
        #expect(http.requests.isEmpty)
        #expect(try store.load() == storedSession())
    }

    @Test func signedOutSendsNothing() async throws {
        let http = StubHTTP { _ in AuthReply.session() }
        let account = AccountSession(configuration: remote, store: MemorySessionStore(), http: http.session)
        #expect(try await account.state() == .signedOut)
        await #expect(throws: AccountError.notSignedIn) { try await account.validSession() }
        await #expect(throws: AccountError.notSignedIn) { try await account.setPassword(strong, owner: Owner(passes: true)) }
        #expect(try await account.signOut() == .init(revoked: false))
        #expect(http.requests.isEmpty)
    }

    @Test func aStoredSessionIsSignedInWithoutACall() async throws {
        let http = StubHTTP { _ in AuthReply.session() }
        // Expired a day ago: still shown as signed in, refreshed only when a call needs it.
        let account = AccountSession(configuration: remote, store: MemorySessionStore(storedSession(expiresAt: Date().addingTimeInterval(-86_400))), http: http.session)
        #expect(try await account.state() == .signedIn(user))
        #expect(http.requests.isEmpty)
    }

    @Test func signUpKeepsTheSession() async throws {
        let http = StubHTTP { _ in AuthReply.session(access: "a", refresh: "r", id: "6F1B6A7E-0000-4000-8000-000000000001") }
        let store = MemorySessionStore()
        let account = AccountSession(configuration: remote, store: store, http: http.session)
        let created = try await account.signUp(email: "me@example.com", password: strong, captchaToken: "t", noticeAccepted: true)
        #expect(created == .signedIn(user))
        #expect(try await account.state() == .signedIn(user))
        #expect(try store.load()?.refreshToken == "r")
    }

    /// Confirm email on: GoTrue answers sign-up with the bare user and no tokens. That is a pending confirmation, not an error, and keeps nothing.
    @Test func signUpWithConfirmEmailOnWaitsForTheLink() async throws {
        let replies: [(String, String)] = [
            (#"{"id":"6f1b6a7e-0000-4000-8000-000000000001","aud":"authenticated","role":"","email":"me@example.com","confirmation_sent_at":"2026-12-08T00:00:00Z","identities":[]}"#, "me@example.com"),
            (#"{"user":{"id":"6f1b6a7e-0000-4000-8000-000000000001","email":"me@example.com"},"session":null}"#, "me@example.com"),
            (#"{"id":"6f1b6a7e-0000-4000-8000-000000000001"}"#, "typed@example.com"),
        ]
        for (body, expected) in replies {
            let http = StubHTTP { _ in (200, Data(body.utf8)) }
            let store = MemorySessionStore()
            let account = AccountSession(configuration: remote, store: store, http: http.session)
            let outcome = try await account.signUp(email: "typed@example.com", password: strong, captchaToken: "t", noticeAccepted: true)
            #expect(outcome == .confirmationPending(email: expected))
            #expect(try await account.state() == .signedOut)
            #expect(try store.load() == nil)
        }
    }

    @Test func anUnreadableSignUpAnswerIsAnError() async throws {
        let http = StubHTTP { _ in (200, Data(#"{"hello":1}"#.utf8)) }
        let account = AccountSession(configuration: remote, store: MemorySessionStore(), http: http.session)
        await #expect { _ = try await account.signUp(email: "me@example.com", password: strong, captchaToken: "t", noticeAccepted: true) } throws: { error in
            if case .server(200, _, _) = error as? AccountError { true } else { false }
        }
    }

    @Test func signingInBeforeConfirmingIsItsOwnError() async throws {
        let http = StubHTTP { _ in AuthReply.error(400, code: "email_not_confirmed", message: "Email not confirmed") }
        let account = AccountSession(configuration: remote, store: MemorySessionStore(), http: http.session)
        await #expect(throws: AccountError.emailNotConfirmed) { try await account.signIn(email: "me@example.com", password: strong, captchaToken: "t") }
        #expect(AuthClient.error(status: 400, body: Data(#"{"error":"invalid_grant","error_description":"Email not confirmed"}"#.utf8)) == .emailNotConfirmed)
        #expect(try await account.state() == .signedOut)
    }

    @Test func resendSendsTheSignupLinkBehindTheCaptcha() async throws {
        let http = StubHTTP { _ in (200, Data("{}".utf8)) }
        let account = AccountSession(configuration: remote, store: MemorySessionStore(), http: http.session)
        await #expect(throws: AccountError.captchaRequired) { try await account.resendConfirmation(email: "me@example.com", captchaToken: nil) }
        await #expect(throws: AccountError.invalidEmail) { try await account.resendConfirmation(email: "me@", captchaToken: "t") }
        #expect(http.requests.isEmpty)
        try await account.resendConfirmation(email: " me@example.com ", captchaToken: "turnstile-2")
        let resend = try #require(http.requests.first)
        #expect(resend.method == "POST")
        #expect(resend.url.absoluteString == "https://example.supabase.co/auth/v1/resend")
        #expect(resend.headers["apikey"] == "sb_publishable_test")
        #expect(resend.json["type"] as? String == "signup")
        #expect(resend.json["email"] as? String == "me@example.com")
        #expect((resend.json["gotrue_meta_security"] as? [String: String])?["captcha_token"] == "turnstile-2")
        #expect(try await account.state() == .signedOut)
    }

    @Test func aResendTooSoonIsRateLimited() async throws {
        let http = StubHTTP { _ in AuthReply.error(429, code: "over_email_send_rate_limit") }
        let account = AccountSession(configuration: remote, store: MemorySessionStore(), http: http.session)
        await #expect(throws: AccountError.rateLimited) { try await account.resendConfirmation(email: "me@example.com", captchaToken: "t") }
    }

    @Test func aFailedSignInKeepsNoSession() async throws {
        let http = StubHTTP { _ in AuthReply.error(400, code: "invalid_credentials") }
        let store = MemorySessionStore()
        let account = AccountSession(configuration: remote, store: store, http: http.session)
        await #expect(throws: AccountError.invalidCredentials) { try await account.signIn(email: "me@example.com", password: strong, captchaToken: "t") }
        #expect(try await account.state() == .signedOut)
        #expect(try store.load() == nil)
    }

    @Test func anExpiringTokenIsRefreshedOnceAndKept() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let http = StubHTTP { _ in AuthReply.session(access: "access-2", refresh: "refresh-2", expiresAt: 1_800_003_600) }
        let store = MemorySessionStore(storedSession(expiresAt: now.addingTimeInterval(30)))
        let account = AccountSession(configuration: remote, store: store, http: http.session, now: { now })
        async let first = account.validSession()
        async let second = account.validSession()
        let (a, b) = try await (first, second)
        #expect(a.accessToken == "access-2" && b.accessToken == "access-2")
        #expect(http.requests.count == 1)
        let refresh = try #require(http.requests.first)
        #expect(refresh.url.absoluteString == "https://example.supabase.co/auth/v1/token?grant_type=refresh_token")
        #expect(refresh.json["refresh_token"] as? String == "refresh-0")
        #expect(try store.load()?.refreshToken == "refresh-2")
        _ = try await account.validSession()
        #expect(http.requests.count == 1)
    }

    @Test(arguments: ["refresh_token_already_used", "refresh_token_not_found", "session_expired"])
    func aSpentOrExpiredRefreshTokenEndsTheSession(code: String) async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let http = StubHTTP { _ in AuthReply.error(400, code: code) }
        let store = MemorySessionStore(storedSession(expiresAt: now.addingTimeInterval(-1)))
        let account = AccountSession(configuration: remote, store: store, http: http.session, now: { now })
        await #expect(throws: AccountError.sessionEnded) { try await account.validSession() }
        #expect(try await account.state() == .signedOut)
        #expect(try store.load() == nil)
    }

    @Test func anOfflineRefreshKeepsTheSession() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let http = StubHTTP { _ in (0, Data()) }
        let store = MemorySessionStore(storedSession(expiresAt: now.addingTimeInterval(-1)))
        let account = AccountSession(configuration: remote, store: store, http: http.session, now: { now })
        await #expect { try await account.validSession() } throws: { error in
            if case AccountError.network = error { true } else { false }
        }
        #expect(try await account.state() == .signedIn(user))
        #expect(try store.load() != nil)
    }

    @Test(arguments: [true, false])
    func aRefreshThatFinishesAfterANewSignInIsDropped(refreshSucceeds: Bool) async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let other = AccountUser(id: "6f1b6a7e-0000-4000-8000-000000000002", email: "other@example.com")
        let http = StubHTTP { request in
            if request.url.query == "grant_type=refresh_token" {
                Thread.sleep(forTimeInterval: 0.4)
                return refreshSucceeds ? AuthReply.session(access: "old-2", refresh: "old-refresh-2", expiresAt: 1_800_003_600) : AuthReply.error(400, code: "refresh_token_already_used")
            }
            return AuthReply.session(access: "new-1", refresh: "new-refresh-1", expiresAt: 1_800_003_600, id: other.id, email: other.email)
        }
        let store = MemorySessionStore(storedSession(expiresAt: now.addingTimeInterval(-1)))
        let account = AccountSession(configuration: remote, store: store, http: http.session, now: { now })
        let refresh = Task { try await account.validSession() }
        try await Task.sleep(for: .milliseconds(100))
        try await account.signIn(email: other.email, password: strong, captchaToken: "t")
        let result = try await refresh.value
        // The waiting caller gets the session that is current now, never the old account's.
        #expect(result.user == other && result.accessToken == "new-1")
        #expect(try store.load()?.refreshToken == "new-refresh-1")
        #expect(try await account.state() == .signedIn(other))
    }

    @Test func refreshRefusalsEndTheSessionButOutagesDoNot() async throws {
        let cases: [((Int, Data), Bool)] = [
            (AuthReply.error(400, code: "refresh_token_already_used"), true),
            (AuthReply.error(400, code: "refresh_token_not_found"), true),
            ((401, Data()), true),
            (AuthReply.error(403, code: "session_expired"), true),
            (AuthReply.error(404, code: "user_not_found"), false),
            ((407, Data()), false),
            ((408, Data()), false),
            ((409, Data()), false),
            (AuthReply.error(422, code: "validation_failed"), false),
            (AuthReply.error(429, code: "over_request_rate_limit"), false),
            ((500, Data()), false),
            ((503, Data("gateway".utf8)), false),
            ((0, Data()), false),
        ]
        for (reply, ends) in cases {
            let client = AuthClient(configuration: remote, http: StubHTTP { _ in reply }.session)
            await #expect { _ = try await client.refresh("r") } throws: { error in
                (error as? AccountError == .sessionEnded) == ends
            }
        }
    }

    @Test func aNewPasswordNeedsTheOwnerCheckFirst() async throws {
        let http = StubHTTP { _ in (200, Data(#"{"id":"x"}"#.utf8)) }
        let account = AccountSession(configuration: remote, store: MemorySessionStore(storedSession()), http: http.session)
        await #expect(throws: AccountError.ownerCheckFailed("cancelled")) { try await account.setPassword(strong, owner: Owner(passes: false)) }
        await #expect(throws: AccountError.weakPassword("")) { try await account.setPassword("short", owner: Owner(passes: true)) }
        await #expect(throws: AccountError.weakPassword("")) { try await account.setPassword("Correct horse 42", owner: Owner(passes: true)) }
        #expect(http.requests.isEmpty)
        try await account.setPassword(strong, owner: Owner(passes: true))
        let update = try #require(http.requests.first)
        #expect(update.method == "PUT")
        #expect(update.url.absoluteString == "https://example.supabase.co/auth/v1/user")
        #expect(update.headers["Authorization"] == "Bearer access-0")
        #expect(update.json["password"] as? String == strong)
        #expect(update.json["current_password"] == nil)
    }

    @Test func signOutRevokesThisSessionAndForgetsIt() async throws {
        let http = StubHTTP { _ in (204, Data()) }
        let store = MemorySessionStore(storedSession())
        let account = AccountSession(configuration: remote, store: store, http: http.session)
        #expect(try await account.signOut() == .init(revoked: true))
        let call = try #require(http.requests.first)
        #expect(call.url.absoluteString == "https://example.supabase.co/auth/v1/logout?scope=local")
        #expect(call.headers["Authorization"] == "Bearer access-0")
        #expect(try store.load() == nil)
        #expect(try await account.state() == .signedOut)
    }

    @Test func signOutOfflineStillForgetsTheSession() async throws {
        let http = StubHTTP { _ in (0, Data()) }
        let store = MemorySessionStore(storedSession())
        let account = AccountSession(configuration: remote, store: store, http: http.session)
        #expect(try await account.signOut() == .init(revoked: false))
        #expect(try store.load() == nil)
        #expect(try await account.state() == .signedOut)
    }

    @Test func deleteAccountSignsInAgainThenCallsTheFunctionWithThatSession() async throws {
        let http = StubHTTP { request in
            request.url.path.hasSuffix("/token") ? AuthReply.session(access: "fresh-access") : (200, Data(#"{"deleted":true}"#.utf8))
        }
        let store = MemorySessionStore(storedSession())
        let account = AccountSession(configuration: remote, store: store, http: http.session)
        try await account.deleteAccount(password: strong, captchaToken: "turnstile-d")
        let calls = http.requests
        #expect(calls.count == 2)
        #expect(calls[0].url.absoluteString == "https://example.supabase.co/auth/v1/token?grant_type=password")
        #expect(calls[0].json["email"] as? String == "me@example.com" && calls[0].json["password"] as? String == strong)
        #expect((calls[0].json["gotrue_meta_security"] as? [String: String])?["captcha_token"] == "turnstile-d")
        #expect(calls[1].method == "POST")
        #expect(calls[1].url.absoluteString == "https://example.supabase.co/functions/v1/delete-account")
        #expect(calls[1].headers["Authorization"] == "Bearer fresh-access")
        #expect(calls[1].headers["apikey"] == "sb_publishable_test")
        #expect(try store.load() == nil)
        #expect(try await account.state() == .signedOut)
    }

    @Test func aWrongPasswordDeletesNothingAndKeepsTheSession() async throws {
        let http = StubHTTP { _ in AuthReply.error(400, code: "invalid_credentials") }
        let store = MemorySessionStore(storedSession())
        let account = AccountSession(configuration: remote, store: store, http: http.session)
        await #expect(throws: AccountError.invalidCredentials) { try await account.deleteAccount(password: "wrong one 1", captchaToken: "t") }
        #expect(http.requests.count == 1)
        #expect(!http.requests.contains { $0.url.path.contains("functions") })
        #expect(try store.load() == storedSession())
        #expect(try await account.state() == .signedIn(user))
    }

    @Test func deletionNeedsTheCaptchaAndAPasswordBeforeAnyCall() async throws {
        let http = StubHTTP { _ in AuthReply.session() }
        let account = AccountSession(configuration: remote, store: MemorySessionStore(storedSession()), http: http.session)
        await #expect(throws: AccountError.captchaRequired) { try await account.deleteAccount(password: strong, captchaToken: nil) }
        await #expect(throws: AccountError.invalidCredentials) { try await account.deleteAccount(password: "", captchaToken: "t") }
        let signedOut = AccountSession(configuration: remote, store: MemorySessionStore(), http: http.session)
        await #expect(throws: AccountError.notSignedIn) { try await signedOut.deleteAccount(password: strong, captchaToken: "t") }
        #expect(http.requests.isEmpty)
    }

    @Test func aFailedDeletionKeepsTheSessionAndEndsTheExtraOne() async throws {
        let http = StubHTTP { request in
            if request.url.path.hasSuffix("/token") { return AuthReply.session(access: "fresh-access") }
            if request.url.path.hasSuffix("/logout") { return (204, Data()) }
            return (500, Data(#"{"error":{"code":"server_error"}}"#.utf8))
        }
        let store = MemorySessionStore(storedSession())
        let account = AccountSession(configuration: remote, store: store, http: http.session)
        await #expect(throws: AccountError.self) { try await account.deleteAccount(password: strong, captchaToken: "t") }
        #expect(http.requests.last?.url.path == "/auth/v1/logout")
        #expect(http.requests.last?.headers["Authorization"] == "Bearer fresh-access")
        #expect(try store.load() == storedSession())
    }

    @Test func aPasswordOfAnotherUserDeletesNothing() async throws {
        let http = StubHTTP { request in
            request.url.path.hasSuffix("/token") ? AuthReply.session(id: "00000000-0000-4000-8000-0000000000ff") : (204, Data())
        }
        let account = AccountSession(configuration: remote, store: MemorySessionStore(storedSession()), http: http.session)
        await #expect(throws: AccountError.invalidCredentials) { try await account.deleteAccount(password: strong, captchaToken: "t") }
        #expect(!http.requests.contains { $0.url.path.contains("functions") })
    }

    @Test func appleIdTokenGrant() async throws {
        let http = StubHTTP { _ in AuthReply.session() }
        let session = try await AuthClient(configuration: remote, http: http.session).signIn(idToken: "apple-jwt", provider: "apple", nonce: "n")
        #expect(session.user == user)
        let call = try #require(http.requests.first)
        #expect(call.url.absoluteString == "https://example.supabase.co/auth/v1/token?grant_type=id_token")
        #expect(call.json["id_token"] as? String == "apple-jwt" && call.json["nonce"] as? String == "n" && call.json["provider"] as? String == "apple")
    }
}

@Suite(.serialized) struct KeychainTests {
    @Test func savesReplacesAndRemovesTheSession() throws {
        let store = KeychainSessionStore(service: "app.lekon.mac.tests.sync-session.\(UUID().uuidString)", account: "https://example.supabase.co")
        defer { try? store.remove() }
        #expect(try store.load() == nil)
        try store.save(storedSession())
        #expect(try store.load() == storedSession())
        var next = storedSession()
        next.refreshToken = "refresh-9"
        try store.save(next)
        #expect(try store.load()?.refreshToken == "refresh-9")
        let other = KeychainSessionStore(service: store.service, account: "http://127.0.0.1:54421")
        #expect(try other.load() == nil)
        try store.remove()
        #expect(try store.load() == nil)
        try store.remove()
    }

    @Test func theItemIsThisDeviceOnly() throws {
        let store = KeychainSessionStore(service: "app.lekon.mac.tests.sync-session.\(UUID().uuidString)", account: "https://example.supabase.co")
        defer { try? store.remove() }
        try store.save(storedSession())
        var result: CFTypeRef?
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: store.service, kSecAttrAccount as String: store.account,
                                    kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        #expect(SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess)
        let attributes = try #require(result as? [String: Any])
        #if os(iOS)
        #expect(attributes[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        #endif
        #expect((attributes[kSecAttrSynchronizable as String] as? Bool ?? false) == false)
    }

    @Test func keyedByAppInstanceAndProject() {
        let store = KeychainSessionStore(bundleIdentifier: "app.lekon.mac", instance: "e2e.one", configuration: remote)
        #expect(store.service == "app.lekon.mac.sync-session.e2e.one")
        #expect(store.account == "https://example.supabase.co")
    }
}
