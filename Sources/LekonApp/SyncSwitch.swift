import Foundation
import LekonSyncEngine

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

/// Ends every call to the sync server once sync is turned off or the account goes, including those of a pass already running: the engine runs
/// its pass in a task of its own, which stopping the loop does not reach. Each sign-in's service is made for one epoch; `close()` starts the
/// next, so calls of the old one fail at once. A request already on the wire finishes, and its answer is still acknowledged.
final class SyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private let defaults: UserDefaults

    init(defaults: UserDefaults) { self.defaults = defaults }

    var epoch: Int { lock.withLock { current } }

    func close() { lock.withLock { current += 1 } }

    /// `check` for one epoch, for `SupabaseSyncService.admit`.
    func admitting(_ epoch: Int) -> @Sendable () throws -> Void {
        { [self] in try check(epoch) }
    }

    func check(_ epoch: Int) throws {
        guard self.epoch == epoch, defaults.syncEnabled else { throw CancellationError() }
    }
}

/// A sync service whose calls go through a `SyncGate`.
struct GatedSyncService: SyncService {
    let inner: SyncService
    let gate: SyncGate
    let epoch: Int

    func push(_ body: Data) async throws -> PushAnswer { try gate.check(epoch); return try await inner.push(body) }
    func pull(after cursor: Int64, maxRows: Int) async throws -> PullAnswer { try gate.check(epoch); return try await inner.pull(after: cursor, maxRows: maxRows) }
    func devices() async throws -> [DeviceRecord] { try gate.check(epoch); return try await inner.devices() }
    func save(device: DeviceRecord) async throws { try gate.check(epoch); try await inner.save(device: device) }
    func setSuggestions(device id: String, on: Bool) async throws { try gate.check(epoch); try await inner.setSuggestions(device: id, on: on) }
    func deleteDevice(_ id: String) async throws { try gate.check(epoch); try await inner.deleteDevice(id) }
    func entitlement() async throws -> Entitlement? { try gate.check(epoch); return try await inner.entitlement() }
}
