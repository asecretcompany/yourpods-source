import XCTest
@testable import YourPods

/// `isVaultMode` and `activeProfile` are computed from defaults, so they must register observation on the key a profile
/// switch mutates (`activeProfileId`), or the views that read them never re-render on a switch (STATE-4).
final class SettingsManagerObservationTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "SettingsManagerObservationTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // Concurrency-safety: `onChange` sets it at most once, and the test reads it only after the mutation that fires it returns.
    private final class Flag: @unchecked Sendable { var fired = false }

    func test_isVaultMode_andActiveProfile_notifyObservers_whenTheActiveProfileChanges() throws {
        let vault = ServerProfile(name: "Vault")
        let sync = ServerProfile(name: "Sync", baseUrl: "https://sync.example", profileType: .yourpodsPro)
        defaults.set(try JSONEncoder().encode([vault, sync]), forKey: "serverProfiles")
        let settings = SettingsManager(defaults: defaults)
        settings.activeProfileId = vault.id
        let reads: [(String, () -> Void)] = [
            ("isVaultMode", { _ = settings.isVaultMode }),
            ("activeProfile", { _ = settings.activeProfile }),
        ]
        for (label, read) in reads {
            let flag = Flag()
            withObservationTracking(read) { flag.fired = true }
            settings.activeProfileId = settings.activeProfileId == vault.id ? sync.id : vault.id
            XCTAssertTrue(flag.fired, "\(label) must re-render when the active profile changes")
        }
    }
}
