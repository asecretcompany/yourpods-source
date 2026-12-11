import XCTest

final class MacMenuBarLocalizationGuardTests: XCTestCase {
    static func kitBoundaryViolations(in source: String) -> [String] {
        let strings = /"(?:\\.|[^"\\])*"/
        let forbidden = /\b(?:PlayerManager|PodcastManager|AudioManager|EntitlementStore|SyncClient|YourPodsProClient|SettingsManager|UserDefaults|SettingsStore|AppearanceStore)\b|\bimport\s+(?:YourPods|Firebase[A-Za-z0-9_]*|RevenueCat|StoreKit)\b|@AppStorage/
        return source.components(separatedBy: "\n").compactMap { line in
            let code = line.replacing(strings, with: "\"\"").components(separatedBy: "//").first ?? ""
            return code.firstMatch(of: forbidden) == nil ? nil : code
        }
    }

    func test_kitBoundaryScannerHasPositiveControlsWithoutAnImportEscape() {
        for code in ["import YourPods", "import FirebaseAuth", "import RevenueCat", "import StoreKit", "let player: PlayerManager", "let sync: SyncClient", "let entitlement: EntitlementStore", "let prefs = UserDefaults()", "@AppStorage var preference = false"] {
            XCTAssertFalse(Self.kitBoundaryViolations(in: code).isEmpty, code)
        }
        for code in ["import AppKit", "import Foundation", "// PlayerManager is app-owned", #"let title = "AudioManager""#] {
            XCTAssertTrue(Self.kitBoundaryViolations(in: code).isEmpty, code)
        }
    }

    func test_discoveryConsumesSeenOnlyOnVisibleMainWindowHintAppearance() throws {
        let source = try source("YourPods/YourPods/Mac/MacMenuBarLiveSource.swift")
        let lifecycle = try self.source("YourPods/YourPods/Mac/MacMenuBarLifecycle.swift")
        XCTAssertTrue(lifecycle.contains("var isMainWindowVisible: Bool"))
        XCTAssertTrue(source.contains("mainWindowVisible: lifecycle.isMainWindowVisible"))
        XCTAssertTrue(source.contains(".onAppear {"))
        XCTAssertTrue(source.contains("discovery.didAppear(statusVisible: lifecycle.controller?.isVisible == true"))
        XCTAssertTrue(source.contains("heldShortcut: lifecycle.controller?.model.hotKeyDisplay"))
        XCTAssertEqual(source.components(separatedBy: "settings.menuBarDiscoverySeen = true").count - 1, 1)
    }

    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    private func source(_ path: String) throws -> String { try String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8) }

    func test_paneConsumesSharedPresenterAndActualPlatformOwners() throws {
        let window = try source("YourPods/YourPods/Mac/MacSettingsWindow.swift")
        XCTAssertTrue(window.contains("requestCallback(for: .settingsWindow)"))
        let path = "YourPods/YourPods/Mac/MenuBarSettingsView.swift"
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent(path).path), "Mac-only Menu Bar pane exists")
        guard FileManager.default.fileExists(atPath: repo.appendingPathComponent(path).path) else { return }
        let pane = try source(path)
        for required in ["controller?.isVisible", "controller?.setVisible", "changeHotKey", "setLaunchAtLogin", "BarPreview", "requestMacUnlock", "accessibilityLabel", "accessibilityHint"] {
            XCTAssertTrue(pane.contains(required), required)
        }
        for forbidden in ["RevenueCat", "StoreKit", ".sheet(", "GlobalHotKey(", "LoginItem(", "AVPlayer(", "addGlobalMonitorForEvents"] { XCTAssertFalse(pane.contains(forbidden), forbidden) }
    }

    func test_everyNamedGuardIncludesKitAndSharedCatalogRegistry() throws {
        for path in ["YourPodsTests/LocalizedKeyCatalogGuardTests.swift", "YourPodsTests/LocalizationAccessibilityGuardTests.swift", "YourPodsTests/AVAssetSyncAccessGuardTests.swift", "YourPodsTests/DeploymentFloorGuardTests.swift", "YourPodsTests/MacSheetEnvironmentInjectionTests.swift"] {
            XCTAssertTrue(try source(path).contains("YourPodsMenuBarKit"), path)
        }
        XCTAssertTrue(LocalizationCatalogFixture.catalogs.contains { $0.path == "YourPodsMenuBarKit/Localizable.xcstrings" })
        XCTAssertTrue(try source("YourPodsTests/MacHostedTestsReadOnlyGuardTests.swift").contains("YourPodsMenuBarKitTests"))
    }

    func test_kitLiteralKeysResolveInKitBundleAndHaveAllSixLocales() throws {
        let localization = try source("YourPodsMenuBarKit/KitLocalization.swift")
        XCTAssertTrue(localization.contains("Bundle(for:"))
        XCTAssertTrue(localization.contains("bundle: bundle"))
        XCTAssertFalse(localization.contains(".main"))
        let parsed = try LocalizationCatalogFixture.load("YourPodsMenuBarKit/Localizable.xcstrings")
        let strings = LocalizationCatalogFixture.strings(in: parsed)
        let regex = try NSRegularExpression(pattern: #"KitLocalization\.(?:text|format)\("([^"\\]+)""#)
        let root = repo.appendingPathComponent("YourPodsMenuBarKit")
        let walker = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var keys = Set<String>()
        for case let url as URL in walker where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(text.contains("bundle: .main"), url.path)
            XCTAssertTrue(Self.kitBoundaryViolations(in: text).isEmpty, url.path)
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let range = Range(match.range(at: 1), in: text) { keys.insert(String(text[range])) }
            }
        }
        XCTAssertGreaterThan(keys.count, 20)
        for key in keys {
            let entry = try XCTUnwrap(strings[key] as? [String: Any], key)
            let locales = entry["localizations"] as? [String: Any] ?? [:]
            XCTAssertTrue(Set(["en", "de", "es", "fr", "it", "nl"]).isSubset(of: Set(locales.keys)), key)
        }
    }
}
