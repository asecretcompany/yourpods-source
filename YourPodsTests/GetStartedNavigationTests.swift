import XCTest
@testable import YourPods

/// Settings → About → Show Getting Started: the reopen puts the card back and goes Home, and the row sits in About.
/// The reopen is a pure function of the record plus one navigation call, so it is tested directly; where the row sits
/// and how it reads its environment are source scans, because a missed wire fails silently.
@MainActor
final class GetStartedNavigationTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "GetStartedNavigationTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    private func hiddenSettings() -> SettingsManager {
        let settings = SettingsManager(defaults: defaults)
        settings.getStarted = GetStartedRecord(status: .hidden, handTicks: [.addShows, .play], sawExample: true, sawEverywhere: true)
        return settings
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: - Reopen

    func test_reopen_activatesAndGoesHome() {
        let settings = hiddenSettings()
        let navigation = NavigationState()
        navigation.selectedTab = .library
        navigation.publish(visibleDestinations: [.home, .library, .settings])

        GetStartedReopen.perform(settings: settings, navigation: navigation)

        XCTAssertEqual(settings.getStarted.status, .active)
        XCTAssertEqual(navigation.selectedTab, .home)
        XCTAssertNil(navigation.modalDestination, "Home has a tab: no sheet")
    }

    /// Review Focus 3: the card is activated at launch even when the Home tab is hidden, so Show Getting Started has to
    /// present Home in a sheet rather than switch to a tab that isn't there.
    func test_reopen_whenHomeTabIsHidden_presentsHomeModally() {
        let settings = hiddenSettings()
        let navigation = NavigationState()
        navigation.selectedTab = .settings
        navigation.publish(visibleDestinations: [.library, .settings])

        GetStartedReopen.perform(settings: settings, navigation: navigation)

        XCTAssertEqual(settings.getStarted.status, .active)
        XCTAssertEqual(navigation.modalDestination, .home)
    }

    /// The Mac's Settings window is its own scene, so its row can be clicked while the main window is showing Home in the
    /// hidden-destination sheet. `goClosingModal(to:)` reads "the sheet already shows the destination" as "nothing moved" and
    /// closes it, which would raise the main window with no Home in it.
    func test_reopen_whenHomeIsAlreadyTheModal_leavesItOpen() {
        let settings = hiddenSettings()
        let navigation = NavigationState()
        navigation.selectedTab = .settings
        navigation.publish(visibleDestinations: [.library, .settings])
        navigation.modalDestination = .home

        GetStartedReopen.perform(settings: settings, navigation: navigation)

        XCTAssertEqual(settings.getStarted.status, .active)
        XCTAssertEqual(navigation.modalDestination, .home, "Home is already presented: leave it there")
    }

    /// Settings itself can be the hidden-destination sheet: a tab switch behind it would leave the sheet open on top.
    func test_reopen_fromTheHiddenSettingsSheet_closesTheSheet_andShowsHome() {
        let settings = hiddenSettings()
        let navigation = NavigationState()
        navigation.selectedTab = .library
        navigation.publish(visibleDestinations: [.home, .library])
        navigation.modalDestination = .settings

        GetStartedReopen.perform(settings: settings, navigation: navigation)

        XCTAssertEqual(navigation.selectedTab, .home)
        XCTAssertNil(navigation.modalDestination, "the Settings sheet closes so Home is what the listener sees")
    }

    func test_reopen_clearsTheDeviceMarks_butNeverTheFacts() {
        let settings = hiddenSettings()
        settings.recordPlaybackStarted()

        GetStartedReopen.perform(settings: settings, navigation: NavigationState())

        XCTAssertEqual(settings.getStarted, GetStartedRecord(status: .active, handTicks: [], sawExample: false, sawEverywhere: false))
        XCTAssertEqual(settings.hasEverPlayed, true, "a reopen never clears the played latch")
    }

    func test_reopen_withNoNavigation_stillBringsTheCardBack() {
        let settings = hiddenSettings()

        GetStartedReopen.perform(settings: settings, navigation: nil)

        XCTAssertEqual(settings.getStarted.status, .active)
    }

    // MARK: - Where the row sits

    func test_settingsAbout_hostsTheRow() throws {
        let view = SourceScanning.prepared(try source("YourPods/YourPods/Views/SettingsView.swift"), keepStrings: true)
        let gate = try XCTUnwrap(SourceScanning.indices(of: "if pane.shows(.about) {", in: view).first, "the About gate is there")
        let open = try XCTUnwrap(view[gate...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(view, open: open))
        let row = try XCTUnwrap(SourceScanning.indices(of: "GetStartedSettingsRow()", in: view).first, "SettingsView draws the row")
        XCTAssertTrue(row > open && row < close, "the row is inside `if pane.shows(.about) {`")
        let build = try XCTUnwrap(SourceScanning.indices(of: "Text(\"Build\")", in: view).first)
        XCTAssertGreaterThan(row, build, "after the Build line")
        XCTAssertEqual(SourceScanning.indices(of: "GetStartedSettingsRow()", in: view).count, 1, "one row")
    }

    /// The Mac Settings window is its own scene and the hidden-Settings sheet inherits no menu bar lifecycle, so a required
    /// read of either object traps there (a crash class that has shipped before).
    func test_row_readsNavigationAndTheMacLifecycle_asOptionals() throws {
        let row = try source("YourPods/YourPods/Views/Settings/GetStartedSettingsRow.swift")
        let compact = row.filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains("@Environment(NavigationState.self)privatevarnavigationState:NavigationState?"))
        XCTAssertTrue(compact.contains("@Environment(MacMenuBarLifecycle.self)privatevarlifecycle:MacMenuBarLifecycle?"))
        XCTAssertTrue(compact.contains("lifecycle.raiseMainWindow()"), "on the Mac the main window comes forward")
        XCTAssertTrue(compact.contains("GetStartedReopen.perform(settings:settings,navigation:navigationState)"))
    }
}
