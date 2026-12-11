import XCTest
@testable import YourPods

/// The Quick Actions catalog, what the layout draws, and what each action does.
/// Effects are computed by a pure function so the branching is testable without
/// standing up a player.
final class QuickActionsTests: XCTestCase {

    // MARK: - Defaults reproduce today's Home

    func test_visibleActions_ofTheSeed_areTodaysTwoButtons() {
        XCTAssertEqual(QuickActionType.visibleActions(from: LayoutCatalog.quickActions),
                       [.refreshSync, .addPodcast])
    }

    func test_visibleActions_respectLayoutOrder() {
        let layout = [
            LayoutItem("search", visible: true),
            LayoutItem("refreshSync", visible: true),
            LayoutItem("addPodcast", visible: false)
        ]
        XCTAssertEqual(QuickActionType.visibleActions(from: layout), [.search, .refreshSync])
    }

    func test_visibleActions_skipUnknownEntries() {
        let layout = [LayoutItem("teleport", visible: true), LayoutItem("search", visible: true)]
        XCTAssertEqual(QuickActionType.visibleActions(from: layout), [.search])
    }

    func test_everyAction_hasATitleAndIcon() {
        for action in QuickActionType.allCases {
            XCTAssertFalse(String(localized: action.title).isEmpty, "\(action.rawValue) has no title")
            XCTAssertFalse(action.icon.isEmpty, "\(action.rawValue) has no icon")
        }
    }

    // MARK: - Effects

    func test_navigationActions_targetTheRightDestination() {
        let cases: [(QuickActionType, TabDestination)] = [
            (.addPodcast, .addPodcasts), (.search, .addPodcasts),
            (.notes, .notes), (.downloads, .downloads), (.history, .history)
        ]
        for (action, destination) in cases {
            XCTAssertEqual(QuickActionRunner.effect(for: action, 
                                                     hasCurrentEpisode: false, queueCount: 0),
                           .navigate(destination), "\(action.rawValue) should route to \(destination.rawValue)")
        }
    }

    func test_refreshSync_runsASync() {
        XCTAssertEqual(QuickActionRunner.effect(for: .refreshSync, 
                                                 hasCurrentEpisode: false, queueCount: 0),
                       .refreshAndSync)
    }

    /// Resume toggles the loaded episode. With nothing loaded it starts the top
    /// of Up Next instead of doing nothing, which is what "Resume" means to a
    /// user with a queue.
    func test_resume_togglesWhenAnEpisodeIsLoaded() {
        XCTAssertEqual(QuickActionRunner.effect(for: .resume, 
                                                 hasCurrentEpisode: true, queueCount: 3),
                       .togglePlayPause)
        XCTAssertEqual(QuickActionRunner.effect(for: .resume, 
                                                 hasCurrentEpisode: true, queueCount: 3),
                       .togglePlayPause)
    }

    func test_resume_startsTheQueue_whenNothingIsLoaded() {
        XCTAssertEqual(QuickActionRunner.effect(for: .resume, 
                                                 hasCurrentEpisode: false, queueCount: 3),
                       .playTopOfQueue)
    }

    /// EDGE: nothing loaded and an empty queue. Doing nothing is correct, but it
    /// must be an explicit outcome rather than an unhandled branch.
    func test_resume_doesNothing_whenThereIsNothingToPlay() {
        XCTAssertEqual(QuickActionRunner.effect(for: .resume, 
                                                 hasCurrentEpisode: false, queueCount: 0),
                       .none)
    }

    func test_sleepTimer_presentsItsSheet() {
        XCTAssertEqual(QuickActionRunner.effect(for: .sleepTimer, 
                                                 hasCurrentEpisode: true, queueCount: 1),
                       .presentSleepTimer)
    }

    func test_shuffleUpNext_shufflesOnlyWhenThereIsSomethingToShuffle() {
        XCTAssertEqual(QuickActionRunner.effect(for: .shuffleUpNext, 
                                                 hasCurrentEpisode: false, queueCount: 5),
                       .shuffleQueue)
        XCTAssertEqual(QuickActionRunner.effect(for: .shuffleUpNext, 
                                                 hasCurrentEpisode: false, queueCount: 1),
                       .none, "a one-item queue has no meaningful shuffle")
        XCTAssertEqual(QuickActionRunner.effect(for: .shuffleUpNext, 
                                                 hasCurrentEpisode: false, queueCount: 0),
                       .none)
    }

    func test_importOPML_andListeningStats_presentTheirSheets() {
        XCTAssertEqual(QuickActionRunner.effect(for: .importOPML, 
                                                 hasCurrentEpisode: false, queueCount: 0),
                       .presentImport)
        XCTAssertEqual(QuickActionRunner.effect(for: .listeningStats, 
                                                 hasCurrentEpisode: false, queueCount: 0),
                       .presentListeningStats)
    }

    /// Every action must produce an effect. A missing case would be a button
    /// that does nothing, with no error anywhere.
    func test_everyAction_hasAnEffectInSomeState() {
        for action in QuickActionType.allCases {
            let effect = QuickActionRunner.effect(for: action, 
                                                   hasCurrentEpisode: true, queueCount: 5)
            XCTAssertNotEqual(effect, .none, "\(action.rawValue) does nothing even in a fully-loaded state")
        }
    }

    // MARK: - Editor rows

    func test_editorRows_listEveryActionInLayoutOrder() {
        let rows = QuickActionsSettingsView.rows(layout: LayoutCatalog.quickActions)
        XCTAssertEqual(rows.count, QuickActionType.allCases.count)
        XCTAssertEqual(rows.map(\.item.type), LayoutCatalog.quickActions.map(\.type))
        XCTAssertTrue(rows.allSatisfy { !$0.isPinned }, "no Quick Action is pinned")
    }

    func test_editorRows_skipUnknownEntries() {
        let rows = QuickActionsSettingsView.rows(layout: [LayoutItem("teleport", visible: true)])
        XCTAssertTrue(rows.isEmpty)
    }
}
