import Foundation
import AppKit
import SwiftUI
import Testing
@testable import LekonAccount
@_spi(Sync) import LekonCore
import LekonSync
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
        #expect(!(await account.signIn(email: "me@example.com", password: "correct horse 42", captchaToken: "t")))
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
        #expect(account.problem(email: "me@example.com", password: "correct horse 42", signingUp: true, noticeAccepted: false) == AccountError.noticeNotAccepted.message)
        #expect(!(await account.signUp(email: "me@example.com", password: "correct horse 42", noticeAccepted: false, captchaToken: "t")))
        #expect(account.needsCaptcha)
        #expect(!(await account.signUp(email: "me@example.com", password: "correct horse 42", noticeAccepted: true, captchaToken: nil)))
        #expect(http.requests.isEmpty)
        #expect(await account.signUp(email: "me@example.com", password: "correct horse 42", noticeAccepted: true, captchaToken: "turnstile-token"))
        #expect((http.requests.first?.json["gotrue_meta_security"] as? [String: String])?["captcha_token"] == "turnstile-token")
        #expect(account.state == .signedIn(me))
        #expect(try sessions.load() != nil)
    }

    @Test func aRefusedNewPasswordSendsNothing() async throws {
        let http = StubHTTP { _ in (200, Data("{}".utf8)) }
        let (account, _) = try model(stored: session, http: http, owner: Owner(passes: false))
        await account.load()
        #expect(!(await account.setPassword("correct horse 42")))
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
        let shots: [(String, AnyView, CGSize)] = [
            ("1-unavailable", AnyView(AccountSettingsView(model: unconfigured)), CGSize(width: 520, height: 300)),
            ("2-sign-in", AnyView(AccountSettingsView(model: signedOut, email: "me@example.com")), CGSize(width: 520, height: 760)),
            ("3-sign-in-error", AnyView(AccountSettingsView(model: failed, email: "me@example.com")), CGSize(width: 520, height: 780)),
            ("4-create-account", AnyView(AccountSettingsView(model: signedOut, mode: .create, email: "me@example.com", noticeAccepted: true)), CGSize(width: 520, height: 980)),
            ("5-signed-in", AnyView(AccountSettingsView(model: signedIn)), CGSize(width: 520, height: 820)),
            ("6-new-password", AnyView(AccountSettingsView(model: signedIn, settingPassword: true)), CGSize(width: 520, height: 900)),
            ("7-signed-out-kept", AnyView(AccountSettingsView(model: afterSignOut)), CGSize(width: 520, height: 780)),
            ("8-turnstile-failed", AnyView(TurnstileSheet(purpose: "create your account", completion: { _ in }, failure: .unavailable)), CGSize(width: 380, height: 280)),
        ]
        for (name, view, size) in shots {
            for dark in [false, true] {
                let data = try render(view, size: size, dark: dark)
                try data.write(to: directory.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            }
        }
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
