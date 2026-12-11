import XCTest
@testable import YourPods

/// The tip catalog's rows: which feature retires which tip, and what each tip offers. Later tips extend the tables.
@MainActor
final class TipCatalogTests: XCTestCase {

    // MARK: - Retirement

    func test_retiredBy_mapsEachFeature() {
        let rows: [(TipFeature, [String])] = [
            (.perShowSkipDistance, ["perShowSkip"]),
            (.perShowSpeed, ["speedForEpisode"]),
            (.perShowSoundOption, ["soundOptions"]),
            (.podcastSettingsOpened, ["podcastSettings"]),
            (.automaticSleepTimer, ["automaticSleepTimer"]),
            (.newEpisodeNotifications, ["newEpisodeNotifications"]),
            (.upNextArranged, ["upNextGestures"]),
            (.groups, ["groups"]),
        ]
        for (feature, ids) in rows {
            XCTAssertEqual(YourPodsTipCatalog.tips(retiredBy: feature).map(\.id), ids, "\(feature)")
        }
    }

    /// The events each tip's rules count. `TipsCenter.record` donates an event only while a tip that counts it can still
    /// show; `TipRuleThresholdGuardTests` checks this against each tip's `#Rule` source.
    func test_countedEvents_mapsEachEventToTheTipThatCountsIt() {
        let rows: [(TipEvent, [String])] = [
            (.skipButtonTapped, ["perShowSkip"]),
            (.speedPicked, ["speedForEpisode"]),
            (.soundOptionToggled, ["soundOptions"]),
            (.sleepTimerStartedFromSheet, ["automaticSleepTimer"]),
            (.showPageVisited, ["podcastSettings"]),
        ]
        for (event, ids) in rows {
            XCTAssertEqual(YourPodsTipCatalog.all.filter { type(of: $0).countedEvents.contains(event) }.map(\.id), ids, "\(event)")
        }
    }

    func test_catalog_listsTheTipsInOrder() {
        XCTAssertEqual(YourPodsTipCatalog.all.map(\.id), ["perShowSkip", "speedForEpisode", "soundOptions", "automaticSleepTimer",
                                                          "podcastSettings", "newEpisodeNotifications", "upNextGestures", "groups"])
    }

    func test_catalog_holdsAllEightTipsOfBatchOne() {
        XCTAssertEqual(YourPodsTipCatalog.all.count, 8)
        XCTAssertEqual(Set(YourPodsTipCatalog.all.map(\.id)).count, 8, "ids are unique")
    }

    // MARK: - Tip 1: per-show skip distances

    func test_perShowSkip_offersShowSettingsThenDontShowTips() {
        XCTAssertEqual(PerShowSkipTip().actions.map(\.id), ["tips.showSettings", "tips.dontShow"])
    }

    func test_perShowSkip_hasTheGateThenItsTwoRules() {
        // The gate, then "the playing show is followed", then the skip-tap count (TipRuleThresholdGuardTests pins its
        // literal).
        XCTAssertEqual(PerShowSkipTip().rules.count, 3)
    }

    // MARK: - Tip 2: this speed is for this episode

    func test_speedForEpisode_offersShowSettingsThenDontShowTips() {
        XCTAssertEqual(SpeedForEpisodeTip().actions.map(\.id), ["tips.showSettings", "tips.dontShow"])
    }

    func test_speedForEpisode_hasTheGateThenItsTwoRules() {
        // The gate, then "the playing show is followed", then the speed-pick count (TipRuleThresholdGuardTests pins its
        // literal).
        XCTAssertEqual(SpeedForEpisodeTip().rules.count, 3)
    }

    // MARK: - Tip 3: sound options per show

    func test_soundOptions_offersShowSettingsThenDontShowTips() {
        XCTAssertEqual(SoundOptionsTip().actions.map(\.id), ["tips.showSettings", "tips.dontShow"])
    }

    func test_soundOptions_hasTheGateThenItsTwoRules() {
        // The gate, then "the playing show is followed", then the toggle count (TipRuleThresholdGuardTests pins its
        // literal).
        XCTAssertEqual(SoundOptionsTip().rules.count, 3)
    }

    // MARK: - Tips 4 to 8: actions and rules

    func test_laterTips_offerTheirOwnActionThenDontShowTips() {
        let rows: [(any YourPodsTip, [String])] = [
            // Got It closes just this tip: a tip with no action of its own would otherwise offer only "Don't Show Tips" as
            // its prominent button.
            (AutomaticSleepTimerTip(), ["tips.gotIt", "tips.dontShow"]),
            (PodcastSettingsTip(), ["tips.showSettings", "tips.dontShow"]),
            (NotificationsTip(), ["tips.turnOn", "tips.dontShow"]),
            (UpNextGesturesTip(), ["tips.gotIt", "tips.dontShow"]),
            (GroupsTip(), ["tips.organizeByGenre", "tips.dontShow"]),
        ]
        for (tip, ids) in rows {
            XCTAssertEqual(tip.actions.map(\.id), ids, tip.id)
        }
    }

    func test_laterTips_haveTheGateThenOneRule() {
        // The gate, then the tip's one condition: an event count (TipRuleThresholdGuardTests pins its literal) or the tip's
        // own eligibility parameter, which its screen works out.
        for tip in [AutomaticSleepTimerTip(), PodcastSettingsTip(), NotificationsTip(), UpNextGesturesTip(), GroupsTip()] as [any YourPodsTip] {
            XCTAssertEqual(tip.rules.count, 2, tip.id)
        }
    }
}
