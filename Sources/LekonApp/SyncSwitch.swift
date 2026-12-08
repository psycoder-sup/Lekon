import Foundation

/// Settings → Account → Sync (docs/design/sync.md, "Turning sync off"): whether this Mac syncs with its Lekon account. One key in the app's
/// preferences, on unless set to false, so `defaults write app.lekon.mac syncEnabled -bool false` turns it off too, even while the app runs.
extension UserDefaults {
    static let syncEnabledKey = "syncEnabled"

    /// The property name is the key, so key-value observing sees changes from other processes as well.
    @objc dynamic var syncEnabled: Bool {
        get { object(forKey: Self.syncEnabledKey) as? Bool ?? true }
        set { set(newValue, forKey: Self.syncEnabledKey) }
    }
}
