import Foundation
@testable import YourPods

/// `applyFromProfile` used to advance the merge base itself, the instant it computed a push
/// payload — before the caller ever attempted the `PATCH` (the bug fixed alongside this
/// file). Existing tests were written against that behaviour: "apply, then the push is
/// immediately confirmed." This helper reproduces exactly that, so multi-cycle tests that
/// are not themselves about push failure keep their original meaning unchanged.
extension SettingsManager {
    /// Apply the merge and treat the resulting push as confirmed — the pre-fix behaviour.
    @discardableResult
    func applyFromProfileConfirmingPush(_ settings: ProProfileSettings?,
                                        profileName: String) -> [String: AnyCodableValue] {
        let push = applyFromProfile(settings, profileName: profileName)
        commitProfilePush(push, profileName: profileName)
        return push
    }
}

/// The Firebase account a test is signed in to (the Pro sync state is owned by the Firebase UID, not the sign-in
/// name). No test reads the simulator's real Firebase session.
extension SettingsManager {
    /// Set in the settings defaults to pin the UID whatever the active profile's username is; `""` means the UID cannot be read.
    static let testFirebaseUIDKey = "test.firebaseUID"

    /// A settings manager on `defaults` whose Firebase UID is `testFirebaseUIDKey` when set, and otherwise one per active
    /// profile's username (`uid-<username, lowercased>`, or the profile id when it has none): a test that signs in under
    /// another username signs in to another account, as it did when the owner was the username.
    static func withTestAccounts(defaults: UserDefaults = .standard) -> SettingsManager {
        // Concurrency-safety: UserDefaults is documented as safe to use from any thread, and the closure only reads it.
        nonisolated(unsafe) let store = defaults
        return SettingsManager(defaults: defaults, firebaseUID: {
            if let pinned = store.string(forKey: testFirebaseUIDKey) { return pinned.isEmpty ? nil : pinned }
            guard let activeId = store.string(forKey: "activeProfileId"),
                  let data = store.data(forKey: "serverProfiles"),
                  let profile = ServerProfile.decodeSavedList(data).first(where: { $0.id == activeId }) else { return nil }
            return "uid-\((profile.username ?? profile.id).lowercased())"
        })
    }
}

extension SettingsManager {
    /// The account key (`activeSyncAccount`) of the YourPods server profile signed in as `username` under `withTestAccounts`:
    /// what a test stores as an owner to say the device has synced that account before.
    static func testAccountKey(_ username: String) -> String { "sync.yourpods.app/uid-\(username.lowercased())" }
}
