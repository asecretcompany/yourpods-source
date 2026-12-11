import XCTest
@testable import YourPods

/// `NavigationState.publish` must never move the tab selection in the same
/// SwiftUI commit as the structural change that prompted it.
///
/// It is called from `ContentView`'s `.onChange(of: settingsManager.navItemsLayout)`
/// — the same value that decides which children the `TabView` renders. Writing
/// `selectedTab` (and, on the modal branch, also dismissing a live `.sheet`)
/// from inside that change put two structural mutations into one commit. The
/// 26.9 crash report is UIKit running a `_UITabCrossFadeTransition` against a
/// tab bar mid-rebuild, tripping the `UINavigationBar layoutSubviews` ObjC
/// assertion.
///
/// The layout does not have to be edited on *this* device for that to happen:
/// `SettingsManager` applies an inbound `navItems` from sync, so another
/// device's edit reaches this code path with no user interaction here at all.
///
/// One frame where `selectedTab` names a tab that is no longer rendered is
/// survivable — SwiftUI falls back to the first child. The crash is not.
@MainActor
final class NavigationStateDeferredSelectionTests: XCTestCase {

    private func makeState(selected: TabDestination,
                           visible: [TabDestination] = []) -> NavigationState {
        let state = NavigationState()
        state.selectedTab = selected
        state.visibleDestinations = visible
        return state
    }

    func test_containerPublication_doesNotPromoteOpenModal() {
        let nav = makeState(selected: .home, visible: [.home, .settings])
        nav.modalDestination = .notes
        nav.publish(visibleDestinations: [.home, .notes, .settings], reason: .containerChange)
        XCTAssertEqual(nav.modalDestination, .notes)
        XCTAssertEqual(nav.selectedTab, .home)
        XCTAssertNil(nav.pendingSelection)
    }

    func test_rapidContainerPublications_cancelStalePendingSelection() {
        let nav = makeState(selected: .notes, visible: [.home, .notes, .settings])
        nav.publish(visibleDestinations: [.home, .settings], reason: .containerChange)
        XCTAssertEqual(nav.pendingSelection, .home)
        nav.publish(visibleDestinations: [.home, .notes, .settings], reason: .containerChange)
        nav.applyPendingSelection()
        XCTAssertEqual(nav.selectedTab, .notes)
        XCTAssertNil(nav.pendingSelection)
    }

    // MARK: - The modal branch (the crashing one)

    /// A destination presented modally because its tab was hidden, now visible
    /// again. The sheet must go away in this commit; the tab move must not.
    func test_modalBecomingVisible_dismissesTheSheetNow_butDefersTheTabMove() {
        let state = makeState(selected: .home)
        state.modalDestination = .downloads

        state.publish(visibleDestinations: [.home, .downloads, .settings])

        XCTAssertNil(state.modalDestination,
                     "the sheet dismissal is the change the user asked for — it stays in this commit")
        XCTAssertEqual(state.selectedTab, .home,
                       "moving the selection here puts a sheet dismissal and a tab change in one commit — that is the crash")
        XCTAssertEqual(state.pendingSelection, .downloads,
                       "the tab move must be recorded for a later update pass, not dropped")
    }

    func test_modalBecomingVisible_movesTheTabOnTheFollowingPass() {
        let state = makeState(selected: .home)
        state.modalDestination = .downloads

        state.publish(visibleDestinations: [.home, .downloads, .settings])
        state.applyPendingSelection()

        XCTAssertEqual(state.selectedTab, .downloads, "the user still lands on the tab their sheet became")
        XCTAssertNil(state.pendingSelection, "applying must consume the decision")
        XCTAssertNil(state.modalDestination)
    }

    // MARK: - The reconciliation branch

    /// The current tab was hidden. Same rule: the tab set and the selection
    /// must not move together.
    func test_selectedTabDisappearing_defersTheFallbackSelection() {
        let state = makeState(selected: .downloads, visible: [.home, .downloads])

        state.publish(visibleDestinations: [.home, .settings])

        XCTAssertEqual(state.selectedTab, .downloads,
                       "still naming the departed tab for one frame — SwiftUI falls back to the first child, which is survivable")
        XCTAssertEqual(state.visibleDestinations, [.home, .settings], "the data half is not deferred")
        XCTAssertEqual(state.pendingSelection, .home)

        state.applyPendingSelection()

        XCTAssertEqual(state.selectedTab, .home)
    }

    // MARK: - No spurious moves

    func test_publish_decidesNothing_whenTheSelectedTabIsStillVisible() {
        let state = makeState(selected: .home, visible: [.home, .settings])

        state.publish(visibleDestinations: [.home, .library, .settings])

        XCTAssertEqual(state.selectedTab, .home)
        XCTAssertNil(state.pendingSelection, "nothing structural changed for the selection")
    }

    /// EDGE: a decision that is overtaken before it is applied must be dropped,
    /// not fired. Publishing `[.library, .settings]` while on `.downloads`
    /// queues `.library`; a second publish that brings `.downloads` back makes
    /// that move wrong.
    func test_aDeferredMoveIsAbandoned_whenTheNextPublishMakesItUnnecessary() {
        let state = makeState(selected: .downloads, visible: [.home, .downloads])

        state.publish(visibleDestinations: [.library, .settings])
        XCTAssertEqual(state.pendingSelection, .library)

        state.publish(visibleDestinations: [.downloads, .settings])
        state.applyPendingSelection()

        XCTAssertEqual(state.selectedTab, .downloads,
                       "the tab came back before the deferred move ran — moving to .library now would eject the user from the tab they are on")
        XCTAssertNil(state.pendingSelection)
    }

    /// An empty set means "not published yet", not "everything is hidden".
    func test_publish_decidesNothing_forANotYetPublishedSet() {
        let state = makeState(selected: .downloads, visible: [.home])
        state.modalDestination = .downloads

        state.publish(visibleDestinations: [])

        XCTAssertEqual(state.selectedTab, .downloads)
        XCTAssertEqual(state.modalDestination, .downloads,
                       "an unpublished set must not be read as 'your sheet's tab came back'")
        XCTAssertNil(state.pendingSelection)
    }

    /// EDGE: two publishes before the pass drains — the later one wins rather
    /// than the user being bounced through a stale tab.
    func test_backToBackPublishes_landOnTheLatestSelection() {
        let state = makeState(selected: .downloads, visible: [.home, .downloads])

        state.publish(visibleDestinations: [.library, .settings])
        state.publish(visibleDestinations: [.history, .settings])
        state.applyPendingSelection()

        XCTAssertEqual(state.selectedTab, .history,
                       "the last published set is the one on screen; selecting .library would name a tab that is already gone again")
    }

    func test_applyingWithNothingPending_isANoOp() {
        let state = makeState(selected: .home, visible: [.home])

        state.applyPendingSelection()

        XCTAssertEqual(state.selectedTab, .home)
    }

    // MARK: - Something has to actually apply it

    /// A deferred decision nothing applies is a tab that never moves — the
    /// user's sheet dismisses and they are left on the wrong screen.
    ///
    /// Pinned at the source level for the same reason `PodcastDetailViewLayoutTests`
    /// is: `ContentView` has six environment dependencies, and standing all of
    /// them up to observe one `.onChange` risks the documented SwiftUI env-trap
    /// crash class for no extra confidence.
    func test_contentView_appliesTheDeferredSelection() throws {
        let source = try Self.contentViewSource()

        XCTAssertTrue(source.contains("onChange(of: nav.pendingSelection)"),
                      "ContentView must observe pendingSelection — nothing else drives the deferred tab move")
        XCTAssertTrue(source.contains("applyPendingSelection()"),
                      "ContentView must apply the deferred selection")
    }

    /// And it must apply it *off* the observing pass. Calling
    /// `applyPendingSelection()` straight from the `.onChange` body would fold
    /// the tab move back into the update it was split out of.
    func test_contentView_appliesTheSelectionOffTheObservingPass() throws {
        let source = try Self.contentViewSource()
        let marker = "onChange(of: nav.pendingSelection)"
        guard let range = source.range(of: marker) else {
            return XCTFail("ContentView no longer observes pendingSelection")
        }
        let handler = String(source[range.upperBound...].prefix(400))

        XCTAssertTrue(handler.contains("DispatchQueue.main.async"),
                      "the apply must be hopped to a later turn, not run inline in the observing pass")
    }

    private static func contentViewSource() throws -> String {
        let thisFile = URL(fileURLWithPath: #filePath)
        let root = thisFile.deletingLastPathComponent().deletingLastPathComponent()
        let url = root
            .appendingPathComponent("YourPods/YourPods/Views/ContentView.swift")
        return try String(contentsOf: url, encoding: .utf8)
    }
}
