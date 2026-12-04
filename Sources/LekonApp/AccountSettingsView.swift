import SwiftUI
import LekonAccount

/// Settings → Account: "Sync (beta)" (docs/design/sync.md §4 and §8): sign-in and sign-out, first sign-in's question, and the sync status.
struct AccountSettingsView: View {
    @ObservedObject var model: AccountModel
    @State var mode: Mode = .signIn
    @State var email = ""
    @State var password = ""
    @State var confirmation = ""
    @State var noticeAccepted = false
    @State var settingPassword = false
    @State var newPassword = ""
    @State var newConfirmation = ""
    @State var captcha: CaptchaPurpose?
    @State var askingSignOut = false
    @State var deletingAccount = false
    @State var deletePassword = ""
    @State var confirmingDelete = false

    enum Mode: String, CaseIterable, Identifiable {
        case signIn = "Sign In", create = "Create Account"
        var id: String { rawValue }
    }

    enum CaptchaPurpose: String, Identifiable {
        case signIn = "sign you in", create = "create your account", delete = "delete your account"
        var id: String { rawValue }
    }

    var body: some View {
        Form {
            switch model.state {
            case .unconfigured:
                unavailable
            case .signedOut where mode == .create:
                signedOut
                noticeSection(accepting: true)
                signedOutActions
            case .signedOut:
                signedOut
                signedOutActions
                noticeSection(accepting: false)
            case .signedIn(let user):
                signedIn(user)
                noticeSection(accepting: false)
            }
        }
        .formStyle(.grouped)
        .tint(Theme.accentFill)
        .task { await model.load() }
        .sheet(item: $captcha) { purpose in
            TurnstileSheet(purpose: purpose.rawValue) { token in
                captcha = nil
                guard let token else { return }
                Task { await submit(purpose, token: token) }
            }
        }
        .alert("Sign out of Lekon sync?", isPresented: $askingSignOut) {
            Button("Keep a Copy on This Mac") { Task { await model.signOut(.keep) } }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("account.signOut.keep")
            if model.removalOffered {
                Button("Remove from This Mac", role: .destructive) { Task { await model.signOut(.remove) } }
                    .accessibilityIdentifier("account.signOut.remove")
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(AccountModel.signOutMessage(removalOffered: model.removalOffered))
        }
        .alert(AccountText.deleteQuestion, isPresented: $confirmingDelete) {
            Button("Delete Account", role: .destructive) {
                if model.needsCaptcha { captcha = .delete } else { Task { await submit(.delete, token: nil) } }
            }
            .accessibilityIdentifier("account.delete.confirm")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(AccountText.deleteWarning)
        }
    }

    // MARK: States

    private var unavailable: some View {
        Section(AccountText.syncTitle) {
            Text(AccountText.unavailable).font(.headline).foregroundStyle(Theme.ink).accessibilityIdentifier("account.unavailable")
            Text(AccountText.unavailableDetail).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var signedOut: some View {
        Section(AccountText.syncTitle) {
            Text("Sync copies your tasks to your other devices through a Lekon account. Lekon works fully on this Mac without one.")
                .foregroundStyle(.secondary)
            Picker("", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("account.mode")
            TextField("Email", text: $email, prompt: Text("you@example.com"))
                .textContentType(.username)
                .accessibilityIdentifier("account.email")
            SecureField("Password", text: $password)
                .textContentType(mode == .create ? .newPassword : .password)
                .accessibilityIdentifier("account.password")
            if mode == .create {
                SecureField("Confirm password", text: $confirmation)
                    .textContentType(.newPassword)
                    .accessibilityIdentifier("account.password.confirm")
                Text(PasswordRule.description).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// For Create Account, below the notice, so the button comes after the box that accepts it.
    private var signedOutActions: some View {
        Section {
            feedback
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(mode == .create ? "Create Account" : "Sign In") { start(mode == .create ? .create : .signIn) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.busy || email.isEmpty || password.isEmpty || (mode == .create && !noticeAccepted))
                    .accessibilityIdentifier("account.submit")
            }
        }
    }

    @ViewBuilder private func signedIn(_ user: AccountUser) -> some View {
        Section(AccountText.syncTitle) {
            LabeledContent("Account") { Text(user.email).textSelection(.enabled).accessibilityIdentifier("account.email.signedIn") }
            LabeledContent("Status") {
                Text("Signed in").foregroundStyle(Theme.accentText).accessibilityIdentifier("account.status")
            }
            feedback
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Sign Out…") {
                    Task {
                        await model.checkRemoval()
                        askingSignOut = true
                    }
                }
                    .disabled(model.busy)
                    .accessibilityIdentifier("account.signOut")
            }
        }
        if let sync = model.sync { SyncSection(sync: sync, cancel: { Task { await model.cancelFirstSignIn() } }) }
        passwordSection
        deleteSection
    }

    @ViewBuilder private var deleteSection: some View {
        Section("Delete Account") {
            if deletingAccount {
                Text(AccountText.deleteDetail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                SecureField("Password", text: $deletePassword)
                    .textContentType(.password)
                    .accessibilityIdentifier("account.delete.password")
                HStack {
                    if model.busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Cancel") { resetDelete() }
                    Button("Delete Account…", role: .destructive) { model.error = nil; confirmingDelete = true }
                        .disabled(model.busy || deletePassword.isEmpty)
                        .accessibilityIdentifier("account.delete.submit")
                }
            } else {
                Text(AccountText.deleteSummary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Delete Account…", role: .destructive) { deletingAccount = true; model.status = nil; model.error = nil }
                        .disabled(model.busy)
                        .accessibilityIdentifier("account.delete.start")
                }
            }
        }
    }

    @ViewBuilder private var passwordSection: some View {
        Section("Password") {
            if settingPassword {
                SecureField("New password", text: $newPassword)
                    .textContentType(.newPassword)
                    .accessibilityIdentifier("account.newPassword")
                SecureField("Confirm new password", text: $newConfirmation)
                    .textContentType(.newPassword)
                    .accessibilityIdentifier("account.newPassword.confirm")
                Text("\(PasswordRule.description) Your Mac asks for Touch ID or its login password first. Other devices stay signed in.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Cancel") { resetNewPassword() }
                    Button("Set Password") { setPassword() }
                        .disabled(model.busy || newPassword.isEmpty)
                        .accessibilityIdentifier("account.newPassword.set")
                }
            } else {
                Text("There is no password reset by email yet. While you are signed in here, you can set a new password without the old one.")
                    .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Set a New Password…") { settingPassword = true; model.status = nil; model.error = nil }
                        .accessibilityIdentifier("account.newPassword.start")
                }
            }
        }
    }

    private func noticeSection(accepting: Bool) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text(AccountText.noticeTitle).font(.headline).foregroundStyle(Theme.ink)
                ForEach(AccountText.noticeParagraphs, id: \.self) { paragraph in
                    Text(LocalizedStringKey(paragraph)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                }
                if accepting {
                    ForEach(AccountText.signUpPoints, id: \.self) { point in
                        Label(point, systemImage: "exclamationmark.circle").foregroundStyle(Theme.accentText).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line))
            .accessibilityIdentifier("account.notice")
            if accepting {
                Toggle(AccountText.acceptNotice, isOn: $noticeAccepted)
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("account.notice.accept")
            }
            HStack(spacing: 16) {
                Link("Privacy Policy", destination: AccountText.privacyURL).accessibilityIdentifier("account.privacy")
                Link("Terms", destination: AccountText.termsURL).accessibilityIdentifier("account.terms")
            }
            .foregroundStyle(Theme.accentText)
        }
    }

    @ViewBuilder private var feedback: some View {
        if let error = model.error {
            Text(error).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("account.error")
        } else if let status = model.status {
            Text(status).foregroundStyle(Theme.inkSoft).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("account.message")
        }
    }

    // MARK: Actions

    private func start(_ purpose: CaptchaPurpose) {
        let creating = purpose == .create
        if let problem = model.problem(email: email, password: password, signingUp: creating, noticeAccepted: noticeAccepted) {
            model.error = problem
            return
        }
        if creating, password != confirmation {
            model.error = "The two passwords are different."
            return
        }
        model.error = nil
        if model.needsCaptcha { captcha = purpose } else { Task { await submit(purpose, token: nil) } }
    }

    private func submit(_ purpose: CaptchaPurpose, token: String?) async {
        let done = switch purpose {
        case .create: await model.signUp(email: email, password: password, noticeAccepted: noticeAccepted, captchaToken: token)
        case .signIn: await model.signIn(email: email, password: password, captchaToken: token)
        case .delete: await model.deleteAccount(password: deletePassword, captchaToken: token)
        }
        if purpose == .delete {
            if done { resetDelete() }
            return
        }
        if done {
            password = ""
            confirmation = ""
        }
    }

    private func setPassword() {
        guard newPassword == newConfirmation else {
            model.error = "The two passwords are different."
            return
        }
        Task {
            if await model.setPassword(newPassword) { resetNewPassword(keepStatus: true) }
        }
    }

    private func resetDelete() {
        deletingAccount = false
        deletePassword = ""
    }

    private func resetNewPassword(keepStatus: Bool = false) {
        settingPassword = false
        newPassword = ""
        newConfirmation = ""
        if !keepStatus { model.error = nil }
    }
}
