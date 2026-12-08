import Foundation
import LekonAccount
import LekonCore
import LekonSync

/// Settings → Account (docs/design/sync.md §4, phases 4 and 5): sign-up, sign-in, a new password and sign-out. Signed in, `sync` runs first
/// sign-in and the sync loop. Unconfigured builds never read the Keychain or open a connection.
@MainActor
final class AccountModel: ObservableObject {
    enum LocalCopy: Sendable { case keep, remove }

    struct Confirmation: Equatable {
        enum Reason: Equatable {
            /// Create Account made the account and the server sent the link.
            case sent
            /// Sign In was refused because the link was never followed.
            case needed
            /// Resend Email sent the link again.
            case resent
        }
        var email: String
        var reason: Reason

        var message: String {
            switch reason {
            case .sent: "Check your email: we sent a confirmation link to \(email). Click it, then sign in."
            case .needed: AccountError.emailNotConfirmed.message
            case .resent: "We sent a new confirmation link to \(email). Click it, then sign in."
            }
        }
    }

    @Published private(set) var state: AccountState
    @Published private(set) var busy = false
    @Published var error: String?
    /// A plain sentence about the last thing that finished, such as where the sign-out backup went.
    @Published var status: String?
    /// An email address waiting on its confirmation link (the project has Confirm email on): shown calmly, not as an error, with Resend Email.
    @Published var confirmation: Confirmation?
    /// Whether sign-out may offer "Remove from this Mac": only when every row here is already in the account (`SyncReplica.removalRefusal()`).
    @Published private(set) var removalOffered = false
    /// Settings → Account's sync switch (`UserDefaults.syncEnabled`). Off, the sync loop and Realtime stop and nothing is sent; the session and
    /// the file's account stay, and local changes wait as pending until it is on again.
    @Published private(set) var syncEnabled: Bool

    let session: AccountSession
    let defaults: UserDefaults
    /// What the sync controller was last told, and the change being applied: a quick off and on again waits for the stop to finish.
    private var syncApplied: Bool
    private var syncSwitching: Task<Void, Never>?
    private var syncObservation: NSKeyValueObservation?
    /// Sign-out, deletion or first sign-in's Cancel is running: the switch may turn on meanwhile, but sync starts again only after.
    private var tearingDown = false
    private let replica: @MainActor () throws -> SyncReplica
    private let owner: OwnerCheck
    /// The sync loop and first sign-in; nil only in tests of the account alone.
    let sync: SyncController?
    /// Called after the local store was emptied, so the windows reload.
    var didChangeStore: (@MainActor () -> Void)? {
        didSet { sync?.didChangeStore = didChangeStore }
    }

    init(session: AccountSession, replica: @escaping @MainActor () throws -> SyncReplica, owner: OwnerCheck = LocalOwnerCheck(), sync: SyncController? = nil,
         defaults: UserDefaults? = nil) {
        self.session = session
        self.replica = replica
        self.owner = owner
        self.sync = sync
        let defaults = defaults ?? sync?.defaults ?? InstanceScope.current.defaults
        self.defaults = defaults
        self.syncEnabled = defaults.syncEnabled
        self.syncApplied = defaults.syncEnabled
        self.state = session.configuration == nil ? .unconfigured : .signedOut
        sync?.didEndSession = { [weak self] in await self?.load() }
        // Also sees `defaults write` from Terminal while the app runs.
        syncObservation = defaults.observe(\.syncEnabled) { [weak self] _, _ in
            Task { @MainActor in await self?.syncSwitchChanged() }
        }
    }

    /// The account of this build: the project from the Info.plist (or, in a debug build, the environment), the session in the Keychain under
    /// this app's bundle id and e2e instance.
    static func live(store: @escaping @MainActor () throws -> LekonStore) -> AccountModel {
        let configuration = AccountConfiguration.current()
        // A debug e2e instance keeps its session in memory: each run is a fresh ad hoc build, and the login keychain would ask the person at the
        // Mac whether that new build may read the item an earlier one wrote.
        let sessions: SessionStore = configuration.map {
            AccountConfiguration.isDebugBuild && InstanceScope.current.isolated ? MemorySessionStore() as SessionStore
                : KeychainSessionStore(bundleIdentifier: Bundle.main.bundleIdentifier ?? "app.lekon.mac", instance: keychainInstance(), configuration: $0)
        } ?? MemorySessionStore()
        let session = AccountSession(configuration: configuration, store: sessions)
        let replica: @MainActor () throws -> SyncReplica = { SyncReplica(store: try store()) }
        return AccountModel(session: session, replica: replica, sync: SyncController(configuration: configuration, session: session, replica: replica,
                                                                                         poke: SyncController.realtimePoke))
    }

    private static func keychainInstance(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard InstanceScope.current.isolated, let instance = environment["E2E_INSTANCE"] else { return nil }
        return "e2e." + String(instance.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "-" })
    }

    var isConfigured: Bool { session.configuration != nil }
    /// False only for a debug build pointed at the local stack (sync.md §4, "Details settled when phase 4 was built").
    var needsCaptcha: Bool { !(session.configuration?.skipsCaptcha() ?? false) }

    /// The state from the Keychain; signed in, sync starts (or first sign-in asks its question).
    func load() async {
        do { state = try await session.state() } catch { show(error) }
        await startSync()
    }

    private func startSync() async {
        guard !tearingDown else { return }
        if case .signedIn(let user) = state { await sync?.signedIn(user) }
    }

    /// Settings → Account's switch. Turning sync off never signs out or touches the tasks on this Mac.
    func setSyncEnabled(_ on: Bool) async {
        defaults.syncEnabled = on
        await syncSwitchChanged()
    }

    /// The preference changed, here or in another process: stop or start the sync loop to match, one change at a time.
    func syncSwitchChanged() async {
        syncEnabled = defaults.syncEnabled
        let previous = syncSwitching
        let change = Task { @MainActor [weak self] in
            await previous?.value
            await self?.applySyncSwitch()
        }
        syncSwitching = change
        await change.value
    }

    private func applySyncSwitch() async {
        let on = defaults.syncEnabled
        guard on != syncApplied else { return }
        syncApplied = on
        error = nil
        status = nil
        if on { await startSync() } else { await sync?.pause() }
    }

    /// What stops the form before the CAPTCHA, or nil.
    func problem(email: String, password: String, signingUp: Bool, noticeAccepted: Bool) -> String? {
        AccountSession.problem(email: email, password: password, signingUp: signingUp, noticeAccepted: noticeAccepted)?.message
    }

    /// True when the account was made, signed in or waiting on its confirmation link (`confirmation`).
    @discardableResult
    func signUp(email: String, password: String, noticeAccepted: Bool, captchaToken: String?) async -> Bool {
        var pending: String?
        let done = await run {
            if case .confirmationPending(let address) = try await self.session.signUp(email: email, password: password, captchaToken: captchaToken, noticeAccepted: noticeAccepted) {
                pending = address
            }
        }
        if let pending { confirmation = Confirmation(email: pending, reason: .sent) }
        return done
    }

    @discardableResult
    func signIn(email: String, password: String, captchaToken: String?) async -> Bool {
        do {
            return try await run(rethrowing: { $0 == .emailNotConfirmed }) { _ = try await self.session.signIn(email: email, password: password, captchaToken: captchaToken) }
        } catch {
            // Not an error to fix in the form: the account exists and waits on its link.
            confirmation = Confirmation(email: email.trimmingCharacters(in: .whitespacesAndNewlines), reason: .needed)
            return false
        }
    }

    /// Resend Email: the confirmation link again, to the address `confirmation` names.
    @discardableResult
    func resendConfirmation(captchaToken: String?) async -> Bool {
        guard let email = confirmation?.email else { return false }
        let done = await run { try await self.session.resendConfirmation(email: email, captchaToken: captchaToken) }
        // `run` cleared it; keep the box (and its Resend Email) up whether or not this one went out.
        confirmation = Confirmation(email: email, reason: done ? .resent : confirmation?.reason ?? .needed)
        return done
    }

    @discardableResult
    func setPassword(_ password: String) async -> Bool {
        let done = await run { try await self.session.setPassword(password, owner: self.owner) }
        if done { status = "Your new password is set. Your other devices stay signed in." }
        return done
    }

    /// Before the sign-out question: one last pass sends what is waiting, so Remove is offered whenever it can be.
    func checkRemoval() async {
        if sync?.isRunning == true { _ = await sync?.syncNowAndWait() }
        do { removalOffered = try replica().removalRefusal() == nil } catch { removalOffered = false }
    }

    /// The sign-out question's text, true for both cases.
    static func signOutMessage(removalOffered: Bool) -> String {
        removalOffered
            ? "Keep a copy: your tasks stay on this Mac, which works on its own until you sign in again.\n\nRemove: every change on this Mac is already in your account. Lekon saves a backup file beside its database, then empties this Mac's tasks."
            : "Your tasks stay on this Mac, which works on its own until you sign in again. They are not all in your account, so Lekon does not offer to remove them."
    }

    /// Signs out first, then keeps a detached copy or backs up and empties the store. Signed out either way, even if the second step fails.
    /// Remove is refused before signing out unless every row is already in the account, and checked again when it runs.
    func signOut(_ copy: LocalCopy) async {
        tearingDown = true
        defer { tearingDown = false }
        if copy == .remove {
            do {
                if let refusal = try replica().removalRefusal() {
                    removalOffered = false
                    error = refusal.localizedDescription
                    return
                }
            } catch {
                self.error = error.localizedDescription
                return
            }
        }
        await sync?.signingOut()
        let signedOut = await run { _ = try await self.session.signOut() }
        guard signedOut else { return }
        removalOffered = false
        let replica: SyncReplica
        do { replica = try self.replica() } catch {
            self.error = "Signed out, but Lekon could not open the tasks on this Mac: \(error.localizedDescription)"
            return
        }
        // The copy, the deletes and any wait on another process's write lock run off the main actor, so the window stays responsive.
        busy = true
        status = copy == .remove ? "Backing up and removing the tasks on this Mac…" : nil
        defer { busy = false }
        switch copy {
        case .keep:
            do {
                try await Task.detached { try replica.detach() }.value
                status = "Signed out. Your tasks stay on this Mac."
            } catch {
                status = nil
                self.error = "Signed out, but Lekon could not detach the tasks on this Mac from the account: \(error.localizedDescription) They are still here."
            }
        case .remove:
            do {
                let backup = try await Task.detached { try replica.removeLocalData() }.value
                didChangeStore?()
                status = "Signed out and removed your tasks from this Mac. A backup is at \(backup.path)."
            } catch {
                // Signed out already, so Remove cannot be tried again: keep the tasks as a detached local copy instead.
                status = nil
                let detached = (try? await Task.detached { try replica.detach() }.value) != nil
                self.error = "Signed out, but Lekon could not remove the tasks on this Mac: \(error.localizedDescription) "
                    + (detached ? "It kept them here as a local copy that no longer belongs to the account, as Keep a Copy does." : "They are still here.")
            }
        }
    }

    /// Settings → Account → Delete Account (sync.md §4, phase 6): after the confirmation, the password and the CAPTCHA, the account and every row
    /// of it are deleted on the server; the tasks on this Mac stay as a detached local copy. On failure nothing changed and sync carries on.
    @discardableResult
    func deleteAccount(password: String, captchaToken: String?) async -> Bool {
        busy = true
        error = nil
        status = nil
        tearingDown = true
        defer { busy = false; tearingDown = false }
        // No pass may run against an account that is about to be gone; the loop starts again if the deletion fails.
        await sync?.stop()
        do {
            try await session.deleteAccount(password: password, captchaToken: captchaToken)
        } catch {
            show(error)
            if let current = try? await session.state() { state = current }
            tearingDown = false
            await startSync()
            return false
        }
        await sync?.accountDeleted()
        state = (try? await session.state()) ?? .signedOut
        removalOffered = false
        do {
            let replica = try self.replica()
            try await Task.detached { try replica.detach() }.value
            status = AccountText.deleted
        } catch {
            self.error = "Your account is deleted, but Lekon could not detach the tasks on this Mac from it: \(error.localizedDescription) They are still here."
        }
        return true
    }

    /// First sign-in's "Cancel" for a file of another account (sync.md §5): sign out and leave the file as it is, still that account's.
    func cancelFirstSignIn() async {
        tearingDown = true
        defer { tearingDown = false }
        await sync?.signingOut()
        _ = await run { _ = try await self.session.signOut() }
    }

    private func run(_ body: @escaping () async throws -> Void) async -> Bool {
        (try? await run(rethrowing: { _ in false }, body)) ?? false
    }

    /// Runs one account call with the busy flag up and the old messages gone. An `AccountError` that `rethrowing` picks is thrown to the caller
    /// instead of shown; any other failure is shown and answers false.
    private func run(rethrowing: (AccountError) -> Bool, _ body: @escaping () async throws -> Void) async throws -> Bool {
        busy = true
        error = nil
        status = nil
        confirmation = nil
        defer { busy = false }
        do {
            try await body()
            state = try await session.state()
            await startSync()
            return true
        } catch {
            if let current = try? await session.state() { state = current }
            if let account = error as? AccountError, rethrowing(account) { throw account }
            show(error)
            return false
        }
    }

    private func show(_ error: Error) {
        self.error = (error as? AccountError)?.message ?? error.localizedDescription
    }
}
