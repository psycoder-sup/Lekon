import Foundation
import LekonAccount
import LekonCore
import LekonSync

/// Settings → Account (docs/design/sync.md §4, phase 4): sign-up, sign-in, a new password and sign-out. There is no sync loop yet (phase 5),
/// so being signed in changes nothing else in the app. Unconfigured builds never read the Keychain or open a connection.
@MainActor
final class AccountModel: ObservableObject {
    enum LocalCopy: Sendable { case keep, remove }

    @Published private(set) var state: AccountState
    @Published private(set) var busy = false
    @Published var error: String?
    /// A plain sentence about the last thing that finished, such as where the sign-out backup went.
    @Published var status: String?

    let session: AccountSession
    private let replica: @MainActor () throws -> SyncReplica
    private let owner: OwnerCheck
    /// Called after the local store was emptied, so the windows reload.
    var didChangeStore: (@MainActor () -> Void)?

    init(session: AccountSession, replica: @escaping @MainActor () throws -> SyncReplica, owner: OwnerCheck = LocalOwnerCheck()) {
        self.session = session
        self.replica = replica
        self.owner = owner
        self.state = session.configuration == nil ? .unconfigured : .signedOut
    }

    /// The account of this build: the project from the Info.plist (or, in a debug build, the environment), the session in the Keychain under
    /// this app's bundle id and e2e instance.
    static func live(store: @escaping @MainActor () throws -> LekonStore) -> AccountModel {
        let configuration = AccountConfiguration.current()
        let sessions: SessionStore = configuration.map {
            KeychainSessionStore(bundleIdentifier: Bundle.main.bundleIdentifier ?? "app.lekon.mac", instance: keychainInstance(), configuration: $0)
        } ?? MemorySessionStore()
        return AccountModel(session: AccountSession(configuration: configuration, store: sessions), replica: { SyncReplica(store: try store()) })
    }

    private static func keychainInstance(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard InstanceScope.current.isolated, let instance = environment["E2E_INSTANCE"] else { return nil }
        return "e2e." + String(instance.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "-" })
    }

    var isConfigured: Bool { session.configuration != nil }
    /// False only for a debug build pointed at the local stack (sync.md §4, "Details settled when phase 4 was built").
    var needsCaptcha: Bool { !(session.configuration?.skipsCaptcha() ?? false) }

    func load() async {
        do { state = try await session.state() } catch { show(error) }
    }

    /// What stops the form before the CAPTCHA, or nil.
    func problem(email: String, password: String, signingUp: Bool, noticeAccepted: Bool) -> String? {
        AccountSession.problem(email: email, password: password, signingUp: signingUp, noticeAccepted: noticeAccepted)?.message
    }

    @discardableResult
    func signUp(email: String, password: String, noticeAccepted: Bool, captchaToken: String?) async -> Bool {
        await run { _ = try await self.session.signUp(email: email, password: password, captchaToken: captchaToken, noticeAccepted: noticeAccepted) }
    }

    @discardableResult
    func signIn(email: String, password: String, captchaToken: String?) async -> Bool {
        await run { _ = try await self.session.signIn(email: email, password: password, captchaToken: captchaToken) }
    }

    @discardableResult
    func setPassword(_ password: String) async -> Bool {
        let done = await run { try await self.session.setPassword(password, owner: self.owner) }
        if done { status = "Your new password is set. Your other devices stay signed in." }
        return done
    }

    /// Signs out first, then keeps a detached copy or backs up and empties the store. Signed out either way, even if the second step fails.
    func signOut(_ copy: LocalCopy) async {
        let signedOut = await run { _ = try await self.session.signOut() }
        guard signedOut else { return }
        do {
            let replica = try replica()
            switch copy {
            case .keep:
                try replica.detach()
                status = "Signed out. Your tasks stay on this Mac."
            case .remove:
                let backup = try replica.removeLocalData()
                didChangeStore?()
                status = "Signed out and removed your tasks from this Mac. A backup is at \(backup.path)."
            }
        } catch {
            self.error = "Signed out, but Lekon could not \(copy == .keep ? "detach" : "remove") the tasks on this Mac: \(error.localizedDescription) Your tasks are still here."
        }
    }

    private func run(_ body: @escaping () async throws -> Void) async -> Bool {
        busy = true
        error = nil
        status = nil
        defer { busy = false }
        do {
            try await body()
            state = try await session.state()
            return true
        } catch {
            show(error)
            if let current = try? await session.state() { state = current }
            return false
        }
    }

    private func show(_ error: Error) {
        self.error = (error as? AccountError)?.message ?? error.localizedDescription
    }
}
