import XCTest
@testable import YourPods

/// Touch and hold the Home tab to see every screen, as the web's sidebar lists them ("When i long press
/// the home button, i want to see the same options as the side bar on the web, and be able to reorder hide etc").
final class AllScreensTests: XCTestCase {

    private let off = NavLayout.RenderContext(ultra: false)
    private let on = NavLayout.RenderContext(ultra: true)

    private func layout(_ pairs: [(String, Bool)]) -> [LayoutItem] {
        pairs.map { LayoutItem($0.0, visible: $0.1) }
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot(from: #filePath).appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: - The list is the web sidebar: every drawable screen that is on, in order, uncapped

    func test_destinations_areEveryDrawableScreenThatIsOn_inTheUsersOrder_table() {
        let cases: [(String, [LayoutItem], NavLayout.RenderContext, [TabDestination])] = [
            ("the seed: Playlists is listed after the five tabs, for every account", LayoutCatalog.navItems, off,
             [.home, .library, .upNext, .addPodcasts, .settings, .lists]),
            ("the seed, with Ultra", LayoutCatalog.navItems, on,
             [.home, .library, .upNext, .addPodcasts, .settings, .ultra, .lists]),
            ("past five, nothing is cut: the list holds what the tab bar can't",
             layout([("home", true), ("upNext", true), ("settings", true), ("library", true), ("notes", true),
                     ("downloads", true), ("history", true)]), off,
             [.home, .upNext, .settings, .library, .notes, .downloads, .history]),
            ("a screen switched off is not listed",
             layout([("home", true), ("library", false), ("settings", true)]), off, [.home, .settings]),
            ("a web-only entry draws nothing here",
             layout([("home", true), ("playlists", true), ("stats", true), ("settings", true)]), off, [.home, .settings]),
            ("EDGE: a duplicate entry is listed once",
             layout([("home", true), ("home", true), ("settings", true)]), off, [.home, .settings]),
            ("Ultra is listed for an Ultra account", layout([("home", true), ("ultra", true), ("settings", true)]), on,
             [.home, .ultra, .settings]),
            ("Ultra is not listed without it", layout([("home", true), ("ultra", true), ("settings", true)]), off,
             [.home, .settings]),
        ]
        for (name, stored, context, expected) in cases {
            XCTAssertEqual(AllScreens.destinations(layout: stored, context: context), expected, name)
        }
    }

    /// Switching on a sixth screen used to be blocked with the "Five Tabs Maximum" alert, because a screen past the tab bar
    /// had no way in on an iPhone. The long-press list is that way in, so the editor no longer blocks it.
    func test_switchingOnASixthScreen_isNotBlocked_andItLandsInTheList() throws {
        let stored = LayoutEditorModel.setVisible(LayoutCatalog.navItems, id: "notes#", visible: true)
        XCTAssertEqual(NavLayout.visibleTabs(from: stored, capped: NavLayout.phoneCap, context: off).count, 5)
        XCTAssertFalse(NavLayout.visibleTabs(from: stored, capped: NavLayout.phoneCap, context: off).contains(.notes))
        XCTAssertTrue(AllScreens.destinations(layout: stored, context: off).contains(.notes))
        let editor = try source("YourPods/YourPods/Views/Settings/TabBarLayoutSettingsView.swift")
        XCTAssertFalse(editor.contains("canEnable"), "the editor must not block switching on a screen past the tab bar")
        XCTAssertFalse(editor.contains("capAlert"))
    }

    // MARK: - Wiring

    /// Only an iPhone-style tab bar gets the gesture: a sidebar already shows every screen. The pick is routed after the
    /// sheet closes, because `go(to:)` can present the screen in a sheet of its own, and SwiftUI refuses a second
    /// presentation while this one is still up.
    func test_contentView_installsTheGestureForACompactTabBar_andRoutesThePickAfterTheSheetCloses() throws {
        let src = try source("YourPods/YourPods/Views/ContentView.swift")
        guard let installer = src.range(of: "TabBarLongPressInstaller(") else { return XCTFail("the installer is not wired") }
        let before = String(src[..<installer.lowerBound].suffix(400))
        XCTAssertTrue(before.contains("#if os(iOS)"), "the installer is iOS only")
        XCTAssertTrue(before.contains("navigationPresentation.capacity != nil"), "only a compact tab bar gets the gesture")
        XCTAssertTrue(src.contains("homeIndex: visibleTabs.firstIndex(of: .home)"),
                      "Home's position is read from the tabs actually drawn, in their drawn order")

        guard let sheet = src.range(of: "AllScreensSheet(") else { return XCTFail("the sheet is not presented") }
        let presentation = String(src[src.index(sheet.lowerBound, offsetBy: -400)..<src.index(sheet.lowerBound, offsetBy: 900)])
        XCTAssertTrue(presentation.contains("onDismiss: routeAllScreensPick"))
        XCTAssertTrue(presentation.contains("AllScreens.destinations(layout: settingsManager.navItemsLayout"))
        for injection in [".environment(settingsManager)", ".environment(\\.navigationPresentation, navigationPresentation)",
                          ".environment(\\.ultraStore, ultraStore)"] {
            XCTAssertTrue(presentation.contains(injection), "the sheet (and the editor it opens) needs \(injection)")
        }
        guard let route = src.range(of: "func routeAllScreensPick()") else { return XCTFail("no pick router") }
        let body = String(src[route.lowerBound...].prefix(400))
        XCTAssertTrue(body.contains("navigationState.go(to:"), "a pick opens the screen the way every other route does")
        // On the simulator, the press's release still selected Home under the sheet, so Done left the user on Home.
        XCTAssertTrue(src.contains("tabBeforeAllScreens = navigationState.selectedTab"),
                      "the press remembers the screen it started from")
        XCTAssertTrue(body.contains("navigationState.go(to: before)"),
                      "closing without a pick goes back to where the press started")
        XCTAssertTrue(presentation.contains("selection: navigationState.modalDestination ?? tabBeforeAllScreens"),
                      "the list marks the screen the press started from, not the Home tab its release selected")
    }

    func test_sheet_opensTheTabBarEditor_toReorderAndHide() throws {
        let src = try source("YourPods/YourPods/Views/Navigation/AllScreensSheet.swift")
        XCTAssertTrue(src.contains("TabBarLayoutSettingsView()"))
        XCTAssertTrue(src.contains("allScreens.title"))
        XCTAssertTrue(src.contains("allScreens.edit"))
        XCTAssertTrue(src.contains(".isSelected"), "VoiceOver hears which screen is showing")
        XCTAssertEqual(src.components(separatedBy: "doneButton").count - 1, 3,
                       "Done is declared once and shown on the list and on the editor it pushes")
    }

    /// The tab button is not an accessibility element of its own, so a custom action can't attach to it. VoiceOver's
    /// double-tap-and-hold passes through to the long press, and the hint on the Home item says so.
    func test_installer_hintsTheHomeItemForVoiceOver() throws {
        let src = try source("YourPods/YourPods/Views/Navigation/TabBarLongPressInstaller.swift")
        XCTAssertTrue(src.contains("accessibilityHint"))
        XCTAssertTrue(src.contains("allScreens.homeHint"))
        XCTAssertTrue(src.contains("shouldRecognizeSimultaneouslyWith"),
                      "the bar's own press-and-drag selection keeps working beside the long press")
        XCTAssertTrue(src.contains("TabBarHitLocator.index("))
    }
}
