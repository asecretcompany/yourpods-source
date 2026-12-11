import XCTest
import SwiftData
@testable import YourPods

// MARK: - Mock Network Monitor

/// Mock for injecting network state in tests.
final class MockNetworkMonitor: NetworkMonitoring {
    var isExpensive: Bool
    var isConnected: Bool
    var onConnectivityRestored: (() -> Void)?
    
    init(isExpensive: Bool = false, isConnected: Bool = true) {
        self.isExpensive = isExpensive
        self.isConnected = isConnected
    }
}

// MARK: - AutoDownloadNetworkPolicy Tests

/// Tests for the network-gated autodownload policy logic.
/// Verifies that downloads are correctly allowed or blocked
/// based on the user's network policy and current network type.
@MainActor
final class AutoDownloadNetworkPolicyTests: XCTestCase {
    
    // MARK: - Wi-Fi Only
    
    func test_wifiOnly_allowsDownload_whenOnWiFi() {
        let policy = AutoDownloadNetworkPolicy.wifiOnly
        XCTAssertTrue(policy.shouldDownload(isExpensive: false),
                      "Wi-Fi Only should allow downloads on non-expensive (Wi-Fi) networks")
    }
    
    func test_wifiOnly_blocksDownload_whenOnCellular() {
        let policy = AutoDownloadNetworkPolicy.wifiOnly
        XCTAssertFalse(policy.shouldDownload(isExpensive: true),
                       "Wi-Fi Only should block downloads on expensive (cellular) networks")
    }
    
    // MARK: - Cellular Only
    
    func test_cellularOnly_allowsDownload_whenOnCellular() {
        let policy = AutoDownloadNetworkPolicy.cellularOnly
        XCTAssertTrue(policy.shouldDownload(isExpensive: true),
                      "Cellular Only should allow downloads on expensive (cellular) networks")
    }
    
    func test_cellularOnly_blocksDownload_whenOnWiFi() {
        let policy = AutoDownloadNetworkPolicy.cellularOnly
        XCTAssertFalse(policy.shouldDownload(isExpensive: false),
                       "Cellular Only should block downloads on non-expensive (Wi-Fi) networks")
    }
    
    // MARK: - Wi-Fi & Cellular
    
    func test_wifiAndCellular_allowsDownload_whenOnWiFi() {
        let policy = AutoDownloadNetworkPolicy.wifiAndCellular
        XCTAssertTrue(policy.shouldDownload(isExpensive: false),
                      "Wi-Fi & Cellular should allow downloads on Wi-Fi")
    }
    
    func test_wifiAndCellular_allowsDownload_whenOnCellular() {
        let policy = AutoDownloadNetworkPolicy.wifiAndCellular
        XCTAssertTrue(policy.shouldDownload(isExpensive: true),
                      "Wi-Fi & Cellular should allow downloads on cellular")
    }
    
    // MARK: - Display Names
    
    func test_displayName_isCorrect() {
        XCTAssertEqual(AutoDownloadNetworkPolicy.wifiOnly.displayName, "Wi-Fi Only")
        XCTAssertEqual(AutoDownloadNetworkPolicy.cellularOnly.displayName, "Cellular Only")
        XCTAssertEqual(AutoDownloadNetworkPolicy.wifiAndCellular.displayName, "Wi-Fi & Cellular")
    }
    
    // MARK: - Raw Value Encoding
    
    func test_rawValue_roundTrips() {
        for policy in AutoDownloadNetworkPolicy.allCases {
            let decoded = AutoDownloadNetworkPolicy(rawValue: policy.rawValue)
            XCTAssertEqual(decoded, policy,
                           "\(policy.rawValue) should round-trip through rawValue")
        }
    }
    
    // MARK: - SettingsManager Integration
    
    func test_settingsManager_defaultsToWiFiOnly() {
        // Use a clean UserDefaults suite to avoid test pollution
        let defaults = UserDefaults(suiteName: "test-autodownload-policy")!
        defaults.removePersistentDomain(forName: "test-autodownload-policy")
        
        let settings = SettingsManager(defaults: defaults)
        
        XCTAssertEqual(settings.autoDownloadNetworkPolicy, .wifiOnly,
                       "Default network policy should be Wi-Fi Only")
    }
    
    func test_settingsManager_persistsNetworkPolicy() {
        let defaults = UserDefaults(suiteName: "test-autodownload-policy-persist")!
        defaults.removePersistentDomain(forName: "test-autodownload-policy-persist")
        
        let settings = SettingsManager(defaults: defaults)
        settings.autoDownloadNetworkPolicy = .cellularOnly
        
        // Create a new instance to verify persistence
        let settings2 = SettingsManager(defaults: defaults)
        XCTAssertEqual(settings2.autoDownloadNetworkPolicy, .cellularOnly,
                       "Network policy should persist across SettingsManager instances")
    }
    
    func test_settingsManager_setsWiFiAndCellular() {
        let defaults = UserDefaults(suiteName: "test-autodownload-policy-both")!
        defaults.removePersistentDomain(forName: "test-autodownload-policy-both")
        
        let settings = SettingsManager(defaults: defaults)
        settings.autoDownloadNetworkPolicy = .wifiAndCellular
        
        XCTAssertEqual(settings.autoDownloadNetworkPolicy, .wifiAndCellular)
    }
    
    // MARK: - PodcastManager.autoDownloadRoute Integration

    /// Automatic downloads under each policy and network.
    /// Wi-Fi Only no longer skips on cellular: it queues for Wi-Fi.
    func test_autoDownloadRoute_coversPolicyTimesNetwork() throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let manager = PodcastManager(modelContext: container.mainContext)
        let cases: [(AutoDownloadNetworkPolicy, MockNetworkMonitor?, DownloadRoute)] = [
            (.wifiOnly, MockNetworkMonitor(isExpensive: true), .start(cellularAllowed: false)),
            (.wifiOnly, MockNetworkMonitor(isExpensive: false), .start(cellularAllowed: false)),
            (.cellularOnly, MockNetworkMonitor(isExpensive: false), .skip),
            (.cellularOnly, MockNetworkMonitor(isExpensive: true), .start(cellularAllowed: true)),
            (.wifiAndCellular, MockNetworkMonitor(isExpensive: false), .start(cellularAllowed: true)),
            (.wifiAndCellular, MockNetworkMonitor(isExpensive: true), .start(cellularAllowed: true)),
            (.wifiOnly, nil, .start(cellularAllowed: true)),   // no monitor: the old safety fallback
        ]
        for (index, (policy, monitor, expected)) in cases.enumerated() {
            let suite = "test-adnp-route-\(index)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = SettingsManager(defaults: defaults)
            settings.autoDownloadNetworkPolicy = policy
            manager.networkMonitor = monitor

            XCTAssertEqual(manager.autoDownloadRoute(settingsManager: settings), expected,
                           "case \(index): \(policy)")
        }
    }
}
