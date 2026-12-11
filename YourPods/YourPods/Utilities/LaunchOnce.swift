import os

/// Claims work that must run once per process.
///
/// The root `.task` in `YourPodsApp` runs again for every window the Mac creates. Spike M4
/// measured it for a URL window and for a Dock reopen. Its startup migrations, its startup
/// apply of persisted episode actions and its entitlement refresh claim a slot here first.
/// iOS has one scene, so there the first claim is the only one.
final class LaunchOnce: Sendable {
    private let claimed = OSAllocatedUnfairLock(initialState: false)

    /// The instance the root `.task` claims.
    static let startup = LaunchOnce()

    /// True the first time it is called on this instance, false every time after.
    func claim() -> Bool {
        claimed.withLock { done in
            if done { return false }
            done = true
            return true
        }
    }
}
