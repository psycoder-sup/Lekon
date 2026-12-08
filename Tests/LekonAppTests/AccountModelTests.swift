import Foundation
import AppKit
import SwiftUI
import Testing
@testable import LekonAccount
@_spi(Sync) import LekonCore
import LekonSync
import LekonSyncEngine
@testable import LekonApp

private let remote = AccountConfiguration(projectURL: URL(string: "https://example.supabase.co")!, publishableKey: "sb_publishable_test")
private let me = AccountUser(id: "6f1b6a7e-0000-4000-8000-000000000001", email: "me@example.com")
private let session = AuthSession(accessToken: "access-0", refreshToken: "refresh-0", expiresAt: Date(timeIntervalSince1970: 4_000_000_000), user: me)

private struct Owner: OwnerCheck {
    var passes = true
    func confirm(reason: String) async throws { if !passes { throw AccountError.ownerCheckFailed("cancelled") } }
}

/// A store with one task, on its own temporary file.
private func tempStore() throws -> LekonStore {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lekon-account-\(UUID().uuidString)/db.sqlite")
    let store = try LekonStore.open(databaseURL: url)
    _ = try store.capture(Capture(title: "Call the bank"))
    return store
}

@MainActor
private func model(configuration: AccountConfiguration? = remote, stored: AuthSession? = nil, http: StubHTTP, store: LekonStore? = nil, owner: Owner = Owner()) throws -> (AccountModel, MemorySessionStore) {
    let sessions = MemorySessionStore(stored)
    let store = try store ?? tempStore()
    let account = AccountModel(session: AccountSession(configuration: configuration, store: sessions, http: http.session), replica: { SyncReplica(store: store) }, owner: owner)
    return (account, sessions)
}

@MainActor
@Suite struct AccountModelTests {
    @Test func anUnconfiguredBuildShowsUnavailableAndSendsNothing() async throws {
        let http = StubHTTP { _ in AuthReply.session() }
        let (account, _) = try model(configuration: nil, http: http)
        #expect(account.state == .unconfigured)
        await account.load()
        #expect(account.state == .unconfigured)
        #expect(!(await account.signIn(email: "me@example.com", password: "Correct horse 42!", captchaToken: "t")))
        #expect(account.error == AccountText.unavailable)
        #expect(http.requests.isEmpty)
    }

    @Test func loadingAStoredSessionSendsNothing() async throws {
        let http = StubHTTP { _ in AuthReply.session() }
        let (account, _) = try model(stored: session, http: http)
        await account.load()
        #expect(account.state == .signedIn(me))
        #expect(http.requests.isEmpty)
    }

    @Test func signUpNeedsTheNoticeAndTheCaptchaToken() async throws {
        let http = StubHTTP { _ in AuthReply.session() }
        let (account, sessions) = try model(http: http)
        await account.load()
        #expect(account.problem(email: "me@example.com", password: "Correct horse 42!", signingUp: true, noticeAccepted: false) == AccountError.noticeNotAccepted.message)
        #expect(!(await account.signUp(email: "me@example.com", password: "Correct horse 42!", noticeAccepted: false, captchaToken: "t")))
        #expect(account.needsCaptcha)
        #expect(!(await account.signUp(email: "me@example.com", password: "Correct horse 42!", noticeAccepted: true, captchaToken: nil)))
        #expect(http.requests.isEmpty)
        #expect(await account.signUp(email: "me@example.com", password: "Correct horse 42!", noticeAccepted: true, captchaToken: "turnstile-token"))
        #expect((http.requests.first?.json["gotrue_meta_security"] as? [String: String])?["captcha_token"] == "turnstile-token")
        #expect(account.state == .signedIn(me))
        #expect(try sessions.load() != nil)
    }

    @Test func signUpWithConfirmEmailOnIsACalmPendingState() async throws {
        let http = StubHTTP { request in
            request.url.path.hasSuffix("/resend") ? (200, Data("{}".utf8)) : (200, Data(#"{"id":"6f1b6a7e-0000-4000-8000-000000000001","email":"me@example.com"}"#.utf8))
        }
        let (account, sessions) = try model(http: http)
        await account.load()
        #expect(await account.signUp(email: "me@example.com", password: "Correct horse 42!", noticeAccepted: true, captchaToken: "t"))
        #expect(account.state == .signedOut)
        #expect(account.error == nil)
        #expect(account.confirmation == .init(email: "me@example.com", reason: .sent))
        #expect(account.confirmation?.message == "Check your email: we sent a confirmation link to me@example.com. Click it, then sign in.")
        #expect(try sessions.load() == nil)

        #expect(await account.resendConfirmation(captchaToken: "t2"))
        #expect(account.confirmation == .init(email: "me@example.com", reason: .resent))
        #expect(account.error == nil)
        let resend = try #require(http.requests.last)
        #expect(resend.url.path == "/auth/v1/resend")
        #expect(resend.json["email"] as? String == "me@example.com")
    }

    @Test func signInBeforeConfirmingOffersResendNotARedError() async throws {
        let http = StubHTTP { request in
            request.url.path.hasSuffix("/resend") ? AuthReply.error(429, code: "over_email_send_rate_limit") : AuthReply.error(400, code: "email_not_confirmed", message: "Email not confirmed")
        }
        let (account, _) = try model(http: http)
        await account.load()
        #expect(!(await account.signIn(email: " me@example.com ", password: "Correct horse 42!", captchaToken: "t")))
        #expect(account.error == nil)
        #expect(account.confirmation == .init(email: "me@example.com", reason: .needed))
        #expect(account.confirmation?.message == "Confirm your email first. Check your inbox for the link from Lekon or Supabase.")
        // A resend that fails says why and keeps the box, so Resend Email stays offered.
        #expect(!(await account.resendConfirmation(captchaToken: "t2")))
        #expect(account.error == AccountError.rateLimited.message)
        #expect(account.confirmation == .init(email: "me@example.com", reason: .needed))
        // Any other sign-in failure clears it.
        let (other, _) = try model(http: StubHTTP { _ in AuthReply.error(400, code: "invalid_credentials") })
        other.confirmation = .init(email: "me@example.com", reason: .sent)
        #expect(!(await other.signIn(email: "me@example.com", password: "x", captchaToken: "t")))
        #expect(other.confirmation == nil)
        #expect(other.error == AccountError.invalidCredentials.message)
    }

    @Test func aRefusedNewPasswordSendsNothing() async throws {
        let http = StubHTTP { _ in (200, Data("{}".utf8)) }
        let (account, _) = try model(stored: session, http: http, owner: Owner(passes: false))
        await account.load()
        #expect(!(await account.setPassword("Correct horse 42!")))
        #expect(account.error == AccountError.ownerCheckFailed("cancelled").message)
        #expect(http.requests.isEmpty)
    }

    @Test func signOutKeepingACopyDetachesAndKeepsTheTasks() async throws {
        let http = StubHTTP { _ in (204, Data()) }
        let store = try tempStore()
        try store.syncWriteAccount("acc-1")
        let (account, sessions) = try model(stored: session, http: http, store: store)
        await account.load()
        await account.signOut(.keep)
        #expect(account.state == .signedOut)
        #expect(try sessions.load() == nil)
        #expect(try SyncReplica(store: store).accountId() == nil)
        #expect(try store.list().items.map(\.title) == ["Call the bank"])
        #expect(account.status == "Signed out. Your tasks stay on this Mac.")
        #expect(http.requests.map(\.url.path) == ["/auth/v1/logout"])
    }

    @Test func deleteAccountDeletesItOnTheServerAndKeepsADetachedCopy() async throws {
        let http = StubHTTP { request in
            request.url.path.hasSuffix("/token") ? AuthReply.session(id: me.id) : (200, Data(#"{"deleted":true}"#.utf8))
        }
        let store = try tempStore()
        try store.syncWriteAccount(me.id)
        let (account, sessions) = try model(stored: session, http: http, store: store)
        await account.load()
        #expect(await account.deleteAccount(password: "Correct horse 42!", captchaToken: "t"))
        #expect(http.requests.map(\.url.path) == ["/auth/v1/token", "/functions/v1/delete-account"])
        #expect(account.state == .signedOut)
        #expect(try sessions.load() == nil)
        #expect(try SyncReplica(store: store).accountId() == nil, "the tasks here belong to no account any more")
        #expect(try store.list().items.map(\.title) == ["Call the bank"])
        #expect(account.status == AccountText.deleted && account.error == nil)
    }

    @Test func aWrongPasswordDeletesNothing() async throws {
        let http = StubHTTP { _ in AuthReply.error(400, code: "invalid_credentials") }
        let store = try tempStore()
        try store.syncWriteAccount(me.id)
        let (account, sessions) = try model(stored: session, http: http, store: store)
        await account.load()
        #expect(!(await account.deleteAccount(password: "wrong password 1", captchaToken: "t")))
        #expect(account.error == AccountError.invalidCredentials.message)
        #expect(account.state == .signedIn(me))
        #expect(try sessions.load() == session)
        #expect(try SyncReplica(store: store).accountId() == me.id)
        #expect(!http.requests.contains { $0.url.path.contains("functions") })
    }

    @Test func removeIsNeitherOfferedNorDoneForTasksNotInTheAccount() async throws {
        let http = StubHTTP { _ in (204, Data()) }
        // Never signed in to sync (phase 4 never sets account_id), then in an account with an edit not yet pushed.
        let neverSynced = try tempStore()
        let unpushed = try tempStore()
        try unpushed.syncWriteAccount("acc-1")
        for store in [neverSynced, unpushed] {
            let (account, sessions) = try model(stored: session, http: http, store: store)
            await account.load()
            await account.checkRemoval()
            #expect(!account.removalOffered)
            await account.signOut(.remove)
            #expect(account.state == .signedIn(me), "refused before signing out")
            #expect(try sessions.load() != nil)
            #expect(account.error != nil)
            #expect(try store.list().items.map(\.title) == ["Call the bank"])
        }
        #expect(http.requests.isEmpty)
        #expect(!AccountModel.signOutMessage(removalOffered: false).contains("Remove"))
        #expect(AccountModel.signOutMessage(removalOffered: true).contains("already in your account"))
    }

    @Test func aRemoveThatFailsAfterSignOutKeepsADetachedCopy() async throws {
        let store = try tempStore()
        try store.syncWriteAccount("acc-1")
        try store.syncWrite { try $0.execute(sql: "UPDATE sync_clocks SET dirty = 0") }
        // While the sign-out call is out, the MCP helper captures a task, so the file is no longer all in the account when Remove runs.
        let http = StubHTTP { _ in
            _ = try? store.capture(Capture(title: "Captured during sign-out"))
            return (204, Data())
        }
        let (account, sessions) = try model(stored: session, http: http, store: store)
        var reloaded = false
        account.didChangeStore = { reloaded = true }
        await account.load()
        await account.checkRemoval()
        #expect(account.removalOffered)
        await account.signOut(.remove)
        #expect(account.state == .signedOut)
        #expect(try sessions.load() == nil)
        #expect(!account.busy)
        #expect(!reloaded)
        #expect(try SyncReplica(store: store).accountId() == nil, "detached, like Keep a Copy")
        #expect(Set(try store.list().items.map(\.title)) == ["Call the bank", "Captured during sign-out"])
        #expect(account.error?.contains("local copy that no longer belongs to the account") == true)
        #expect(account.error?.contains("try again") == false)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.syncDatabaseURL.deletingLastPathComponent().path).filter { $0.hasPrefix("Lekon-before-") }
        #expect(leftovers.isEmpty)
    }

    @Test func signOutRemovingBacksUpEmptiesAndReloads() async throws {
        let http = StubHTTP { _ in (0, Data()) }   // offline: the session is forgotten anyway
        let store = try tempStore()
        // Every row already in the account: first sign-in done (phase 5) and nothing left to push.
        try store.syncWriteAccount("acc-1")
        try store.syncWrite { try $0.execute(sql: "UPDATE sync_clocks SET dirty = 0") }
        let (account, sessions) = try model(stored: session, http: http, store: store)
        var reloaded = false
        account.didChangeStore = { reloaded = true }
        await account.load()
        await account.checkRemoval()
        #expect(account.removalOffered)
        await account.signOut(.remove)
        #expect(account.state == .signedOut)
        #expect(try sessions.load() == nil)
        #expect(try store.list().items.isEmpty)
        #expect(reloaded)
        let backups = try FileManager.default.contentsOfDirectory(atPath: store.syncDatabaseURL.deletingLastPathComponent().path).filter { $0.hasPrefix("Lekon-before-sign-out-") }
        #expect(backups.count == 1)
        #expect(account.status?.contains(backups[0]) == true)
    }
}

extension LekonStore {
    func syncWriteAccount(_ id: String) throws {
        try syncWrite { try $0.execute(sql: "UPDATE sync_state SET account_id = ? WHERE id = 1", arguments: [id]) }
    }
}

/// Renders each Account state offscreen, light and dark, when LEKON_ACCOUNT_SCREENSHOTS names a folder. No window is shown or activated.
@MainActor
@Suite struct AccountScreenshots {
    @Test func renderEveryState() async throws {
        guard let folder = ProcessInfo.processInfo.environment["LEKON_ACCOUNT_SCREENSHOTS"], !folder.isEmpty else { return }
        let directory = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let http = StubHTTP()
        let (unconfigured, _) = try model(configuration: nil, http: http)
        let (signedOut, _) = try model(http: http)
        let (signedIn, _) = try model(stored: session, http: http)
        let (failed, _) = try model(http: http)
        for account in [unconfigured, signedOut, signedIn, failed] { await account.load() }
        failed.error = AccountError.invalidCredentials.message
        let (afterSignOut, _) = try model(http: http)
        await afterSignOut.load()
        afterSignOut.status = "Signed out. Your tasks stay on this Mac."
        let (deleted, _) = try model(http: http)
        await deleted.load()
        deleted.status = AccountText.deleted
        let (sent, _) = try model(http: http)
        await sent.load()
        sent.confirmation = .init(email: "me@example.com", reason: .sent)
        let (needed, _) = try model(http: http)
        await needed.load()
        needed.confirmation = .init(email: "me@example.com", reason: .needed)
        let (resent, _) = try model(http: http)
        await resent.load()
        resent.confirmation = .init(email: "me@example.com", reason: .resent)
        var shots: [(String, AnyView, CGSize)] = [
            ("1-unavailable", AnyView(AccountSettingsView(model: unconfigured)), CGSize(width: 520, height: 300)),
            ("2-sign-in", AnyView(AccountSettingsView(model: signedOut, email: "me@example.com")), CGSize(width: 520, height: 760)),
            ("3-sign-in-error", AnyView(AccountSettingsView(model: failed, email: "me@example.com")), CGSize(width: 520, height: 780)),
            ("4-create-account", AnyView(AccountSettingsView(model: signedOut, mode: .create, email: "me@example.com", noticeAccepted: true)), CGSize(width: 520, height: 980)),
            ("3b-confirm-email-sent", AnyView(AccountSettingsView(model: sent, email: "me@example.com")), CGSize(width: 520, height: 860)),
            ("3c-confirm-email-needed", AnyView(AccountSettingsView(model: needed, email: "me@example.com", password: "Correct horse 42!")), CGSize(width: 520, height: 860)),
            ("3d-confirm-email-resent", AnyView(AccountSettingsView(model: resent, email: "me@example.com")), CGSize(width: 520, height: 860)),
            ("4b-create-account-rule-met", AnyView(AccountSettingsView(model: signedOut, mode: .create, email: "me@example.com", password: "Correct horse 42!", confirmation: "Correct horse", noticeAccepted: true)), CGSize(width: 520, height: 1000)),
            ("5-signed-in", AnyView(AccountSettingsView(model: signedIn)), CGSize(width: 520, height: 820)),
            ("6-new-password", AnyView(AccountSettingsView(model: signedIn, settingPassword: true)), CGSize(width: 520, height: 900)),
            ("7-signed-out-kept", AnyView(AccountSettingsView(model: afterSignOut)), CGSize(width: 520, height: 780)),
            ("9-delete-account", AnyView(AccountSettingsView(model: signedIn, deletingAccount: true, deletePassword: "secret")), CGSize(width: 520, height: 1000)),
            ("9b-account-deleted", AnyView(AccountSettingsView(model: deleted)), CGSize(width: 520, height: 780)),
            ("8-turnstile-failed", AnyView(TurnstileSheet(purpose: "create your account", completion: { _ in }, failure: .unavailable)), CGSize(width: 380, height: 280)),
        ]
        // Phase 5: the sync states, each on a signed-in model whose loop is stopped, so nothing changes while it renders.
        let now = Date()
        let held = [HeldChange(key: SyncKey("tasks", "1"), title: "Task “" + String(repeating: "Plan the garden ", count: 6) + "”", reason: "Its title is longer than sync allows (1000 characters). Shorten it, and sync sends it."),
                    HeldChange(key: SyncKey("task_contexts", "1|2"), title: "Context “phone” on “Plan the garden…”", reason: "It needs task “Plan the garden…” that is held back too.")]
        let states: [(String, SyncStatus?, SyncController.Setup, String?)] = [
            ("10-sync-up-to-date", SyncStatus(phase: .upToDate, lastSynced: now), .none, nil),
            ("11-sync-syncing", SyncStatus(phase: .syncing, lastSynced: now.addingTimeInterval(-300), pending: 3), .none, nil),
            ("12-sync-offline", SyncStatus(phase: .offline, lastSynced: now.addingTimeInterval(-3600), pending: 2), .none, nil),
            ("13-sync-server-asleep", SyncStatus(phase: .serverAsleep, lastSynced: now.addingTimeInterval(-86400), pending: 1), .none, nil),
            ("14-sync-busy", SyncStatus(phase: .waiting(until: now.addingTimeInterval(8), reason: .busy), lastSynced: now, pending: 1), .none, nil),
            ("15b-sync-local-changes", SyncStatus(phase: .waiting(until: now.addingTimeInterval(8), reason: .localChanges), lastSynced: now, pending: 1), .none, nil),
            ("15-sync-rate-limited", SyncStatus(phase: .waiting(until: now.addingTimeInterval(40), reason: .rateLimited), lastSynced: now, pending: 12), .none, nil),
            ("16-sync-paused-beta-ended", SyncStatus(phase: .notEntitled(betaEnded: true), lastSynced: now, pending: 4), .none, nil),
            ("17-sync-paused-subscription", SyncStatus(phase: .notEntitled(betaEnded: false), lastSynced: now, pending: 4), .none, nil),
            ("18-sync-server-full", SyncStatus(phase: .databaseFull, lastSynced: now, pending: 2), .none, nil),
            ("19-sync-clock-wrong", SyncStatus(phase: .clockSkew(offset: 720), lastSynced: now.addingTimeInterval(-600), pending: 1, clockOffset: 720), .none, nil),
            ("20-sync-stuck", SyncStatus(phase: .stuck("Lekon could not apply the changes from your account, even after fetching them all again (A pulled change refers to tasks/…, which this Mac does not have. Nothing was applied.). Your tasks on this Mac are unchanged and keep working. Choose Sync Now to try again."), lastSynced: now.addingTimeInterval(-7200)), .none, nil),
            ("21-sync-held-back", SyncStatus(phase: .upToDate, lastSynced: now, pending: 2, held: held), .none, nil),
            ("22-sync-too-many-contexts", SyncStatus(phase: .upToDate, lastSynced: now, pending: 1001, held: [HeldChange(key: SyncKey("contexts", "c"), title: "Context “desk 1001”", reason: SyncText.tooManyContexts)]), .none, nil),
            ("23-sync-suggestions-moved", SyncStatus(phase: .upToDate, lastSynced: now), .none, "Suggestions moved to MacBook Air. Turn them on here to move them back."),
            ("24-first-sign-in-merge", nil, .askMerge, nil),
            ("25-first-sign-in-other-account", nil, .otherAccount, nil),
            ("26-first-sign-in-confirm-add", nil, .confirmAdd, nil),
            ("27-first-sign-in-checking", nil, .checking, nil),
            ("28-first-sign-in-failed", nil, .failed("Lekon could not reach the sync server. Check the network, then try again."), nil),
        ]
        for (name, status, setup, note) in states {
            let account = try await syncingModel()
            account.sync?.preview(status: status, setup: setup, note: note)
            shots.append((name, AnyView(AccountSettingsView(model: account)), CGSize(width: 520, height: 1000)))
        }
        // Settings → Account's sync switch turned off, signed out and signed in.
        let offDefaults = UserDefaults(suiteName: "lekon-shots-off-\(UUID().uuidString)")!
        offDefaults.syncEnabled = false
        let offSignedOut = AccountModel(session: AccountSession(configuration: remote, store: MemorySessionStore(), http: http.session), replica: { SyncReplica(store: try tempStore()) },
                                        defaults: offDefaults)
        await offSignedOut.load()
        shots.append(("29-sync-off-signed-out", AnyView(AccountSettingsView(model: offSignedOut)), CGSize(width: 520, height: 560)))
        let offSignedIn = try await syncingModel()
        await offSignedIn.setSyncEnabled(false)
        shots.append(("30-sync-off-signed-in", AnyView(AccountSettingsView(model: offSignedIn)), CGSize(width: 520, height: 1000)))
        for (name, view, size) in shots {
            for dark in [false, true] {
                let data = try render(view, size: size, dark: dark)
                try data.write(to: directory.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            }
        }
    }

    /// A signed-in model with a sync controller whose server is unreachable, its loop stopped.
    private func syncingModel() async throws -> AccountModel {
        let store = try tempStore()
        try store.syncWriteAccount(me.id)
        let session = AccountSession(configuration: remote, store: MemorySessionStore(session))
        let sync = SyncController(configuration: remote, session: session, replica: { SyncReplica(store: store) }, service: { _, _, _ in Unreachable() }, pollInterval: 3600,
                                  defaults: UserDefaults(suiteName: "lekon-shots-\(UUID().uuidString)")!)
        let account = AccountModel(session: session, replica: { SyncReplica(store: store) }, sync: sync)
        await account.load()
        await sync.stop()
        return account
    }

    private func render(_ view: AnyView, size: CGSize, dark: Bool) throws -> Data {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)))
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        window.close()
        return try #require(rep.representation(using: .png, properties: [:]))
    }
}

/// A sync server that never answers.
private struct Unreachable: SyncService {
    func push(_ body: Data) async throws -> PushAnswer { throw SyncTransportError.offline("offline") }
    func pull(after cursor: Int64, maxRows: Int) async throws -> PullAnswer { throw SyncTransportError.offline("offline") }
    func devices() async throws -> [DeviceRecord] { throw SyncTransportError.offline("offline") }
    func save(device: DeviceRecord) async throws { throw SyncTransportError.offline("offline") }
    func setSuggestions(device id: String, on: Bool) async throws { throw SyncTransportError.offline("offline") }
    func deleteDevice(_ id: String) async throws { throw SyncTransportError.offline("offline") }
    func entitlement() async throws -> Entitlement? { nil }
}
