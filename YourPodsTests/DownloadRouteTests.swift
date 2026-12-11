// YourPodsTests/DownloadRouteTests.swift
import XCTest
@testable import YourPods

/// The network rule, the whole table.
final class DownloadRouteTests: XCTestCase {

    func test_decide_coversTheTable() {
        typealias Case = (DownloadOrigin, AutoDownloadNetworkPolicy, Bool, Bool, DevicePlatform, DownloadRoute)
        let cases: [Case] = [
            // tapped
            (.tapped, .wifiOnly, true, true, .iOS, .ask),
            (.tapped, .wifiOnly, false, true, .iOS, .start(cellularAllowed: true)),
            (.tapped, .wifiOnly, false, false, .iOS, .start(cellularAllowed: false)),
            (.tapped, .wifiOnly, true, false, .iOS, .start(cellularAllowed: false)),   // offline wins over expensive
            (.tapped, .cellularOnly, true, true, .iOS, .start(cellularAllowed: true)),
            (.tapped, .cellularOnly, false, true, .iOS, .start(cellularAllowed: true)),
            (.tapped, .cellularOnly, false, false, .iOS, .start(cellularAllowed: true)),
            (.tapped, .wifiAndCellular, true, true, .iOS, .start(cellularAllowed: true)),
            (.tapped, .wifiAndCellular, false, true, .iOS, .start(cellularAllowed: true)),
            (.tapped, .wifiAndCellular, false, false, .iOS, .start(cellularAllowed: true)),
            // automatic
            (.automatic, .wifiOnly, true, true, .iOS, .start(cellularAllowed: false)),
            (.automatic, .wifiOnly, false, true, .iOS, .start(cellularAllowed: false)),
            (.automatic, .cellularOnly, false, true, .iOS, .skip),
            (.automatic, .cellularOnly, true, true, .iOS, .start(cellularAllowed: true)),
            (.automatic, .wifiAndCellular, true, true, .iOS, .start(cellularAllowed: true)),
            (.automatic, .wifiAndCellular, false, true, .iOS, .start(cellularAllowed: true)),
            // siri (never skips)
            (.siri, .wifiOnly, true, true, .iOS, .start(cellularAllowed: false)),
            (.siri, .wifiOnly, false, true, .iOS, .start(cellularAllowed: false)),
            (.siri, .wifiOnly, false, false, .iOS, .start(cellularAllowed: false)),
            (.siri, .cellularOnly, false, true, .iOS, .start(cellularAllowed: true)),
            (.siri, .wifiAndCellular, true, true, .iOS, .start(cellularAllowed: true)),
            // download now
            (.downloadNow, .wifiOnly, true, true, .iOS, .start(cellularAllowed: true)),
            (.downloadNow, .cellularOnly, true, true, .iOS, .start(cellularAllowed: true)),
            (.downloadNow, .wifiAndCellular, true, true, .iOS, .start(cellularAllowed: true)),
            // macOS never waits and never asks
            (.tapped, .wifiOnly, true, true, .macOS, .start(cellularAllowed: true)),
            (.tapped, .cellularOnly, true, true, .macOS, .start(cellularAllowed: true)),
            (.automatic, .wifiOnly, true, true, .macOS, .start(cellularAllowed: true)),
            (.automatic, .cellularOnly, false, true, .macOS, .start(cellularAllowed: true)),
            (.siri, .wifiOnly, true, true, .macOS, .start(cellularAllowed: true)),
            (.downloadNow, .wifiOnly, true, true, .macOS, .start(cellularAllowed: true)),
        ]
        for (index, (origin, policy, expensive, connected, platform, expected)) in cases.enumerated() {
            XCTAssertEqual(DownloadRoute.decide(origin: origin, policy: policy, isExpensive: expensive,
                                                isConnected: connected, platform: platform),
                           expected, "case \(index): \(origin) \(policy) expensive=\(expensive) connected=\(connected) \(platform)")
        }
    }
}
