import SwiftUI
import UIKit
import LekonCore
import LekonMobile

@main
struct LekonPhoneApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var launch = Launch.start()

    init() { Theme.applyBarAppearance() }

    var body: some Scene {
        WindowGroup {
            switch launch {
            case .ready(let model):
                RootView()
                    .environment(model)
                    .onAppear { model.reload() }
                    #if DEBUG
                    .task { DebugLaunch.openRequestedScreen(model: model) }
                    #endif
            case .failed(let message):
                ContentUnavailableView {
                    Label("Lekon could not open your data", systemImage: "exclamationmark.triangle")
                } description: { Text(message) }
                .background(Theme.canvas)
            }
        }
    }
}

enum Launch {
    case ready(LekonModel)
    case failed(String)

    @MainActor static func start() -> Launch {
        do { return .ready(LekonModel(store: try PhoneStore.open())) }
        catch { return .failed(error.localizedDescription) }
    }
}

/// The iPhone's own database, in the app's sandbox. Sync is not here yet: when it comes it sits behind `LekonStore`, not in the screens.
enum PhoneStore {
    /// Provenance for everything captured on the phone, alongside the Mac app's `mac_app`.
    static let origin = "ios_app"

    static func open() throws -> LekonStore {
        #if DEBUG
        if let demo = try DebugLaunch.demoStore() { return demo }
        #endif
        return try LekonStore.open(databaseURL: StoreLocation.defaultDatabaseURL, origin: origin)
    }
}

/// Home Screen quick actions arrive through the scene delegate, which SwiftUI lets an app supply.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    static let captureAction = "app.lekon.capture"

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        if let item = options.shortcutItem { handle(item) }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem, completionHandler: @escaping (Bool) -> Void) {
        completionHandler(handle(shortcutItem))
    }

    @discardableResult
    private func handle(_ item: UIApplicationShortcutItem) -> Bool {
        guard item.type == Self.captureAction else { return false }
        MainActor.assumeIsolated { Navigator.shared.capturing = true }
        return true
    }
}
