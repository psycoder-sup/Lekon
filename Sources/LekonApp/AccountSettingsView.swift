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
    @FocusState var focus: Field?

    enum Field: Hashable { case email, password }

    enum Mode: String, CaseIterable, Identifiable {
        case signIn = "Sign In", create = "Create Account"
        var id: String { rawValue }
    }

    enum CaptchaPurpose: String, Identifiable {
        case signIn = "sign you in", create = "create your account", delete = "delete your account", resend = "send the confirmation email again"
        var id: String { rawValue }
    }

    var body: some View {
        Form {
            switch model.state {
            case .unconfigured:
                unavailable
            case .signedOut where !model.syncEnabled:
                syncOff
                noticeSection(accepting: false)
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
        .onChange(of: mode) {
            // A message about the other form would only confuse this one; a pending confirmation stays, it is about the address.
            model.error = nil
            model.status = nil
        }
        .onChange(of: email) {
            if let pending = model.confirmation?.email, pending.caseInsensitiveCompare(email.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame {
                model.confirmation = nil
            }
        }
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

    /// The switch at the top of the sync section (sync.md, "Turning sync off"); not shown in a build without a sync server.
    private var syncSwitch: some View {
        Toggle("Sync this Mac", isOn: Binding(get: { model.syncEnabled }, set: { on in Task { await model.setSyncEnabled(on) } }))
            .disabled(model.busy)
            .accessibilityIdentifier("account.syncEnabled")
    }

    /// Signed out with sync off: no form, nothing to send.
    private var syncOff: some View {
        Section(AccountText.syncTitle) {
            syncSwitch
            Text(AccountText.syncOffSignedOut).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("account.syncOff")
            feedback
        }
    }

    @ViewBuilder private var signedOut: some View {
        Section(AccountText.syncTitle) {
            syncSwitch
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
                .focused($focus, equals: .email)
                .accessibilityIdentifier("account.email")
            SecureField("Password", text: $password)
                .textContentType(mode == .create ? .newPassword : .password)
                .focused($focus, equals: .password)
                .accessibilityIdentifier("account.password")
            if mode == .create {
                SecureField("Confirm password", text: $confirmation)
                    .textContentType(.newPassword)
                    .accessibilityIdentifier("account.password.confirm")
                passwordHint
            }
        }
    }

    /// The rule, ticked once the password meets it, and a note while the two passwords differ.
    private var passwordHint: some View {
        let met = PasswordRule.accepts(password)
        return VStack(alignment: .leading, spacing: 4) {
            Label(PasswordRule.description, systemImage: met ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(met ? Theme.accentText : Theme.inkSoft)
                .accessibilityIdentifier("account.password.rule")
            if !confirmation.isEmpty, confirmation != password {
                Label("The two passwords are different.", systemImage: "xmark.circle")
                    .foregroundStyle(Theme.inkSoft)
                    .accessibilityIdentifier("account.password.mismatch")
            }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Confirm email is on and this address has not followed its link: calm, with the next step and Resend Email.
    @ViewBuilder private var confirmationBox: some View {
        if let pending = model.confirmation {
            VStack(alignment: .leading, spacing: 10) {
                Label {
                    Text(pending.message).foregroundStyle(Theme.ink).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("account.confirmation")
                } icon: {
                    Image(systemName: "envelope.badge").foregroundStyle(Theme.accentText)
                }
                HStack {
                    Spacer()
                    Button("Resend Email") { resend() }
                        .disabled(model.busy)
                        .accessibilityIdentifier("account.confirmation.resend")
                    if mode == .create {
                        Button("Go to Sign In") { showSignIn() }
                            .accessibilityIdentifier("account.confirmation.signIn")
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.accentSoft.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.accentLine))
        }
    }

    /// For Create Account, below the notice, so the button comes after the box that accepts it.
    private var signedOutActions: some View {
        Section {
            confirmationBox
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
            syncSwitch
            LabeledContent("Account") { Text(user.email).textSelection(.enabled).accessibilityIdentifier("account.email.signedIn") }
            LabeledContent("Status") {
                Text(model.syncEnabled ? "Signed in" : "Signed in, sync off").foregroundStyle(model.syncEnabled ? Theme.accentText : Theme.inkSoft)
                    .accessibilityIdentifier("account.status")
            }
            if !model.syncEnabled {
                Text(AccountText.syncOffSignedIn).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("account.syncOff")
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
        if model.syncEnabled, let sync = model.sync { SyncSection(sync: sync, cancel: { Task { await model.cancelFirstSignIn() } }) }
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
        case .resend: await model.resendConfirmation(captchaToken: token)
        }
        switch purpose {
        case .delete:
            if done { resetDelete() }
        case .resend:
            break
        case .create where done && model.confirmation != nil:
            // Made, but waiting on its link: the next step is Sign In with the same address once it is confirmed.
            showSignIn()
        case .create, .signIn:
            if done {
                password = ""
                confirmation = ""
            } else if model.confirmation == nil {
                focus = .password
            }
        }
    }

    private func showSignIn() {
        mode = .signIn
        password = ""
        confirmation = ""
        focus = .password
    }

    private func resend() {
        if model.needsCaptcha { captcha = .resend } else { Task { await submit(.resend, token: nil) } }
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
