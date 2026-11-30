import SwiftUI
import AppKit
import Carbon

struct CaptureView: View {
    @ObservedObject var model: AppModel
    var close: () -> Void
    @FocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Capture to Inbox", systemImage: "tray.and.arrow.down").font(.title2.bold())
            Text("Get it out of your head. Decide what it means later.").foregroundStyle(.secondary)
            TextField("What’s on your mind?", text: $model.captureTitle).textFieldStyle(.roundedBorder).focused($titleFocused).onSubmit(save)
            TextField("Notes (optional)", text: $model.captureNotes).textFieldStyle(.roundedBorder).onSubmit(save)
            if let error = model.captureError { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Text("Return saves · Escape cancels").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", action: close).accessibilityLabel("Cancel capture").keyboardShortcut(.cancelAction)
                Button("Capture", action: save).accessibilityLabel("Capture to Inbox").keyboardShortcut(.defaultAction)
            }
        }.onAppear { titleFocused = true }
    }
    private func save() { if model.saveCapture() { close() } }
}

struct CaptureBarView: View {
    @ObservedObject var model: AppModel
    var close: () -> Void
    @State private var title = ""
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Capture anything…", text: $title).textFieldStyle(.plain).font(.system(size: 22)).focused($focused).onSubmit(save).onExitCommand(perform: close).accessibilityLabel("Capture to Inbox").accessibilityIdentifier("capture.bar.field")
            if let error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled).accessibilityIdentifier("capture.bar.error") }
            Text("↩ to Inbox · esc").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20).padding(.vertical, 16).frame(width: 600, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        // onAppear runs when show() installs this view, before the panel is key, so focus waits one turn for makeKeyAndOrderFront.
        .onAppear { DispatchQueue.main.async { focused = true } }
    }
    private func save() {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let message = model.capture(title: title) { error = message } else { close() }
    }
}

private final class CapturePanel: NSPanel {
    var onResignKey: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func resignKey() { super.resignKey(); onResignKey?() }
}

@MainActor
final class CaptureController {
    private let model: AppModel
    private var panel: CapturePanel?
    private var hotKey: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private var previousApplication: NSRunningApplication?

    init(model: AppModel) {
        self.model = model
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        let handlerStatus = InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated {
                Unmanaged<CaptureController>.fromOpaque(context).takeUnretainedValue().toggle()
            }
            return noErr
        }, 1, &event, context, &eventHandler)
        guard handlerStatus == noErr else {
            model.error = "Global capture could not register its keyboard handler (\(handlerStatus)). Use Capture or ⌘N in Lekon."
            return
        }
        let keyID = EventHotKeyID(signature: 0x4C454B4E, id: 1)
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_L), UInt32(cmdKey | shiftKey), keyID, GetApplicationEventTarget(), 0, &hotKey)
        if status != noErr { model.error = "⌘⇧L is unavailable (\(status)). Free that shortcut in other apps, restart Lekon, or use Capture and ⌘N." }
    }

    var isKey: Bool { panel?.isKeyWindow == true }

    func toggle() {
        if panel?.isVisible == true { hide(restoringFocus: true) } else { show() }
    }

    func show() {
        if panel?.isVisible == true { panel?.makeKey(); return }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        // A fresh hosting view re-runs onAppear, which focuses the field on every open.
        let hosting = NSHostingView(rootView: CaptureBarView(model: model) { [weak self] in self?.hide(restoringFocus: true) })
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)
        if let application = NSWorkspace.shared.frontmostApplication, application.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApplication = application }
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main {
            let area = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: area.midX - panel.frame.width / 2, y: area.maxY - area.height / 4))
        }
        panel.makeKeyAndOrderFront(nil)
    }

    private func makePanel() -> CapturePanel {
        let created = CapturePanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 90), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        created.level = .floating
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        // Clicking another app should leave that app frontmost, so dismissal by resigning key does not restore focus.
        created.onResignKey = { [weak self] in self?.hide(restoringFocus: false) }
        return created
    }

    private func hide(restoringFocus: Bool) {
        guard let panel, panel.isVisible else { return }
        let previous = previousApplication
        previousApplication = nil
        panel.onResignKey = nil
        panel.orderOut(nil)
        panel.onResignKey = { [weak self] in self?.hide(restoringFocus: false) }
        if restoringFocus { previous?.activate(options: []) }
    }
}
