import SwiftUI
import AppKit
import UniformTypeIdentifiers
import LekonCore
import LekonAgent

/// Whether this Mac can file feedback. The button exists only while `gh` is installed and signed in; otherwise Lekon shows nothing about it.
@MainActor
final class FeedbackAvailability: ObservableObject {
    @Published private(set) var github: GitHubCLI?
    private var checking = false

    /// Rechecked whenever Lekon comes forward, so signing in to `gh` shows the button without a relaunch.
    func refresh() {
        guard !checking else { return }
        checking = true
        Task {
            github = await GitHubCLI.connected()
            checking = false
        }
    }
}

/// What Lekon knows about the moment the user opened the form.
struct FeedbackSnapshot {
    var screen: String
    var facts: [FeedbackReport.Fact]
    var screenshot: Data?

    @MainActor static func capture(model: AppModel, screen: String, window: NSWindow?) -> FeedbackSnapshot {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info["CFBundleVersion"] as? String ?? "unknown"
        let counts = TaskStatus.allCases.map { status in "\(status.rawValue) \(model.tasks.count { $0.status == status })" }.joined(separator: ", ")
        let suggestions = SuggestionsPreferences.load()
        let defaults = InstanceScope.current.defaults
        var facts: [FeedbackReport.Fact] = [
            .init(name: "Lekon", value: "\(version) (\(build))"),
            .init(name: "macOS", value: ProcessInfo.processInfo.operatingSystemVersionString),
            .init(name: "Mac", value: Self.hardware()),
            .init(name: "Screen", value: screen),
            .init(name: "Tasks", value: counts),
            .init(name: "Projects", value: "\(model.projects.count)"),
            .init(name: "Contexts", value: "\(model.contexts.count)"),
            .init(name: "Suggestions", value: suggestions.choice == .off ? "Off" : "\(suggestions.choice.label): \(describe(model.suggestions.availability))"),
            .init(name: "Today chip", value: defaults.object(forKey: "showTodayChip") as? Bool ?? true ? defaults.string(forKey: "todayChipStyle") ?? "notch" : "hidden"),
        ]
        if let error = model.error { facts.append(.init(name: "Error on screen", value: error)) }
        facts = facts.map { .init(name: $0.name, value: FeedbackRedaction.redact($0.value)) }
        return FeedbackSnapshot(screen: screen, facts: facts, screenshot: window?.feedbackSnapshot())
    }

    private static func describe(_ availability: AgentAvailability?) -> String {
        switch availability {
        case nil: "starting"
        case .ready(_, let version)?: "ready, version \(version)"
        case .notInstalled?: "not installed"
        case .notSignedIn?: "not signed in"
        case .unsupportedVersion(let version)?: "unsupported version \(version)"
        case .failed(let message)?: "failed: \(message)"
        }
    }

    private static func hardware() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return String(decoding: model.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

struct FeedbackView: View {
    private enum Phase: Equatable {
        case editing
        case sending(String)
        case sent(URL)
        case failed(String)
    }

    let github: GitHubCLI
    let snapshot: FeedbackSnapshot
    let close: () -> Void
    @State private var title = ""
    @State private var details = ""
    @State private var screenshot: Data?
    @State private var logs: [String] = []
    @State private var phase = Phase.editing
    @State private var choosingImage = false

    init(github: GitHubCLI, snapshot: FeedbackSnapshot, close: @escaping () -> Void) {
        self.github = github
        self.snapshot = snapshot
        self.close = close
        _screenshot = State(initialValue: github.git == nil ? nil : snapshot.screenshot)
    }

    private var report: FeedbackReport {
        FeedbackReport(title: title.trimmingCharacters(in: .whitespacesAndNewlines), details: details, facts: snapshot.facts, logs: logs)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Send Feedback").font(.title2.bold())
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 14) {
                    TextField("Title", text: $title).textFieldStyle(.roundedBorder).accessibilityIdentifier("feedback.title")
                    TextEditor(text: $details)
                        .font(.body)
                        .frame(height: 140)
                        .overlay(alignment: .topLeading) {
                            if details.isEmpty { Text("What happened, and what did you expect?").foregroundStyle(.tertiary).padding(.leading, 5).allowsHitTesting(false) }
                        }
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.3)))
                        .accessibilityIdentifier("feedback.details")
                    if github.git != nil { screenshotRow }
                }
                .frame(width: 340)
                VStack(alignment: .leading, spacing: 6) {
                    Text("What will be sent").font(.headline)
                    ScrollView {
                        Text(report.body(screenshot: screenshot == nil ? nil : "<the screenshot's address, after upload>"))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                    .accessibilityIdentifier("feedback.preview")
                }
                .frame(width: 340, height: 310)
            }
            Text(destinationNote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            footer
        }
        .padding(24)
        .frame(width: 748)
        .task { logs = await Task.detached { LekonLog.recent().map(FeedbackRedaction.redact) }.value }
        .fileImporter(isPresented: $choosingImage, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let png = (try? Data(contentsOf: url))?.feedbackPNG() { screenshot = png }
        }
    }

    private var destinationNote: String {
        var note = "This opens a public issue on github.com/\(GitHubCLI.repository) from your GitHub account. Tokens, email addresses and your home folder's name are removed from the logs."
        if screenshot != nil { note += " The screenshot is uploaded to a secret gist on your account." }
        return note
    }

    private var screenshotRow: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if let screenshot, let image = NSImage(data: screenshot) {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    Text("No screenshot.\nDrop an image here.").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            .frame(width: 180, height: 118)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
            .onDrop(of: [.image, .fileURL], isTargeted: nil, perform: dropped)
            .accessibilityIdentifier("feedback.screenshot")
            VStack(alignment: .leading, spacing: 6) {
                Text("Screenshot").font(.headline)
                if snapshot.screenshot != nil {
                    Button("Use This Window") { screenshot = snapshot.screenshot }.disabled(screenshot == snapshot.screenshot)
                }
                Button("Choose Image…") { choosingImage = true }
                Button("Paste Image") { if let pasted = NSPasteboard.general.data(forType: .png) ?? NSPasteboard.general.data(forType: .tiff)?.feedbackPNG() { screenshot = pasted } }
                Button("Remove") { screenshot = nil }.disabled(screenshot == nil).accessibilityIdentifier("feedback.screenshot.remove")
            }.buttonStyle(.link)
        }
    }

    @ViewBuilder private var footer: some View {
        HStack {
            switch phase {
            case .editing: EmptyView()
            case .sending(let step): ProgressView().controlSize(.small); Text(step).foregroundStyle(.secondary)
            case .failed(let message): Text(message).foregroundStyle(.red).textSelection(.enabled).lineLimit(4)
            case .sent(let url): Label("Sent.", systemImage: "checkmark.circle").foregroundStyle(.green); Link("Open the issue", destination: url)
            }
            Spacer()
            if case .sent = phase {
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Send", action: send)
                    .keyboardShortcut(.defaultAction)
                    .disabled(report.title.isEmpty || isSending)
                    .accessibilityIdentifier("feedback.send")
            }
        }
    }

    private var isSending: Bool {
        if case .sending = phase { return true }
        return false
    }

    private func dropped(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        if provider.canLoadObject(ofClass: NSImage.self) {
            _ = provider.loadObject(ofClass: NSImage.self) { image, _ in
                let png = (image as? NSImage)?.tiffRepresentation?.feedbackPNG()
                Task { @MainActor in if let png { screenshot = png } }
            }
            return true
        }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            let png = url.flatMap { try? Data(contentsOf: $0) }?.feedbackPNG()
            Task { @MainActor in if let png { screenshot = png } }
        }
        return true
    }

    private func send() {
        let report = report, screenshot = screenshot, github = github
        Task {
            do {
                var address: String?
                if let screenshot {
                    phase = .sending("Uploading the screenshot…")
                    address = try await github.uploadScreenshot(screenshot).absoluteString
                }
                phase = .sending("Opening the issue…")
                let issue = try await github.createIssue(title: report.title, body: report.body(screenshot: address))
                LekonLog.app.notice("feedback: filed \(issue.absoluteString, privacy: .public)")
                phase = .sent(issue)
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }
}
