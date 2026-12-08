import Foundation
import Testing
@testable import LekonAccount

/// Runs the real calls against the local stack (`supabase start` in supabase/) when LEKON_SUPABASE_URL and LEKON_SUPABASE_ANON_KEY name it.
/// Skipped otherwise, so `swift test` never needs a network. Creates a throwaway `@example.com` user each run.
@Suite struct LocalStackTests {
    @Test func signUpSignInNewPasswordRefreshAndSignOut() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let configuration = AccountConfiguration.resolve(info: [:], environment: environment, debugBuild: true), configuration.isLoopback else { return }
        let email = "phase4-\(UUID().uuidString.lowercased())@example.com"
        let store = MemorySessionStore()
        let account = AccountSession(configuration: configuration, store: store)

        guard case .signedIn(let created) = try await account.signUp(email: email, password: "First password 1!", captchaToken: nil, noticeAccepted: true) else {
            Issue.record("The local stack keeps Confirm email off (supabase/config.toml), so sign-up signs in at once.")
            return
        }
        #expect(created.email == email)
        await #expect(throws: AccountError.emailTaken) {
            try await AccountSession(configuration: configuration, store: MemorySessionStore()).signUp(email: email, password: "First password 1!", captchaToken: nil, noticeAccepted: true)
        }

        struct Owner: OwnerCheck { func confirm(reason: String) async throws {} }
        try await account.setPassword("Second password 2!", owner: Owner())

        // Refresh rotates the token; spending the old one again, past the server's reuse window, ends that session.
        let client = AuthClient(configuration: configuration)
        let before = try #require(try store.load())
        let rotated = try await client.refresh(before.refreshToken)
        #expect(rotated.refreshToken != before.refreshToken)

        #expect(try await account.signOut() == .init(revoked: true))
        await #expect(throws: AccountError.invalidCredentials) {
            try await AccountSession(configuration: configuration, store: MemorySessionStore()).signIn(email: email, password: "First password 1!", captchaToken: nil)
        }
        let again = AccountSession(configuration: configuration, store: MemorySessionStore())
        #expect(try await again.signIn(email: email, password: "Second password 2!", captchaToken: nil) == created)
        let session = try await again.validSession()
        try await client.signOut(accessToken: session.accessToken)
        await #expect(throws: AccountError.sessionEnded) { try await client.refresh(session.refreshToken) }
    }
}
