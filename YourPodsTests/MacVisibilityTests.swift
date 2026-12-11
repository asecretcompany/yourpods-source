// YourPodsTests/MacVisibilityTests.swift
import XCTest

/// What the Mac shows. The Mac target compiles these
/// shared files, so a marker outside every `#if os(iOS)` branch is on the Mac. Each row names the
/// first line that contains its marker.
final class MacVisibilityTests: XCTestCase {
    private func source(_ relativePath: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let url = root.appendingPathComponent("YourPods/YourPods").appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    func test_scanner_seesIOSOnlyBranches() {
        let source = """
        line_a
        #if os(iOS)
        line_b
        #if DEBUG
        line_c
        #endif
        #else
        line_d
        #endif
        #if os(iOS) || os(macOS)
        line_e
        #endif
        line_f
        """
        let rows: [(marker: String, iOSOnly: Bool)] = [
            ("line_a", false), ("line_b", true), ("line_c", true), ("line_d", false), ("line_e", false), ("line_f", false),
        ]
        for row in rows {
            XCTAssertEqual(IOSOnlyRegions.isIOSOnly(row.marker, in: source), row.iOSOnly, row.marker)
        }
        XCTAssertNil(IOSOnlyRegions.isIOSOnly("z", in: source))
    }

    func test_whatTheMacShows() throws {
        let rows: [(file: String, marker: String, iOSOnly: Bool)] = [
            // Home and Quick Actions render on the Mac.
            ("Views/SettingsView.swift", "HomeLayoutSettingsView()", false),
            ("Views/SettingsView.swift", "QuickActionsSettingsView()", false),
            ("Views/SettingsView.swift", "Picker(\"Glass Style\"", false),
            // The layout syncs. The Mac draws a read-only sidebar and has no watch or car.
            ("Views/SettingsView.swift", "TabBarLayoutSettingsView()", true),
            ("Views/SettingsView.swift", "settings.tabBarDisplayMode", true),
            ("Views/SettingsView.swift", "CarPlayControlsSettingsView()", true),
            ("Views/SettingsView.swift", "Toggle(\"Sync to Apple Watch\"", true),
            // The button opens the iOS Settings app.
            ("Views/SettingsView.swift", "UIApplication.openSettingsURLString", true),
            // The picker sits in the shared Now Playing bar.
            ("Views/Components/NowPlayingBar.swift", "RoutePickerView(", false),
            // Background Refresh and its two toggles show on the Mac.
            ("Views/SettingsView.swift", "Toggle(\"Background Refresh\"", false),
            ("Views/SettingsView.swift", "Toggle(\"New Episode Notifications\"", false),
            ("Views/SettingsView.swift", "Toggle(\"App Badge\"", false),
            // The Dock tile needs no notification authorization, so only iOS asks when App Badge turns on
            // (the `_ =` form is the badge toggle's; the two notification toggles' calls stay on both).
            ("Views/SettingsView.swift", "_ = await NewEpisodeNotificationService.shared.requestPermissionIfNeeded()", true),
            // The badge and the notification categories are wired on both platforms.
            ("YourPodsApp.swift", "badge.settingsManager = settings", false),
            ("YourPodsApp.swift", "NewEpisodeNotificationService.shared.registerCategories()", false),
        ]
        for row in rows {
            let text = try source(row.file)
            let iOSOnly = try XCTUnwrap(IOSOnlyRegions.isIOSOnly(row.marker, in: text),
                                        "\(row.marker) isn't in \(row.file)")
            XCTAssertEqual(iOSOnly, row.iOSOnly,
                           "\(row.file): \(row.marker) should be \(row.iOSOnly ? "iOS-only" : "on the Mac")")
        }
    }
}
