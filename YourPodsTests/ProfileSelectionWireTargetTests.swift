import XCTest
@testable import YourPods

/// Opening Manage Profiles wires the active profile only. With none active (run as Vault after the active profile was
/// deleted and the rest need the Sync Unlock) it activates nothing, so the Sync Unlock gate
/// stays the only activation path (audit 11.16).
@MainActor
final class ProfileSelectionWireTargetTests: XCTestCase {

    func test_wireTarget_isTheActiveProfile_neverAFallback() {
        let gpodder = ServerProfile(name: "Nextcloud", baseUrl: "https://cloud.example", username: "u")
        let vault = ServerProfile(name: "Vault Mode")
        XCTAssertNil(ProfileSelectionView.wireTarget(activeProfileId: nil, profiles: [gpodder, vault]),
                     "no active profile means Vault: appearing must not activate anything")
        XCTAssertEqual(ProfileSelectionView.wireTarget(activeProfileId: vault.id, profiles: [gpodder, vault])?.id, vault.id)
    }
}
