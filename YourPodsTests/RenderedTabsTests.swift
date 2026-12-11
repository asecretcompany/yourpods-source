// YourPodsTests/RenderedTabsTests.swift
import XCTest
@testable import YourPods

final class RenderedTabsTests: XCTestCase {
    private let seven: [TabDestination] = [.home, .library, .upNext, .addPodcasts, .settings, .notes, .downloads]

    private func layout(_ destinations: [TabDestination]) -> [LayoutItem] {
        destinations.map { LayoutItem($0.rawValue, visible: true) }
    }

    func test_presentation_projectsCapacity_andLabelModes() {
        let rows: [(NavigationPresentation, [TabDestination])] = [
            (.sidebar, seven), (.compactTabs, Array(seven.prefix(5))),
        ]
        for (presentation, expected) in rows {
            XCTAssertEqual(RenderedTabs.forIOS(from: layout(seven), context: .init(ultra: false),
                                              presentation: presentation, selection: .home), expected)
            for stored in [TabBarDisplayMode.textOnly, .iconOnly, .textAndIcon] {
                XCTAssertEqual(RenderedTabs.labelMode(stored, presentation: presentation),
                               presentation == .sidebar ? .textAndIcon : stored)
            }
        }
    }

    func test_compactProjection_keepsSelectedOverflow_withoutMutatingLayout() throws {
        let stored = layout(seven)
        let original = stored
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let document = try encoder.encode(stored)
        for _ in 0..<3 {
            XCTAssertEqual(RenderedTabs.forIOS(from: stored, context: .init(ultra: false),
                presentation: .compactTabs, selection: .notes), [.home, .library, .upNext, .notes, .settings])
            XCTAssertEqual(RenderedTabs.forIOS(from: stored, context: .init(ultra: false),
                presentation: .compactTabs, selection: .home), Array(seven.prefix(5)))
            XCTAssertEqual(stored, original)
            XCTAssertEqual(try encoder.encode(stored), document)
        }
    }

    func test_compactProjection_boundaryRows() throws {
        let reordered: [TabDestination] = [.home, .settings, .library, .upNext, .addPodcasts, .notes]
        var hidden = layout(seven)
        hidden[5].visible = false
        let foreign = LayoutItem(foreign: .object(["type": .int(42)]))
        let rows: [(String, [LayoutItem], Bool, TabDestination, [TabDestination])] = [
            ("Settings position", layout(reordered), false, .notes, [.home, .settings, .library, .upNext, .notes]),
            ("selected Settings", layout(seven), false, .settings, Array(seven.prefix(5))),
            ("only Settings", layout([.settings]), false, .notes, [.settings]),
            ("empty", [], false, .home, [.settings]),
            ("hidden selection", hidden, false, .notes, Array(seven.prefix(5))),
            ("unknown and foreign", [LayoutItem("future", visible: true), foreign] + layout(seven), false,
             .home, Array(seven.prefix(5))),
            ("duplicate tags", [LayoutItem("home", visible: true, param: "other")] + layout(seven), false,
             .notes, [.home, .library, .upNext, .notes, .settings]),
            ("Ultra granted", layout(seven + [.ultra]), true, .ultra, [.home, .library, .upNext, .ultra, .settings]),
            ("Ultra revoked", layout(seven + [.ultra]), false, .ultra, Array(seven.prefix(5))),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for (name, stored, ultra, selection, expected) in rows {
            let document = try encoder.encode(stored)
            XCTAssertEqual(RenderedTabs.forIOS(from: stored, context: .init(ultra: ultra),
                                             presentation: .compactTabs, selection: selection), expected, name)
            XCTAssertEqual(try encoder.encode(stored), document, name)
        }
    }

    func test_initialDestinations_filtersVisibilityAndRenderability_withoutCapacity() {
        var stored = layout(seven + [.ultra])
        stored[0].visible = false
        stored.insert(LayoutItem("future", visible: true), at: 0)
        for ultra in [false, true] {
            XCTAssertEqual(RenderedTabs.initialDestinations(from: stored, context: .init(ultra: ultra)),
                           Array(seven.dropFirst()) + (ultra ? [.ultra] : []))
        }
        XCTAssertEqual(RenderedTabs.initialDestinations(from: [], context: .init(ultra: false)), [.settings])
    }

    @MainActor func test_launchProjection_keepsEnabledStartPageBeyondCompactCap() {
        for (value, destination) in [("home", TabDestination.home), ("library", .library),
                                      ("upnext", .upNext), ("unknown", .home)] {
            let stored = layout([.notes, .downloads, .history, .favorites, .settings, destination])
            let nav = NavigationState(startPage: value, visible: RenderedTabs.initialDestinations(
                from: stored, context: .init(ultra: false)))
            XCTAssertEqual(nav.selectedTab, destination, value)
            for presentation in [NavigationPresentation.compactTabs, .sidebar] {
                let shown = RenderedTabs.forIOS(from: stored, context: .init(ultra: false),
                                               presentation: presentation, selection: nav.selectedTab)
                XCTAssertTrue(shown.contains(destination), value)
                nav.publish(visibleDestinations: shown, reason: .containerChange)
                XCTAssertNil(nav.pendingSelection, value)
            }
        }
    }

    @MainActor func test_launchProjection_doesNotRestoreHiddenStartPage() {
        for (value, hidden) in [("home", TabDestination.home), ("library", .library),
                                ("upnext", .upNext), ("unknown", .home)] {
            let stored = layout([.notes, .settings]) + [LayoutItem(hidden.rawValue, visible: false)]
            let initial = RenderedTabs.initialDestinations(from: stored, context: .init(ultra: false))
            let nav = NavigationState(startPage: value, visible: initial)
            XCTAssertEqual(nav.selectedTab, .notes, value)
            XCTAssertFalse(initial.contains(hidden), value)
            for presentation in [NavigationPresentation.compactTabs, .sidebar] {
                let shown = RenderedTabs.forIOS(from: stored, context: .init(ultra: false),
                                               presentation: presentation, selection: nav.selectedTab)
                XCTAssertFalse(shown.contains(hidden), value)
                nav.publish(visibleDestinations: shown, reason: .containerChange)
                nav.applyPendingSelection()
                XCTAssertEqual(nav.selectedTab, .notes, value)
            }
        }
    }

    /// Repeated regular-width publication keeps the projection stable; this does not toggle a native sidebar.
    @MainActor func test_regularProjection_keepsAllDestinationsSelectionAndModal() {
        let stored = layout(seven)
        let nav = NavigationState(startPage: "home", visible: seven)
        nav.go(to: .notes)
        nav.modalDestination = .player
        for _ in 0..<2 { // repeated publication at an unchanged regular-width boundary
            let shown = RenderedTabs.forIOS(from: stored, context: .init(ultra: false),
                presentation: .resolve(isRegularWidth: true), selection: nav.selectedTab)
            XCTAssertEqual(shown, seven)
            nav.publish(visibleDestinations: shown, reason: .containerChange)
            XCTAssertEqual(nav.selectedTab, .notes)
            XCTAssertEqual(nav.modalDestination, .player)
            XCTAssertNil(nav.pendingSelection)
        }
    }

    /// Tests projected capacity and selection across width policies; native sidebar choice requires UI evidence.
    @MainActor func test_containerProjection_preservesSelectedOverflowAcrossWidthRoundTrip() {
        let stored = layout(seven)
        let nav = NavigationState(startPage: "home", visible: seven)
        nav.go(to: .notes)
        for regular in [true, false, true] {
            let shown = RenderedTabs.forIOS(from: stored, context: .init(ultra: false),
                presentation: .resolve(isRegularWidth: regular), selection: nav.selectedTab)
            XCTAssertEqual(shown.count, regular ? 7 : 5)
            nav.publish(visibleDestinations: shown, reason: .containerChange)
            nav.applyPendingSelection()
            XCTAssertEqual(nav.selectedTab, .notes)
        }
        nav.go(to: .home)
        let compact = RenderedTabs.forIOS(from: stored, context: .init(ultra: false),
                                         presentation: .compactTabs, selection: nav.selectedTab)
        XCTAssertEqual(compact, Array(seven.prefix(5)))
        nav.publish(visibleDestinations: compact, reason: .containerChange)
        nav.go(to: .notes)
        XCTAssertEqual(nav.selectedTab, .home)
        XCTAssertEqual(nav.modalDestination, .notes)
        XCTAssertEqual(stored, layout(seven))
    }

    func test_macSidebar_dropsSettings_andFallsBackToHome() {
        let rows: [([TabDestination], [TabDestination])] = [
            ([.home, .library, .upNext, .addPodcasts, .settings], [.home, .library, .upNext, .addPodcasts]),
            ([.library, .settings, .notes], [.library, .notes]),
            ([.settings], [.home]),   // EDGE: Settings was the only visible tab
            ([], [.home]),            // EDGE: nothing visible
        ]
        for (visible, expected) in rows {
            XCTAssertEqual(RenderedTabs.macSidebar(from: visible), expected, "\(visible)")
        }
    }

    func test_labelMode_keepsStoredCompactMode_andTextAndIconOnTheMac() {
        for stored in [TabBarDisplayMode.textOnly, .iconOnly, .textAndIcon] {
            XCTAssertEqual(RenderedTabs.labelMode(stored, presentation: .compactTabs), stored, "iOS keeps \(stored)")
        }
        XCTAssertEqual(RenderedTabs.macLabelMode, .textAndIcon)
    }

    @MainActor func test_initialCandidates_followEntitlement() {
        let layout = [LayoutItem("ultra", visible: true), LayoutItem("home", visible: true),
                      LayoutItem("settings", visible: true)]
        let rows: [(ultra: Bool, expected: [TabDestination])] = [
            (false, [.home, .settings]), (true, [.ultra, .home, .settings]),
        ]
        for row in rows {
            XCTAssertEqual(RenderedTabs.initialDestinations(from: layout, context: .init(ultra: row.ultra)),
                           row.expected)
        }
    }

    /// The tab view, its labels and the cold-launch seed all read `RenderedTabs`, so the Mac draws
    /// and seeds the same set.
    func test_contentViewAndLaunchSeed_readRenderedTabs() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let app = root.appendingPathComponent("YourPods/YourPods")
        let content = try String(contentsOf: app.appendingPathComponent("Views/ContentView.swift"), encoding: .utf8)
        XCTAssertTrue(content.contains("RenderedTabs.forIOS("))
        XCTAssertTrue(content.contains("switch RenderedTabs.labelMode(settingsManager.tabBarDisplayMode, presentation: navigationPresentation)"))
        XCTAssertTrue(content.contains(".adaptiveSidebarTabStyle()"))
        let launch = try String(contentsOf: app.appendingPathComponent("YourPodsApp.swift"), encoding: .utf8)
        XCTAssertTrue(launch.contains("let visibleAtLaunch = RenderedTabs.initialDestinations("))
    }
}
