import Observation
import XCTest
@testable import YourPods

@MainActor
final class MacFeatureGateTests: XCTestCase {
    // Capturing either provider answer at init or applying an override before the host guard breaks this table.
    func test_capabilities_followLiveOwnershipAndChannel_butAlwaysLockTheHost() {
        for host in [false, true] {
            for debug in [false, true] {
                let provider = MacUnlockUIFake()
                let gate = MacFeatureGate(provider: provider, debugOverride: debug, isRunningTests: host)
                for (channel, owned, expected) in [
                    (BuildChannel.unknown, false, false), (.appStore, false, false),
                    (.development, false, false), (.testFlight, false, true),
                    (.unknown, true, true), (.appStore, true, true), (.appStore, false, false)] {
                    provider.channel = channel; provider.macUnlocked = owned
                    XCTAssertEqual(gate.isMacUnlocked, !host && (debug || expected), "host=\(host) debug=\(debug) channel=\(channel)")
                    XCTAssertEqual(provider.macUnlocked, owned, "a capability override never creates license ownership")
                }
            }
        }
    }

    func test_hostGuard_doesNotReadProvider_evenWithOverrides() {
        let provider = MacUnlockReadSpy()
        let gate = MacFeatureGate(provider: provider, debugOverride: true, isRunningTests: true)
        XCTAssertFalse(gate.isMacUnlocked)
        XCTAssertEqual(provider.reads, 0)
    }

    func test_liveObservationInvalidatesTheFeatureConsumer() {
        let provider = MacUnlockUIFake()
        let gate = MacFeatureGate(provider: provider, debugOverride: false, isRunningTests: false)
        let changed = expectation(description: "consumer observes a newly owned Mac license")
        withObservationTracking { XCTAssertFalse(gate.isMacUnlocked) } onChange: { changed.fulfill() }
        provider.macUnlocked = true
        wait(for: [changed], timeout: 1)
        XCTAssertTrue(gate.isMacUnlocked)
    }
}

@MainActor
private final class MacUnlockReadSpy: MacUnlockStateProviding {
    var reads = 0
    var macUnlocked: Bool { reads += 1; return true }
    var channel: BuildChannel { reads += 1; return .testFlight }
}
