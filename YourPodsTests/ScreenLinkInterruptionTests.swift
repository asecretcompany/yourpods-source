import XCTest
@testable import YourPods

/// A `yourpods://screen` link comes from anywhere (an app, a web page, a What's New card), so it must never disturb a listener
/// mid-task: it does nothing under the onboarding cover, and nothing while the hidden-destination sheet is up or still going, rather
/// than replacing that sheet (Settings opened modally would lose unsaved edits). Share links are not changed by this.
@MainActor
final class ScreenLinkInterruptionTests: XCTestCase {

    /// Settings is hidden from the tab bar, so it opens in the hidden-destination sheet.
    private let tabBar: [TabDestination] = [.home, .library, .upNext, .addPodcasts]

    func test_screenLink_beforeOnboardingCompletes_doesNothing() {
        let table: [(why: String, visible: [TabDestination])] = [
            ("downloads hidden: no sheet under the onboarding cover", tabBar),
            ("downloads in the tab bar: no tab switch either", tabBar + [.downloads]),
        ]
        for row in table {
            let nav = NavigationState(startPage: "home", visible: row.visible)
            nav.isOnboardingComplete = { false }
            nav.apply(.screen(.downloads))
            XCTAssertEqual(nav.selectedTab, .home, row.why)
            XCTAssertNil(nav.modalDestination, row.why)

            // Control: the same link opens once onboarding is done.
            nav.isOnboardingComplete = { true }
            nav.apply(.screen(.downloads))
            XCTAssertTrue(nav.modalDestination == .downloads || nav.selectedTab == .downloads, "\(row.why): control did not open")
        }
    }

    func test_screenLink_whileTheHiddenDestinationSheetIsUp_leavesItInPlace() {
        let table: [(why: String, screen: DeepLinkScreen, visible: [TabDestination])] = [
            ("a hidden screen does not replace the sheet", .downloads, tabBar),
            ("a visible tab does not switch behind the sheet", .downloads, tabBar + [.downloads]),
            ("Ultra does not replace the sheet", .ultra, tabBar),
        ]
        for row in table {
            let nav = NavigationState(startPage: "home", visible: row.visible)
            nav.modalDestination = .settings
            nav.modalDidAppear()
            nav.apply(.screen(row.screen))
            XCTAssertEqual(nav.modalDestination, .settings, row.why)
            XCTAssertEqual(nav.selectedTab, .home, row.why)
        }
    }

    func test_screenLink_whileTheSheetIsStillGoing_doesNothing_andIsNotHeld() {
        let nav = NavigationState(startPage: "home", visible: tabBar)
        nav.modalDestination = .settings
        nav.modalDidAppear()
        nav.modalDestination = nil          // swiped down; its content has not gone yet
        XCTAssertTrue(nav.isClosingModal)
        nav.apply(.screen(.downloads))
        XCTAssertNil(nav.modalDestination)
        nav.modalDidDisappear()
        XCTAssertNil(nav.modalDestination, "an ignored screen link is not held for later")
        XCTAssertEqual(nav.selectedTab, .home)
    }

    /// Share links keep their behaviour: a preview sheet is still raised while the hidden-destination sheet is up.
    func test_shareLink_whileTheSheetIsUp_isUnchanged() {
        let nav = NavigationState(startPage: "home", visible: tabBar)
        nav.isOnboardingComplete = { false }
        nav.modalDestination = .settings
        nav.apply(.knownPodcast(feed: "https://f/show.xml"))
        XCTAssertEqual(nav.knownPodcastFeedToOpen, "https://f/show.xml")
        XCTAssertEqual(nav.modalDestination, .settings)
    }
}
