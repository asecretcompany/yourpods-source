import SwiftUI
import XCTest
@testable import YourPods

/// Every programmatic entry point must keep working when its target tab is
/// hidden. A hidden destination is presented modally rather than switched to,
/// so the user's layout is respected and no entry point silently dead-ends.
final class HiddenDestinationRoutingTests: XCTestCase {

    private let fiveTabs: [TabDestination] = [.home, .library, .upNext, .addPodcasts, .settings]

    // MARK: - The pure rule

    func test_route_switchesTabs_whenTheDestinationIsVisible() {
        XCTAssertEqual(NavigationRoute.route(to: .library, visible: fiveTabs), .switchTab(.library))
    }

    func test_route_presentsModally_whenTheDestinationIsHidden() {
        XCTAssertEqual(NavigationRoute.route(to: .library, visible: [.home, .settings]),
                       .presentModally(.library))
    }

    /// EDGE: before `ContentView` has published anything, an empty visible list
    /// must not make every navigation modal. Treat unknown as visible — the
    /// worst case is a tab switch that lands on a tab the user can see anyway.
    func test_route_switchesTabs_whenVisibilityIsNotYetKnown() {
        XCTAssertEqual(NavigationRoute.route(to: .library, visible: []), .switchTab(.library))
    }

    // MARK: - Every entry point

    @MainActor
    func test_switchToAddPodcasts_switchesTab_whenVisible() {
        let nav = NavigationState()
        nav.visibleDestinations = fiveTabs
        nav.switchToAddPodcasts()
        XCTAssertEqual(nav.selectedTab, .addPodcasts)
        XCTAssertNil(nav.modalDestination)
    }

    @MainActor
    func test_switchToAddPodcasts_presentsModally_whenHidden() {
        let nav = NavigationState()
        nav.visibleDestinations = [.home, .settings]
        nav.selectedTab = .home
        nav.switchToAddPodcasts()
        XCTAssertEqual(nav.modalDestination, .addPodcasts)
        XCTAssertEqual(nav.selectedTab, .home, "the visible tab must not change under the sheet")
    }

    @MainActor
    func test_navigateToLibrary_presentsModally_whenLibraryIsHidden() {
        let nav = NavigationState()
        nav.visibleDestinations = [.home, .settings]
        nav.selectedTab = .home
        let podcast = Podcast(url: "https://example.com/feed", title: "My Pod")
        nav.navigateToLibrary(podcast: podcast)
        XCTAssertEqual(nav.modalDestination, .library)
        XCTAssertEqual(nav.podcastToNavigate?.url, "https://example.com/feed",
                       "the queued push must survive the modal route")
        XCTAssertEqual(nav.selectedTab, .home)
    }

    @MainActor
    func test_openLibraryWithFilter_presentsModally_whenLibraryIsHidden() {
        let nav = NavigationState()
        nav.visibleDestinations = [.home, .settings]
        nav.openLibrary(filter: .downloaded)
        XCTAssertEqual(nav.modalDestination, .library)
        XCTAssertEqual(nav.libraryFilterToApply, .downloaded, "the requested lens must survive the modal route")
    }

    @MainActor
    func test_openQueue_presentsModally_whenUpNextIsHidden() async {
        let nav = NavigationState()
        nav.visibleDestinations = [.home, .settings]
        nav.go(to: .upNext)
        XCTAssertEqual(nav.modalDestination, .upNext)
    }

    // MARK: - Dismissal

    /// Dismissal through the real path: `ContentView` presents this with
    /// `.sheet(item: $nav.modalDestination)`, and both the Done button and the
    /// swipe write `nil` through that binding.
    ///
    /// The assertions bracket the dismissal rather than following it. The
    /// previous version assigned `nil` itself and then asserted `nil`, so
    /// gutting `go(to:)` entirely left it green — the same unfalsifiable shape
    /// `EpisodeDetailUITests.test_openLibrary_clearsAfterConsumption` was fixed
    /// for earlier, reintroduced here. Presenting again afterwards is the
    /// half that proves the state was genuinely cleared and not latched.
    @MainActor
    func test_modalDestination_isClearedThroughTheSheetBinding_andCanBePresentedAgain() {
        let nav = NavigationState()
        nav.visibleDestinations = [.home, .settings]

        nav.go(to: .upNext)
        XCTAssertEqual(nav.modalDestination, .upNext,
                       "the sheet has to actually be presented before its dismissal proves anything")

        Bindable(nav).modalDestination.wrappedValue = nil
        XCTAssertNil(nav.modalDestination, "the sheet's item binding is what dismissal writes through")

        nav.go(to: .upNext)
        XCTAssertEqual(nav.modalDestination, .upNext,
                       "a dismissed destination must be presentable again, not latched out")
    }

    /// A second request while a sheet is up replaces it rather than stacking.
    @MainActor
    func test_secondModalRequest_replacesTheFirst() {
        let nav = NavigationState()
        nav.visibleDestinations = [.home, .settings]
        nav.go(to: .upNext)
        nav.go(to: .library)
        XCTAssertEqual(nav.modalDestination, .library)
    }

    // MARK: - The sheet must not double the navigation bar

    /// Every destination this class routes modally already owns a
    /// `NavigationStack`. That is the whole reason the sheet may not add one.
    func test_everyModallyRoutedDestinationHereOwnsItsOwnStack() {
        for destination in [TabDestination.addPodcasts, .library, .upNext] {
            XCTAssertFalse(destination.needsNavigationStack,
                           "\(destination) wraps its own body in a NavigationStack, so a sheet that "
                           + "supplies another gives it two stacked navigation bars")
        }
    }

    // MARK: - Scenario: Siri with Up Next hidden

    @MainActor
    func test_siriOpenQueue_stillWorks_whenUpNextIsHidden() async {
        let nav = NavigationState()
        nav.visibleDestinations = [.home, .settings]
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        let settings = SettingsManager()
        let sleepTimer = SleepTimerManager()
        let handler = SiriIntentHandler(audio: audio, player: player, settings: settings,
                                        sleepTimer: sleepTimer, podcastManager: nil,
                                        downloadManager: nil, navigationState: nav,
                                        chapterCoordinator: nil)
        let outcome = await handler.handle(.openQueue)
        XCTAssertFalse(outcome.isFailure, "Siri must not fail merely because the tab is hidden")
        XCTAssertEqual(nav.modalDestination, .upNext)
    }
}

// MARK: - Guard: the modal sheet consults needsNavigationStack

/// `ContentView`'s `.sheet(item: $nav.modalDestination)` used to wrap
/// `tabContent(for:)` in an unconditional `NavigationStack`. Its sibling
/// `tabContentRoot(for:)` consults `TabDestination.needsNavigationStack`, whose
/// doc comment names this exact hazard and returns `false` for the six
/// stack-owning views — including all three destinations the tests above route
/// modally. The result was two stacked navigation bars.
///
/// `ContentView` is a SwiftUI `View` struct with no host XCTest can drive, so —
/// the `LibraryPendingFilterDrainGuardTests` idiom — the wiring is enforced
/// against the source text.
final class ModalDestinationStackGuardTests: XCTestCase {

    private static let sheetMarker = ".sheet(item: $nav.modalDestination)"

    private static func contentViewSource() throws -> String {
        let thisFile = URL(fileURLWithPath: #filePath)
        let repo = thisFile.deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: repo.appendingPathComponent(
            "YourPods/YourPods/Views/ContentView.swift"), encoding: .utf8)
    }

    /// The brace-matched block that follows `marker`.
    private static func block(after marker: String, in source: String) throws -> String {
        guard let found = source.range(of: marker),
              let open = source[found.upperBound...].firstIndex(of: "{") else {
            throw GuardError.markerNotFound(marker)
        }
        var depth = 1
        var index = source.index(after: open)
        while depth > 0, index < source.endIndex {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" { depth -= 1 }
            index = source.index(after: index)
        }
        guard depth == 0 else { throw GuardError.unbalancedBraces }
        return String(source[open..<index])
    }

    func test_theModalSheetDoesNotUnconditionallySupplyANavigationStack() throws {
        let source = try Self.contentViewSource()
        XCTAssertTrue(source.contains("private func tabContentRoot"),
                      "positive control: the scan must prove it read ContentView.swift")
        let sheet = try Self.block(after: Self.sheetMarker, in: source)
        XCTAssertFalse(sheet.contains("NavigationStack {"),
                       """
                       The modal sheet supplies a NavigationStack inline. Six of the nine                        destinations own one already (needsNavigationStack == false), including                        all three anything routes here today, so this doubles the navigation bar.                        Route through the branch that consults the shared rule instead.
                       """)
    }

    /// …and the presentation it does use must consult the shared rule.
    func test_theModalPresentationConsultsNeedsNavigationStack() throws {
        let source = try Self.contentViewSource()
        let presentation = try Self.block(after: "private func modalDestinationContent", in: source)
        XCTAssertTrue(presentation.contains("destination.needsNavigationStack"),
                      "the modal presentation must consult TabDestination.needsNavigationStack, "
                      + "the same rule the TabView child uses, rather than assuming one answer")
        XCTAssertTrue(presentation.contains("tabContentRoot(for: destination)"),
                      "a destination that owns its stack must be presented through tabContentRoot, "
                      + "so the two call sites cannot drift")
        XCTAssertTrue(presentation.contains("common.done"),
                      "the Done button belongs INSIDE the stack this function supplies — a .toolbar "
                      + "applied to a NavigationStack from outside is collected by the enclosing "
                      + "container, and inside a sheet there is none, so it would simply not appear")
    }

    // MARK: - Self-check: the scanner must be able to fail

    func test_scanner_reportsASheetThatSuppliesAStack() throws {
        let fixture = """
        struct Fixture: View {
            var body: some View {
                Text("x")
                .sheet(item: $nav.modalDestination) { destination in
                    NavigationStack {
                        tabContent(for: destination)
                    }
                }
            }
        }
        """
        let sheet = try Self.block(after: Self.sheetMarker, in: fixture)
        XCTAssertTrue(sheet.contains("NavigationStack {"))
    }

    private enum GuardError: Error {
        case markerNotFound(String)
        case unbalancedBraces
    }
}
