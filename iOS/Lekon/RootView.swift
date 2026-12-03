import SwiftUI
import LekonCore
import LekonMobile

enum AppTab: Hashable { case today, inbox, lists, projects }

/// Which tab is showing, each tab's navigation stack, and whether quick capture is open. Shared so a Home Screen quick action can reach it.
@MainActor @Observable
final class Navigator {
    static let shared = Navigator()
    var tab: AppTab = .today
    var capturing = false
    var bucket: TaskStatus = .nextAction
    var paths: [AppTab: [Route]] = [.today: [], .inbox: [], .lists: [], .projects: []]

    func path(_ tab: AppTab) -> Binding<[Route]> {
        Binding(get: { self.paths[tab] ?? [] }, set: { self.paths[tab] = $0 })
    }
}

struct RootView: View {
    @Environment(LekonModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var navigator = Navigator.shared

    var body: some View {
        @Bindable var navigator = navigator
        @Bindable var model = model
        TabView(selection: $navigator.tab) {
            Tab("Today", systemImage: "sun.max", value: AppTab.today) {
                stack(.today) { TodayView() }
            }
            .badge(model.remainingToday)
            Tab("Inbox", systemImage: "tray", value: AppTab.inbox) {
                stack(.inbox) { InboxView() }
            }
            .badge(model.inbox.count)
            Tab("Lists", systemImage: "list.bullet", value: AppTab.lists) {
                stack(.lists) { ListsView(bucket: $navigator.bucket) }
            }
            Tab("Projects", systemImage: "folder", value: AppTab.projects) {
                stack(.projects) { ProjectsView() }
            }
        }
        .tint(Theme.accentFill)
        .sheet(isPresented: $navigator.capturing) { CaptureSheet() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { model.reload() } }
        // The day rolls over at midnight or when the time zone changes, and Today, carried tasks and skips all depend on the day.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in model.reload() }
    }

    private func stack<Content: View>(_ tab: AppTab, @ViewBuilder content: () -> Content) -> some View {
        NavigationStack(path: navigator.path(tab)) {
            content()
                .lekonRoutes()
                .overlay(alignment: .top) {
                    if let error = model.error { ErrorBanner(message: error) { model.error = nil }.padding(.top, 6) }
                }
                // The button floats over the list; the extra bottom margin lets the last row, and its trailing pill, scroll fully above it.
                .contentMargins(.bottom, CaptureButton.clearance, for: .scrollContent)
                .overlay(alignment: .bottomTrailing) {
                    if navigator.paths[tab]?.isEmpty ?? true { CaptureButton().padding(.trailing, 20).padding(.bottom, 12) }
                }
        }
    }
}

/// The round terracotta + that opens quick capture from every list.
struct CaptureButton: View {
    /// The button's height, its bottom padding, and a gap above it.
    static let clearance: CGFloat = 58 + 12 + 16

    var body: some View {
        Button { Navigator.shared.capturing = true } label: {
            Image(systemName: "plus")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(Theme.onAccent)
                .frame(width: 58, height: 58)
                .background(Theme.accentFill, in: Circle())
                .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
        }
        .accessibilityLabel("Capture to Inbox")
        .accessibilityIdentifier("capture.open")
    }
}

/// Plain capture to Inbox: type, press Return, type the next one. Nothing is clarified here.
struct CaptureSheet: View {
    @Environment(LekonModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var added = 0
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                TextField("What's on your mind?", text: $text)
                    .font(.title3)
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit(add)
                    .padding(14)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(focused ? Theme.accentFill : Theme.line, lineWidth: focused ? 1.5 : 1))
                    .accessibilityIdentifier("capture.field")
                Group {
                    if let error = model.error {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.accentText)
                    } else if added > 0 {
                        Label(added == 1 ? "Added to Inbox" : "\(added) added to Inbox", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.accentText)
                    } else {
                        Text("Goes straight to your Inbox. Decide what it is later.").foregroundStyle(Theme.inkSoft)
                    }
                }
                .font(.footnote)
                .accessibilityIdentifier("capture.status")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20).padding(.top, 8)
            .background(Theme.canvas)
            .navigationTitle("Capture")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(added > 0 ? "Done" : "Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add", action: add).fontWeight(.semibold)
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("capture.add")
                }
            }
        }
        .tint(Theme.accentText)
        .presentationDetents([.height(210)])
        .presentationBackground(Theme.canvas)
        .onAppear { focused = true }
    }

    private func add() {
        guard model.capture(text) else { return }
        text = ""
        added += 1
        focused = true
    }
}
