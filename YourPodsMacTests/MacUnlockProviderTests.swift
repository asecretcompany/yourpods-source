import Observation
import XCTest
@testable import YourPods

/// Read-only hosted tests: only an in-memory provider, never the live app's purchase managers or store.
@MainActor
final class MacUnlockProviderTests: XCTestCase {
    func test_hostForceLock_precedesOwnershipAndOverrides() {
        let provider = Provider()
        let host = MacFeatureGate(provider: provider, debugOverride: true, isRunningTests: true)
        XCTAssertFalse(host.isMacUnlocked)
        XCTAssertEqual(provider.reads, 0)
    }

    func test_providerChannelAndOwnership_areLive_andSeparateFromTestingCapabilities() {
        let provider = Provider()
        let gate = MacFeatureGate(provider: provider, debugOverride: false, isRunningTests: false)
        XCTAssertFalse(gate.isMacUnlocked)
        provider.currentChannel = .testFlight
        XCTAssertTrue(gate.isMacUnlocked)
        XCTAssertFalse(provider.owned)
        provider.currentChannel = .appStore
        XCTAssertFalse(gate.isMacUnlocked)
        provider.owned = true
        XCTAssertTrue(gate.isMacUnlocked)
        provider.owned = false
        XCTAssertFalse(gate.isMacUnlocked)
    }

    @MainActor @Observable
    fileprivate final class Provider: MacUnlockStateProviding {
        var owned = false
        var currentChannel: BuildChannel = .unknown
        var reads = 0
        var macUnlocked: Bool { reads += 1; return owned }
        var channel: BuildChannel { reads += 1; return currentChannel }
    }
}
