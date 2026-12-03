import Foundation
import LocalAuthentication

/// Confirms the person at the device before a new password is set (sync.md §4): Touch ID, or the Mac's login password.
public protocol OwnerCheck: Sendable {
    /// Throws `AccountError.ownerCheckFailed` unless the person is confirmed.
    func confirm(reason: String) async throws
}

public struct LocalOwnerCheck: OwnerCheck {
    public init() {}

    public func confirm(reason: String) async throws {
        let context = LAContext()
        var problem: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem) else {
            throw AccountError.ownerCheckFailed(problem?.localizedDescription ?? "")
        }
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else { throw AccountError.ownerCheckFailed("") }
        } catch let error as LAError where error.code == .userCancel || error.code == .appCancel || error.code == .systemCancel {
            throw AccountError.ownerCheckFailed("cancelled")
        } catch let error as AccountError {
            throw error
        } catch {
            throw AccountError.ownerCheckFailed(error.localizedDescription)
        }
    }
}
