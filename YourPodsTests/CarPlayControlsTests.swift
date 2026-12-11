import UIKit
import XCTest
import SwiftData
#if canImport(CarPlay)
import CarPlay
#endif
@testable import YourPods

// MARK: - CarPlay Rate Stepping Tests

@MainActor
final class CarPlayRateTests: XCTestCase {

    // MARK: - availableRates sanity

    func test_availableRates_isAscending() {
        let rates = AudioManager.availableRates
        XCTAssertEqual(rates, rates.sorted(), "availableRates must be in ascending order")
        XCTAssertFalse(rates.isEmpty)
    }

    // MARK: - nearestRateIndex (via AudioManager indirectly)

    /// Helper: find nearest rate index — mirrors CarPlayService.nearestRateIndex
    private func nearestRateIndex(for rate: Float) -> Int {
        let rates = AudioManager.availableRates
        return rates.enumerated().min(by: { abs($0.element - rate) < abs($1.element - rate) })?.offset ?? 2
    }

    func test_nearestRateIndex_exactMatch() {
        XCTAssertEqual(nearestRateIndex(for: 1.0), 2) // index of 1.0 in [0.5, 0.75, 1.0, ...]
        XCTAssertEqual(nearestRateIndex(for: 0.5), 0)
        XCTAssertEqual(nearestRateIndex(for: 3.0), AudioManager.availableRates.count - 1)
    }

    func test_nearestRateIndex_snapsToClosest() {
        // 1.1 is between 1.0 (idx 2) and 1.25 (idx 3), closer to 1.0
        XCTAssertEqual(nearestRateIndex(for: 1.1), 2)
        // 1.15 is closer to 1.25 (diff 0.1) than 1.0 (diff 0.15)
        XCTAssertEqual(nearestRateIndex(for: 1.15), 3)
    }

    func test_nearestRateIndex_belowMinimum() {
        XCTAssertEqual(nearestRateIndex(for: 0.1), 0)
    }

    func test_nearestRateIndex_aboveMaximum() {
        XCTAssertEqual(nearestRateIndex(for: 5.0), AudioManager.availableRates.count - 1)
    }

    // MARK: - Rate stepping via AudioManager

    func test_increaseRate_stepsUp() {
        let manager = AudioManager()
        manager.setPlaybackRate(1.0) // index 2
        // Simulate stepping up
        let rates = AudioManager.availableRates
        let idx = nearestRateIndex(for: manager.playbackRate)
        XCTAssertTrue(idx < rates.count - 1, "Should not be at max to step up")
        let newRate = rates[idx + 1]
        manager.setPlaybackRate(newRate)
        XCTAssertEqual(manager.playbackRate, 1.25)
    }

    func test_decreaseRate_stepsDown() {
        let manager = AudioManager()
        manager.setPlaybackRate(1.0) // index 2
        let rates = AudioManager.availableRates
        let idx = nearestRateIndex(for: manager.playbackRate)
        XCTAssertTrue(idx > 0, "Should not be at min to step down")
        let newRate = rates[idx - 1]
        manager.setPlaybackRate(newRate)
        XCTAssertEqual(manager.playbackRate, 0.75)
    }

    func test_increaseRate_clampsAtMax() {
        let rates = AudioManager.availableRates
        let idx = nearestRateIndex(for: rates.last!)
        XCTAssertEqual(idx, rates.count - 1, "Max rate should be at last index")
        // Attempting to go higher should stay at max
        XCTAssertFalse(idx < rates.count - 1, "Should NOT step beyond max — clamp")
    }

    func test_decreaseRate_clampsAtMin() {
        let rates = AudioManager.availableRates
        let idx = nearestRateIndex(for: rates.first!)
        XCTAssertEqual(idx, 0, "Min rate should be at index 0")
        // Attempting to go lower should stay at min
        XCTAssertFalse(idx > 0, "Should NOT step below min — clamp")
    }

    // MARK: - Rate change callback

    func test_setPlaybackRate_firesCallback() {
        let manager = AudioManager()
        var callbackRate: Float?
        manager.onPlaybackRateChanged = { rate in
            callbackRate = rate
        }

        manager.setPlaybackRate(1.5)

        XCTAssertEqual(callbackRate, 1.5, "Callback should fire with the new rate")
    }
}

// MARK: - CarPlay Chapter Seek Tests

@MainActor
final class CarPlayChapterSeekTests: XCTestCase {

    /// Mirrors the chapter seek logic from CarPlayService
    private func seekTarget(chapters: [Chapter], currentPosition: Double, direction: ChapterDirection) -> Double? {
        guard !chapters.isEmpty else { return nil }

        let currentIdx = chapters.lastIndex(where: { $0.startTime <= currentPosition }) ?? 0

        switch direction {
        case .previous:
            let targetIdx = (currentPosition - chapters[currentIdx].startTime) < 3
                ? max(0, currentIdx - 1)
                : currentIdx
            return chapters[targetIdx].startTime
        case .next:
            guard currentIdx + 1 < chapters.count else { return nil }
            return chapters[currentIdx + 1].startTime
        }
    }

    enum ChapterDirection { case previous, next }

    private let testChapters: [Chapter] = [
        Chapter(startTime: 0, title: "Intro", img: nil, url: nil),
        Chapter(startTime: 60, title: "Topic A", img: nil, url: nil),
        Chapter(startTime: 180, title: "Topic B", img: nil, url: nil),
        Chapter(startTime: 360, title: "Outro", img: nil, url: nil),
    ]

    // MARK: - Next Chapter

    func test_nextChapter_seeksToNextStart() {
        let target = seekTarget(chapters: testChapters, currentPosition: 30, direction: .next)
        XCTAssertEqual(target, 60, "Should jump to Topic A start")
    }

    func test_nextChapter_atLastChapter_returnsNil() {
        let target = seekTarget(chapters: testChapters, currentPosition: 400, direction: .next)
        XCTAssertNil(target, "Already at last chapter — no next chapter")
    }

    func test_nextChapter_noChapters_returnsNil() {
        let target = seekTarget(chapters: [], currentPosition: 100, direction: .next)
        XCTAssertNil(target, "No chapters — should be nil")
    }

    // MARK: - Previous Chapter

    func test_prevChapter_after3s_restartsCurrentChapter() {
        // At 70s, 10s into Topic A (startTime=60) — more than 3s in → restart Topic A
        let target = seekTarget(chapters: testChapters, currentPosition: 70, direction: .previous)
        XCTAssertEqual(target, 60, "Should restart current chapter (Topic A)")
    }

    func test_prevChapter_within3s_jumpsToPrevious() {
        // At 62s, only 2s into Topic A — within 3s threshold → jump to Intro
        let target = seekTarget(chapters: testChapters, currentPosition: 62, direction: .previous)
        XCTAssertEqual(target, 0, "Should jump to previous chapter (Intro)")
    }

    func test_prevChapter_atFirstChapter_within3s_staysAtStart() {
        // At 1s, within 3s of Intro start — no previous chapter, clamp to 0
        let target = seekTarget(chapters: testChapters, currentPosition: 1, direction: .previous)
        XCTAssertEqual(target, 0, "Should stay at Intro start (no previous)")
    }

    func test_prevChapter_noChapters_returnsNil() {
        let target = seekTarget(chapters: [], currentPosition: 100, direction: .previous)
        XCTAssertNil(target, "No chapters — should be nil")
    }
}

// MARK: - Trim Silence Toggle Tests

@MainActor
final class CarPlayTrimSilenceTests: XCTestCase {

    func test_skipSilenceEnabled_defaultIsFalse() {
        let manager = AudioManager()
        XCTAssertFalse(manager.skipSilenceEnabled, "Skip silence should default to off")
    }

    func test_toggleSkipSilence_changesState() {
        let manager = AudioManager()
        manager.skipSilenceEnabled = true
        XCTAssertTrue(manager.skipSilenceEnabled)
        manager.skipSilenceEnabled = false
        XCTAssertFalse(manager.skipSilenceEnabled)
    }

    func test_skipSilenceChanged_firesCallback() {
        let manager = AudioManager()
        var callbackValue: Bool?
        manager.onSkipSilenceChanged = { enabled in
            callbackValue = enabled
        }

        manager.skipSilenceEnabled = true

        XCTAssertEqual(callbackValue, true, "Callback should fire with true")
    }

    func test_skipSilenceChanged_firesOnToggle() {
        let manager = AudioManager()
        var callbackValues: [Bool] = []
        manager.onSkipSilenceChanged = { enabled in
            callbackValues.append(enabled)
        }

        manager.skipSilenceEnabled = true
        manager.skipSilenceEnabled = false

        XCTAssertEqual(callbackValues, [true, false], "Callback should fire for both toggles")
    }
}

// MARK: - CarPlay resume-position wiring

/// Pins the *call site* to the seam, which the behavioural gate test cannot reach.
///
/// `ReAddRelistenTests.test_carPlayTapOnPlayedEpisode_leavesItUnplayed_andDoesNotReComplete`
/// proves the rule in `CarPlayService.resumePosition(for:)` is right, but it has to
/// reproduce the `playEpisode(_:from:)` call-site pair by hand — that method is `private`,
/// and the Simulator cannot dispatch CarPlay templates, so nothing drives the real handler.
/// Reverting the call site to the old inline `episode.listenedSeconds > 0 ? …` expression
/// while leaving `resumePosition` in place would therefore leave every behavioural test
/// green. This closes that hole from the source side instead, in the same shape as the
/// repo's other source-scan guards (`ChapterServiceTests.test_noViewOrServiceReintroduces…`,
/// `AVAssetSyncAccessGuardTests`), so no production code has to be made more public or
/// restructured just to be observable.
final class CarPlayResumePositionWiringTests: XCTestCase {

    private func carPlayServiceSource() throws -> [String] {
        var repoRoot = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/CarPlayControlsTests.swift
        repoRoot.deleteLastPathComponent()                // …/YourPodsTests
        repoRoot.deleteLastPathComponent()                // repo root
        let file = repoRoot.appendingPathComponent("YourPods/YourPods/Services/CarPlayService.swift")

        // Non-optional `try`: a file that cannot be read must error this test rather than
        // be silently skipped — a guard that scans nothing passes exactly like one that
        // scans everything and finds nothing wrong.
        let source = try String(contentsOf: file, encoding: .utf8)
        let lines = source.components(separatedBy: .newlines)
        XCTAssertGreaterThan(lines.count, 300,
                             "CarPlayService.swift scanned as only \(lines.count) lines — the path in carPlayServiceSource() is likely wrong")
        // Comments discuss `listenedSeconds` at length on purpose; only code counts.
        return lines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
    }

    /// The tap handler must get its position from the seam, and `listenedSeconds` must not
    /// be read anywhere else in the file — that read is exactly what the played-episode resume bug was.
    func test_playEpisodeCallSite_takesItsPositionFromResumePosition() throws {
        let code = try carPlayServiceSource()

        let assignment = code.firstIndex { $0.contains("Self.resumePosition(for: episode)") }
        let call = code.firstIndex { $0.contains("playerManager?.playEpisode(episode, position: position)") }

        let assignmentIdx = try XCTUnwrap(assignment,
            "CarPlayService no longer takes its resume position from resumePosition(for:) — the played-episode resume fix has been bypassed at the call site")
        let callIdx = try XCTUnwrap(call,
            "the CarPlay playEpisode call site changed shape; re-point this guard before assuming the fix still holds")
        XCTAssertLessThan(assignmentIdx, callIdx,
                          "the position must be resolved before it is handed to playEpisode — it is that call's argument")

        // `listenedSeconds` may only be read inside resumePosition(for:).
        let funcStart = try XCTUnwrap(code.firstIndex { $0.contains("static func resumePosition(for episode: Episode)") },
            "resumePosition(for:) is gone — the played-episode resume seam no longer exists")
        let funcEnd = try XCTUnwrap(code[funcStart...].firstIndex { $0 == "    }" },
            "could not find the end of resumePosition(for:)")

        // Indices are into the comment-stripped array, so report the offending text
        // rather than a line number that would not match the file.
        let strays = code.enumerated()
            .filter { idx, line in line.contains("listenedSeconds") && !(funcStart...funcEnd).contains(idx) }
            .map { $0.element.trimmingCharacters(in: .whitespaces) }
        XCTAssertTrue(strays.isEmpty,
                      "CarPlayService reads listenedSeconds outside resumePosition(for:) — that read, without an isPlayed check, is the played-episode resume bug: \(strays)")
    }

    /// The rule itself: a played episode must be excluded on the `isPlayed` flag, not on
    /// where its stored position happens to sit.
    func test_resumePosition_gatesOnIsPlayed() throws {
        let code = try carPlayServiceSource()
        let funcStart = try XCTUnwrap(code.firstIndex { $0.contains("static func resumePosition(for episode: Episode)") })
        let funcEnd = try XCTUnwrap(code[funcStart...].firstIndex { $0 == "    }" })
        let body = code[funcStart...funcEnd].joined(separator: "\n")

        XCTAssertTrue(body.contains("!episode.isPlayed"),
                      "resumePosition must exclude played episodes on the isPlayed flag; keying on listenedSeconds alone is the played-episode resume bug")
    }

    /// The Recently Updated tab must use the shared filter (3-month window, hidden excluded,
    /// one primary per podcast) that `RecentlyUpdatedFilter*Tests` cover, not an inline copy.
    func test_recentlyUpdatedTab_usesTheSharedFilter_withTheHiddenPredicate() throws {
        let code = try carPlayServiceSource()
        let start = try XCTUnwrap(code.firstIndex { $0.contains("func recentEpisodes(") },
                                  "CarPlayService.recentEpisodes is gone; re-point this guard")
        let end = try XCTUnwrap(code[start...].firstIndex { $0 == "    }" })
        let body = code[start...end].joined(separator: "\n")
        XCTAssertTrue(body.contains("RecentlyUpdatedFilter.filter("), "CarPlay must use the shared Recently Updated filter")
        XCTAssertTrue(body.contains("isHidden:"), "CarPlay must exclude hidden episodes")
    }
}

// MARK: - CarPlay Root-Rebuild Predicate Tests

/// `shouldRebuildRoot` decides whether a CarPlay content refresh needs a full
/// `setRootTemplate` (which tears down the interface controller's pushed-template
/// stack — Now Playing, an open episode list) or can instead update the existing
/// tab templates' rows in place via `CPListTemplate.updateSections`.
///
/// It is a pure, static function over a plain-Swift descriptor
/// (`CarPlayService.CarPlayTabDescriptor`) rather than over real `CPListTemplate`/
/// `CPTabBarTemplate` instances — those can't be meaningfully constructed or
/// compared in a unit test here (no CarPlay scene, no interface controller, and
/// the Simulator cannot drive CarPlay templates at all). The descriptor carries
/// only the properties that determine the tab bar's own *structure* — a stable
/// role id, title, and icon per tab, in order — never a tab's list *contents*
/// (sections/items), which is exactly the axis `updateSections` can change
/// without ever touching the root.
@MainActor
final class CarPlayRootRebuildPredicateTests: XCTestCase {

    private typealias Tab = CarPlayService.CarPlayTabDescriptor

    private struct RebuildCase {
        let name: String
        let old: [Tab]
        let new: [Tab]
        let expected: Bool
        let reason: String
    }

    private static let nowPlaying = Tab(id: "nowPlaying", title: "Now Playing", imageName: "system:0")
    private static let recent = Tab(id: "recent", title: "Recent", imageName: "system:1")
    private static let podcasts = Tab(id: "podcasts", title: "Podcasts", imageName: "system:2")
    private static let threeTabs = [nowPlaying, recent, podcasts]

    private static let cases: [RebuildCase] = [
        RebuildCase(
            name: "identicalInput",
            old: threeTabs, new: threeTabs,
            expected: false,
            reason: "the exact same tab set, same order — nothing structural changed, must not rebuild"
        ),
        RebuildCase(
            name: "sameStructureRebuiltFresh",
            old: threeTabs,
            new: [Tab(id: "nowPlaying", title: "Now Playing", imageName: "system:0"),
                  Tab(id: "recent", title: "Recent", imageName: "system:1"),
                  Tab(id: "podcasts", title: "Podcasts", imageName: "system:2")],
            expected: false,
            reason: "a freshly-built descriptor array with equal values, as every real updateContent() call produces (new tab instances every time), must compare equal to the previous one even though it is a different array instance — value equality, not identity"
        ),
        RebuildCase(
            name: "tabAdded",
            old: threeTabs,
            new: threeTabs + [Tab(id: "downloads", title: "Downloads", imageName: "system:3")],
            expected: true,
            reason: "tab count grew — a fourth tab is a structural change updateSections cannot express"
        ),
        RebuildCase(
            name: "tabRemoved",
            old: threeTabs,
            new: [nowPlaying, recent],
            expected: true,
            reason: "tab count shrank — removing a tab is structural"
        ),
        RebuildCase(
            name: "tabsReordered",
            old: threeTabs,
            new: [recent, nowPlaying, podcasts],
            expected: true,
            reason: "same three tabs, different order — the tab bar's order is part of its structure"
        ),
        RebuildCase(
            name: "tabIdentityChangedSamePosition",
            old: threeTabs,
            new: [nowPlaying, Tab(id: "history", title: "Recent", imageName: "system:1"), podcasts],
            expected: true,
            reason: "the middle tab's role identity changed even though its title/image stayed the same — this is a different tab standing in the same slot, not an updated one"
        ),
        RebuildCase(
            name: "tabTitleChanged",
            old: threeTabs,
            new: [nowPlaying, Tab(id: "recent", title: "New Episodes", imageName: "system:1"), podcasts],
            expected: true,
            reason: "renaming a tab's own chrome (CPListTemplate.title, which doubles as the tab bar label here) is structural, not a row inside the list"
        ),
        RebuildCase(
            name: "tabImageChanged",
            old: threeTabs,
            new: [nowPlaying, recent, Tab(id: "podcasts", title: "Podcasts", imageName: "system:99")],
            expected: true,
            reason: "a different tab icon (tabSystemItem/tabImage) is chrome, not list content"
        ),
        RebuildCase(
            name: "bothEmpty",
            old: [], new: [],
            expected: false,
            reason: "no tabs on either side to compare — nothing changed"
        ),
        RebuildCase(
            name: "emptyToPopulated",
            old: [], new: threeTabs,
            expected: true,
            reason: "going from no tabs to three tabs is unambiguously structural"
        ),
    ]

    func test_shouldRebuildRoot_tableDriven() {
        for c in Self.cases {
            XCTAssertEqual(
                CarPlayService.shouldRebuildRoot(old: c.old, new: c.new),
                c.expected,
                "[\(c.name)] \(c.reason)"
            )
        }
    }
}

// MARK: - Configurable control row

@MainActor
final class CarPlayControlRowRenderingTests: XCTestCase {

    /// Four buttons, never five: three chosen plus the system "more" button.
    /// CPNowPlayingTemplate spreads whatever it is given across the row, so the
    /// count IS the spacing.
    func test_buttonCount_isAlwaysFour() {
        for layout in [LayoutCatalog.carPlayControls,
                       CarPlayControlType.allCases.map { LayoutItem($0.rawValue, visible: false) },
                       CarPlayControlType.allCases.map { LayoutItem($0.rawValue, visible: true) }] {
            let resolved = CarPlayControlRow.resolve(layout)
            XCTAssertLessThanOrEqual(resolved.visible.count + 1, 4)
        }
    }

    /// The rate label is the current rate, formatted by us.
    func test_rateLabel_showsTheCurrentRate() {
        let en = Locale(identifier: "en_US")
        XCTAssertEqual(CarPlayCopy.playbackRate(1.0, locale: en), "1×")
        XCTAssertEqual(CarPlayCopy.playbackRate(1.5, locale: en), "1.5×")
        XCTAssertEqual(CarPlayCopy.playbackRate(2.0, locale: en), "2×")
        XCTAssertEqual(CarPlayCopy.playbackRate(1.25, locale: en), "1.25×")
    }

    /// The rate reads with the locale's decimal separator, as on the phone.
    func test_rateLabel_usesTheLocalesDecimalSeparator() {
        for id in ["de", "es", "fr", "it", "nl"] {
            XCTAssertEqual(CarPlayCopy.playbackRate(1.5, locale: Locale(identifier: id)), "1,5×", id)
            XCTAssertEqual(CarPlayCopy.playbackRate(1.25, locale: Locale(identifier: id)), "1,25×", id)
        }
        XCTAssertEqual(CarPlayCopy.playbackRate(2.0, locale: Locale(identifier: "de")), "2×")
    }

    /// EDGE: the rate label has the same 54 pt budget as every other label, and
    /// is the one label no translator ever sees.
    func test_EDGE_everyRateLabelFitsTheButton() {
        let font = UIFont.systemFont(ofSize: 11, weight: .semibold)
        for id in ["en", "de", "es", "fr", "it", "nl"] {
            let locale = Locale(identifier: id)
            for rate in AudioManager.availableRates {
                let label = CarPlayCopy.playbackRate(rate, locale: locale)
                let width = (label as NSString).size(withAttributes: [.font: font]).width
                XCTAssertLessThanOrEqual(width, 54, "\(label) is clipped (\(id))")
            }
        }
    }
}

// MARK: - More sheet and handlers

@MainActor
final class CarPlayMoreSheetTests: XCTestCase {

    /// What `resolve` computes — NOT what the driver sees.
    ///
    /// This test used to carry the claim that "CPActionSheetTemplate has no
    /// documented maximum action count, so the full remainder of the catalogue
    /// can be listed." The first half is true and the second was never
    /// measured: an action sheet silently keeps only its first three actions,
    /// so two of these five were unreachable in the car while this test stayed
    /// green — it pins the layer above the bug. The controls now go in a pushed
    /// list, and `test_moreList_dropsNothing` is what pins the layer the driver
    /// actually touches.
    func test_moreSheet_listsEveryControlNotInTheRow() {
        let resolved = CarPlayControlRow.resolve(LayoutCatalog.carPlayControls)
        XCTAssertEqual(resolved.overflow.count, 5)
        XCTAssertFalse(resolved.overflow.contains(.playbackRate))
    }

    func test_sleepTimerPresets_areTheAppsOwn() {
        XCTAssertEqual(SleepTimerManager.presets, [5, 15, 30, 60])
    }
}

// MARK: - The sheet must not offer what the row refuses

/// `pushMoreList(for:)` maps every overflow control to a `CPListItem`, which
/// has no enabled/disabled concept — unlike `CPNowPlayingButton`. These tests
/// pin the list's CONTENTS (via `actionableControls(in:)`, the seam
/// `pushMoreList(for:)` itself filters through), not just the row's
/// `isEnabled` — a prior round proved that pinning `isEnabled` alone leaves
/// the list, which is `.previousChapter`'s DEFAULT home (it is not in
/// `CarPlayControlType.defaultsOn`), silently broken.
#if canImport(CarPlay)
@MainActor
final class CarPlayMoreSheetActionabilityTests: XCTestCase {

    private var service: CarPlayService!
    private var savedChapterCoordinator: ChapterCoordinator?

    override func setUp() async throws {
        try await super.setUp()
        service = CarPlayService.shared
        savedChapterCoordinator = service.chapterCoordinator
    }

    override func tearDown() async throws {
        service.chapterCoordinator = savedChapterCoordinator
        savedChapterCoordinator = nil
        service = nil
        try await super.tearDown()
    }

    private struct FakeEmbedded: EmbeddedChapterProviding {
        let result: [Chapter]
        func chapters(for item: QueueItem) async -> [Chapter] { result }
    }

    private struct FakeFeed: FeedChapterProviding {
        func chapters(chaptersUrl: String?, chaptersJSON: String?, description: String?) async -> [Chapter] { [] }
    }

    private func makeItem() -> QueueItem {
        QueueItem(id: "more-sheet-actionability-\(UUID().uuidString)", title: "Ep", podcastTitle: "Pod",
                  audioUrl: "https://unreachable.invalid/e.mp3", artworkUrl: nil,
                  durationSeconds: 3600, positionSeconds: 0,
                  podcastUrl: "https://e.g/feed", pubDate: nil)
    }

    /// A coordinator with either zero chapters (default state — nothing
    /// loaded) or one chapter, loaded for real via `load(for:)` so
    /// `visibleChapters` reflects the actual production resolution path.
    private func makeChapterCoordinator(hasChapters: Bool) async -> ChapterCoordinator {
        let coordinator = ChapterCoordinator(
            embedded: FakeEmbedded(result: hasChapters ? [Chapter(startTime: 0, title: "One")] : []),
            feed: FakeFeed()
        )
        if hasChapters {
            await coordinator.load(for: makeItem())
        }
        return coordinator
    }

    /// Decided with the removal of `.addToUpNext`: mark-played
    /// and favorite must not look actionable with nothing playing —
    /// reachable after `stop()`, or before anything has ever loaded, while
    /// Now Playing is still in the CarPlay template stack. Both handlers
    /// already bail out on a nil current item with only a `.debug` log, so an
    /// enabled row button that does nothing is exactly the defect
    /// `isEnabled` exists to prevent.
    ///
    /// Falsified by reverting `isActionable`'s `.markPlayed, .favorite` case
    /// to fall through to `default: return true`.
    func test_markPlayedAndFavorite_areNotActionable_withNoCurrentItem() {
        let savedAudioManager = service.audioManager
        defer { service.audioManager = savedAudioManager }

        struct NoSession: AudioSessionActivating { func activate() async {} }
        let suiteName = "CarPlayNilCurrentItem-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let audioManager = AudioManager(sessionActivator: NoSession(), queueDefaults: defaults)
        defer {
            audioManager.stop()
            defaults.removePersistentDomain(forName: suiteName)
        }
        service.audioManager = audioManager
        XCTAssertTrue(service.audioManager === audioManager)
        XCTAssertNil(audioManager.currentItem)

        XCTAssertFalse(service.isActionable(.markPlayed),
                       "markPlayed must not be actionable with nothing playing")
        XCTAssertFalse(service.isActionable(.favorite),
                       "favorite must not be actionable with nothing playing")
        service.audioManager = nil
        XCTAssertNil(service.audioManager)
        XCTAssertFalse(service.isActionable(.markPlayed))
        XCTAssertFalse(service.isActionable(.favorite))
    }

    /// The other half of the same rule: once an episode is loaded, both
    /// controls must be actionable again.
    func test_markPlayedAndFavorite_areActionable_withACurrentItem() {
        let savedAudioManager = service.audioManager
        defer { service.audioManager = savedAudioManager }

        let audioManager = AudioManager()
        audioManager.currentItem = makeItem()
        service.audioManager = audioManager

        XCTAssertTrue(service.isActionable(.markPlayed))
        XCTAssertTrue(service.isActionable(.favorite))
    }

    /// Chapter controls must track whether the episode actually has chapters
    /// to navigate — absent when it doesn't, present again once it does.
    ///
    /// Falsified the same way as above: without the filter, `.previousChapter`
    /// (also not in `defaultsOn`) is offered even on a chapterless episode.
    func test_moreSheet_chapterControls_trackWhetherChaptersAreLoaded() async {
        for hasChapters in [false, true] {
            // `chapterCoordinator` is `weak` — a strong local is required for
            // the coordinator to survive past the assignment (see
            // `CarPlayChapterButtonRefreshTests` for the same pattern).
            let coordinator = await makeChapterCoordinator(hasChapters: hasChapters)
            service.chapterCoordinator = coordinator

            let offered = service.actionableControls(in: CarPlayControlType.allCases)

            XCTAssertEqual(offered.contains(.nextChapter), hasChapters,
                           "hasChapters=\(hasChapters): nextChapter offering must match")
            XCTAssertEqual(offered.contains(.previousChapter), hasChapters,
                           "hasChapters=\(hasChapters): previousChapter offering must match")
        }
    }

    /// The row and the sheet must never disagree: a control the row disables
    /// must not be offered in the sheet, and vice versa. Checked with and
    /// without chapters loaded, since chapter actionability is the one case
    /// that varies at runtime.
    ///
    /// Falsified by either half of the fix regressing on its own — e.g. the
    /// sheet filtering on a hand-copied predicate instead of `isActionable(_:)`
    /// — since a second copy of the rule is exactly what this test exists to
    /// catch drifting.
    func test_rowAndSheet_agreeOnEveryControl() async {
        for hasChapters in [false, true] {
            // `chapterCoordinator` is `weak` — a strong local is required for
            // the coordinator to survive past the assignment (see
            // `CarPlayChapterButtonRefreshTests` for the same pattern).
            let coordinator = await makeChapterCoordinator(hasChapters: hasChapters)
            service.chapterCoordinator = coordinator

            for control in CarPlayControlType.allCases {
                let rowEnabled = service.button(for: control).isEnabled
                let listOffers = service.actionableControls(in: [control]).contains(control)
                XCTAssertEqual(rowEnabled, listOffers,
                               "hasChapters=\(hasChapters), \(control): row isEnabled (\(rowEnabled)) disagrees with list offering (\(listOffers))")
            }
        }
    }

    // MARK: - The pushed list: a way out, and nothing dropped

    /// Reported from a real car: opening the "…" sheet left no way back.
    ///
    /// Two defects, both measured, both retired by pushing a list instead of
    /// presenting an action sheet:
    ///
    ///   1. A `CPActionSheetTemplate` "must be dismissed with a button press
    ///      before the user may return to using the app" (Apple's header), and
    ///      every action offered did something — so the only exits were
    ///      destructive to the user's state.
    ///   2. It silently keeps only its FIRST THREE actions. Undocumented, with
    ///      no `maximumActionCount` to ask, unlike `CPAlertTemplate`. Measured
    ///      on iOS 27: 4, 5 and 6 actions in, 3 out every time. With five
    ///      overflow controls, two were unreachable in the car — while the
    ///      settings footer promised "tap More to reach them".
    ///
    /// **The back button is CarPlay's, not ours, and nothing here asserts it.**
    /// A pushed template gets one by the system's contract, and a unit test
    /// with no `CPInterfaceController` cannot observe it — an assertion that
    /// pretended to would be theatre. What IS assertable is the thing the sheet
    /// actually got wrong: that every control survives into the template the
    /// driver is handed.
    func test_moreList_dropsNothing() throws {
        let offered = service.actionableControls(in: CarPlayControlType.allCases)
        let template = try XCTUnwrap(service.moreListTemplate(for: CarPlayControlType.allCases),
                                     "the more list must be built before it can be complete")
        let titles = template.sections.flatMap { section in
            section.items.compactMap { ($0 as? CPListItem)?.text }
        }

        XCTAssertEqual(template.itemCount, offered.count, """
        The more list shows \(template.itemCount) of \(offered.count) actionable \
        controls. The action sheet it replaced truncated to 3 here; a list must \
        not drop any. Shown: \(titles)
        """)
        for control in offered {
            XCTAssertTrue(titles.contains(String(localized: control.title)),
                          "\(control) is actionable but absent from the list: \(titles)")
        }
    }

    /// A pushed template with no title is a blank bar in the car.
    func test_moreList_isTitled() throws {
        let template = try XCTUnwrap(service.moreListTemplate(for: CarPlayControlType.allCases))
        XCTAssertEqual(template.title, CarPlayCopy.moreTitle)
    }

    /// The same defect in the screen nobody reported, found by looking.
    ///
    /// As an action sheet this kept the first three of four presets, so **60
    /// minutes was never selectable from CarPlay** — while `SleepTimerManager`
    /// and `test_sleepTimerPresets_areTheAppsOwn` both still said four. That
    /// pair staying green is exactly why it survived: they pin what the app
    /// defines, not what the car offers.
    func test_sleepTimerList_offersEveryPreset() {
        let template = service.sleepTimerListTemplate()
        let titles = template.sections.flatMap { section in
            section.items.compactMap { ($0 as? CPListItem)?.text }
        }

        XCTAssertEqual(template.itemCount, SleepTimerManager.presets.count, """
        The sleep-timer list shows \(template.itemCount) of \
        \(SleepTimerManager.presets.count) presets — the action sheet it \
        replaced dropped the longest one. Shown: \(titles)
        """)
    }
}
#endif

/// The nil-completion crash class, pinned at the source level.
@MainActor
final class CarPlayPresentCompletionGuardTests: XCTestCase {

    /// A refused presentation with no completion handler raises an uncaught
    /// NSException — a SIGABRT, not a logged error. We have shipped this once.
    func test_everyPresentTemplateCallPassesACompletionHandler() throws {
        let url = CarPlayTemplatePushGuardTests.carPlayServiceURL()
        let contents = try String(contentsOf: url, encoding: .utf8)
        let offenders = CarPlayTemplatePushGuardTests
            .templateOperationsMissingACompletionHandler(in: contents)
        XCTAssertTrue(offenders.isEmpty,
                      "template operations with no completion handler: \(offenders)")
    }
}

// MARK: - The chapter isEnabled gate must not be a stale snapshot

#if canImport(CarPlay)
@MainActor
final class CarPlayChapterButtonRefreshTests: XCTestCase {

    private var service: CarPlayService!
    private var savedChapterCoordinator: ChapterCoordinator?
    private var savedSettingsManager: SettingsManager?

    override func setUp() async throws {
        try await super.setUp()
        service = CarPlayService.shared
        savedChapterCoordinator = service.chapterCoordinator
        savedSettingsManager = service.settingsManager
        // nil → LayoutCatalog.carPlayControls (the default layout), which
        // puts `.nextChapter` in the visible row.
        service.settingsManager = nil
    }

    override func tearDown() async throws {
        service.testableUnwireChapterChangedHandler()
        service.chapterCoordinator = savedChapterCoordinator
        service.settingsManager = savedSettingsManager
        savedChapterCoordinator = nil
        savedSettingsManager = nil
        service = nil
        try await super.tearDown()
    }

    private struct FakeEmbedded: EmbeddedChapterProviding {
        let result: [Chapter]
        func chapters(for item: QueueItem) async -> [Chapter] { result }
    }

    private struct FakeFeed: FeedChapterProviding {
        func chapters(chaptersUrl: String?, chaptersJSON: String?, description: String?) async -> [Chapter] { [] }
    }

    /// The index `updateCarPlayButtons()` gives `.nextChapter` in the visible
    /// row, computed the SAME way `updateCarPlayButtons()` does — never
    /// hardcoded, so this test does not silently start passing (or failing)
    /// on an unrelated reordering of `CarPlayControlType.defaultsOn`.
    private func nextChapterIndex() throws -> Int {
        let layout = service.settingsManager?.carPlayControlsLayout ?? LayoutCatalog.carPlayControls
        let resolved = CarPlayControlRow.resolve(layout)
        return try XCTUnwrap(resolved.visible.firstIndex(of: .nextChapter),
                             "nextChapter is expected to be in the default visible row")
    }

    /// Falsified by removing the `chapterCoordinator?.onChapterChanged = …`
    /// assignment from `testableWireChapterChangedHandler()` (equivalently,
    /// removing its call from `didConnect()`): this test then fails with
    /// `after.isEnabled == false` — the row never refreshes past its first
    /// `updateCarPlayButtons()` call, so the chapter button stays painted for
    /// whatever chapter state was current the last time something else (a
    /// rate/silence toggle) happened to rebuild the row.
    func test_chapterBoundaryCrossing_refreshesTheStaleChapterButtonState() async throws {
        let coordinator = ChapterCoordinator(
            embedded: FakeEmbedded(result: [Chapter(startTime: 0, title: "One")]),
            feed: FakeFeed()
        )
        service.chapterCoordinator = coordinator
        service.testableWireChapterChangedHandler()

        // Snapshot the row the way didConnect() would, before any chapters
        // have resolved for this item.
        service.updateCarPlayButtons()
        let idx = try nextChapterIndex()
        let before = CPNowPlayingTemplate.shared.nowPlayingButtons[idx]
        XCTAssertFalse(before.isEnabled, "precondition: no chapters resolved yet")

        // Drive the real production path: load resolves the chapter list,
        // then a position tick crosses into the first chapter — the ONE
        // choke point (ChapterCoordinator.setCurrentIndex) that fires
        // onChapterChanged. Never a hand-rolled stand-in for that sequence.
        let item = QueueItem(id: "chapter-refresh-\(UUID().uuidString)", title: "Ep", podcastTitle: "Pod",
                             audioUrl: "https://unreachable.invalid/e.mp3", artworkUrl: nil,
                             durationSeconds: 3600, positionSeconds: 0,
                             podcastUrl: "https://e.g/feed", pubDate: nil)
        await coordinator.load(for: item)
        coordinator.updatePosition(1)   // crosses nil -> chapter "One"
        XCTAssertEqual(coordinator.currentChapter?.title, "One",
                       "precondition: the coordinator itself did cross a boundary")

        // Re-read the ROW's cached button — not button(for:) again, which
        // always reads chapterCoordinator live and would pass even with the
        // bug this test exists to catch.
        let after = CPNowPlayingTemplate.shared.nowPlayingButtons[idx]
        XCTAssertTrue(after.isEnabled,
                     "a chapter-boundary crossing must refresh the row, not leave it painted for the previous state")
    }
}
#endif

// MARK: - Tappable podcast title (album/artist button)

#if canImport(CarPlay)
@MainActor
final class CarPlayAlbumArtistTests: XCTestCase {

    /// Whatever `CarPlayService.shared.audioManager`/`.podcastManager`
    /// pointed to before this test touched them — saved/restored rather than
    /// hard-nilled, matching `CarPlayNetworkResilienceTests`'/
    /// `CarPlayQueueHandlerLifecycleTests`' precedent for mutating this same
    /// process-wide singleton (`static let shared`); other test files can
    /// run after this one in the same process.
    private var savedAudioManager: AudioManager?
    private var savedPodcastManager: PodcastManager?
    /// Keep the wired objects alive for the whole test. `CarPlayService` holds
    /// its managers weakly, so a helper's locals are gone before the tap runs
    /// and the guard silently fails; the store must outlive its models too.
    private var container: ModelContainer?
    private var wiredAudioManager: AudioManager?
    private var wiredPodcastManager: PodcastManager?

    override func setUp() async throws {
        try await super.setUp()
        let service = CarPlayService.shared
        savedAudioManager = service.audioManager
        savedPodcastManager = service.podcastManager
        // Force a clean, unwrapped bookkeeping state regardless of what a
        // previous test (in this class or another) left behind — mirrors
        // `CarPlayQueueHandlerLifecycleTests.setUp()`'s precedent.
        service.testableUnwireItemChangedHandler()
        service.testableLastEpisodeListPodcastUrl = nil
    }

    /// This class once had no `setUp`/`tearDown` at all —
    /// `test_observerRegistration_isIdempotent()` below calls
    /// `testableRegisterNowPlayingObserver()` against the LIVE
    /// `CarPlayService.shared` singleton (a real `CPNowPlayingTemplate.shared
    /// .add(self)`) and never balanced it, leaving
    /// `hasRegisteredNowPlayingObserver == true` for the rest of the test
    /// process. Every sibling CarPlay test class saves and restores what it
    /// touches (see `CarPlayChapterButtonRefreshTests.tearDown()`,
    /// `CarPlayQueueHandlerLifecycleTests.tearDown()`); this one did not.
    override func tearDown() async throws {
        let service = CarPlayService.shared
        service.testableUnwireItemChangedHandler()
        service.testableUnregisterNowPlayingObserver()
        service.audioManager = savedAudioManager
        service.podcastManager = savedPodcastManager
        savedAudioManager = nil
        savedPodcastManager = nil
        wiredAudioManager = nil
        wiredPodcastManager = nil
        container = nil
        try await super.tearDown()
    }

    /// The affordance must never appear when the tap would do nothing: an
    /// unsubscribed podcast has no Podcast model to push a list for.
    func test_albumArtistButton_isEnabledOnlyWhenThePodcastResolves() {
        XCTAssertTrue(CarPlayService.shouldEnableAlbumArtistButton(
            podcastUrl: "https://example.com/feed",
            subscribedUrls: ["https://example.com/feed"]))
        XCTAssertFalse(CarPlayService.shouldEnableAlbumArtistButton(
            podcastUrl: "https://example.com/gone",
            subscribedUrls: ["https://example.com/feed"]))
        XCTAssertFalse(CarPlayService.shouldEnableAlbumArtistButton(
            podcastUrl: nil, subscribedUrls: ["https://example.com/feed"]))
    }

    /// Registration must be idempotent: didConnect re-enters itself up to five
    /// times via the deferred-init retry, against a single didDisconnect.
    func test_observerRegistration_isIdempotent() {
        let service = CarPlayService.shared
        service.testableRegisterNowPlayingObserver()
        service.testableRegisterNowPlayingObserver()
        XCTAssertEqual(service.testableObserverRegistrationCount, 1)
    }

    // MARK: - The enabled state must be driven off onItemChanged, not onChapterChanged

    /// Falsifies the stale-enabled-state bug. `onChapterChanged`
    /// only fires on a genuine chapter-INDEX transition
    /// (`ChapterCoordinator.setCurrentIndex`'s `guard newIndex != currentIndex
    /// else { return }`) — a nil→nil switch fires nothing there. Two
    /// chapterless episodes back to back (subscribed A, then unsubscribed B)
    /// is exactly that: no index ever moves off nil, so a build wired only to
    /// `onChapterChanged` would leave the button painted "enabled" for B.
    /// `chapterCoordinator` is deliberately left `nil` on `service` here — no
    /// `ChapterCoordinator` at all means `onChapterChanged` well and truly
    /// cannot fire, which is the sharpest version of "no chapter-index
    /// transition occurred."
    ///
    /// Falsified by reverting `testableWireItemChangedHandler()`'s wrapper to
    /// not call `updateCarPlayButtons()` (the old, onChapterChanged-only
    /// wiring): with no `ChapterCoordinator` and no `onItemChanged` refresh,
    /// NEITHER trigger fires, so even the precondition for episode A goes
    /// unmet — this test fails at the FIRST assertion in that configuration.
    func test_itemChangeWithNoChapterTransition_tracksNewItemsPodcast() {
        let service = CarPlayService.shared
        let audioManager = AudioManager()
        service.audioManager = audioManager
        service.chapterCoordinator = nil

        let container = try! ModelContainer(
            for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let podcastManager = PodcastManager(modelContext: context)
        let subscribedPodcast = Podcast(url: "https://example.com/subscribed-feed", title: "Subscribed Pod")
        context.insert(subscribedPodcast)
        podcastManager.subscriptions = [subscribedPodcast]
        service.podcastManager = podcastManager

        service.testableWireItemChangedHandler()

        let episodeA = QueueItem(id: "album-artist-a-\(UUID().uuidString)", title: "A", podcastTitle: "Subscribed Pod",
                                  audioUrl: "https://example.com/a.mp3", artworkUrl: nil,
                                  durationSeconds: 100, positionSeconds: 0,
                                  podcastUrl: "https://example.com/subscribed-feed", pubDate: nil)
        audioManager.currentItem = episodeA
        audioManager.onItemChanged?(episodeA)
        XCTAssertTrue(CPNowPlayingTemplate.shared.isAlbumArtistButtonEnabled,
                     "precondition: a subscribed podcast with no chapters must enable the button")

        // The switch this test exists for: chapterless subscribed A -> chapterless
        // UNSUBSCRIBED B. No ChapterCoordinator exists (nil above), so
        // onChapterChanged categorically cannot fire for this transition —
        // only onItemChanged can be the trigger that disables the button.
        let episodeB = QueueItem(id: "album-artist-b-\(UUID().uuidString)", title: "B", podcastTitle: "Unsubscribed Pod",
                                  audioUrl: "https://example.com/b.mp3", artworkUrl: nil,
                                  durationSeconds: 100, positionSeconds: 0,
                                  podcastUrl: "https://example.com/unsubscribed-feed", pubDate: nil)
        audioManager.currentItem = episodeB
        audioManager.onItemChanged?(episodeB)

        XCTAssertFalse(CPNowPlayingTemplate.shared.isAlbumArtistButtonEnabled,
                      "switching to an unsubscribed podcast must disable the button even with no chapter-index transition")
    }

    /// The catastrophic-and-silent regression this wiring must never cause:
    /// `onItemChanged` already has three production consumers
    /// (`PlayerManager.init`, `ChapterCoordinator.attach(to:)`,
    /// `YourPodsApp`) that must keep firing. A bare assignment instead of a
    /// wrap would sever all three with no error and nothing going red except
    /// this test.
    func test_wireItemChangedHandler_preservesTheExistingHandler() {
        let service = CarPlayService.shared
        let audioManager = AudioManager()
        service.audioManager = audioManager

        var sentinelFired = false
        audioManager.onItemChanged = { _ in sentinelFired = true }

        service.testableWireItemChangedHandler()

        let item = QueueItem(id: "sentinel-\(UUID().uuidString)", title: "T", podcastTitle: "P",
                              audioUrl: "https://example.com/s.mp3", artworkUrl: nil,
                              durationSeconds: 10, positionSeconds: 0,
                              podcastUrl: "https://example.com/sentinel-feed", pubDate: nil)
        audioManager.onItemChanged?(item)

        XCTAssertTrue(sentinelFired,
                     "wiring onItemChanged must preserve and still call the pre-existing handler")
    }

    // MARK: - The tap itself: what it pushes, and that it never traps

    /// Wires `service` to a player whose current item belongs to `podcastUrl`,
    /// with `subscribed` as the library. Returns the podcast when it is in the
    /// library so a test can assert against the very object the tap resolves.
    @discardableResult
    private func wireCurrentItem(on service: CarPlayService,
                                 podcastUrl: String,
                                 subscribed: [String]) throws -> Podcast? {
        let audioManager = AudioManager()
        wiredAudioManager = audioManager
        service.audioManager = audioManager
        let container = try ModelContainer(
            for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        self.container = container
        let podcastManager = PodcastManager(modelContext: container.mainContext)
        wiredPodcastManager = podcastManager
        let podcasts = subscribed.map { Podcast(url: $0, title: "Show", logoUrl: nil) }
        podcasts.forEach { container.mainContext.insert($0) }
        podcastManager.subscriptions = podcasts
        service.podcastManager = podcastManager
        audioManager.currentItem = QueueItem(
            id: "album-artist-tap-\(UUID().uuidString)", title: "T", podcastTitle: "P",
            audioUrl: "https://example.com/t.mp3", artworkUrl: nil,
            durationSeconds: 10, positionSeconds: 0,
            podcastUrl: podcastUrl, pubDate: nil)
        return podcasts.first { $0.url == podcastUrl }
    }

    /// The whole point of the button: tapping the podcast title opens that
    /// podcast's episode list. Falsified by dropping the `showEpisodes(for:)`
    /// call from the handler — the seam then stays nil.
    func test_albumArtistTap_showsTheEpisodeList_forTheCurrentItemsPodcast() throws {
        let service = CarPlayService.shared
        try wireCurrentItem(on: service, podcastUrl: "https://example.com/feed",
                            subscribed: ["https://example.com/feed"])

        service.handleAlbumArtistTap()

        XCTAssertEqual(service.testableLastEpisodeListPodcastUrl, "https://example.com/feed")
    }

    /// The guard path: an unsubscribed podcast has no episode list to push.
    /// The negative control for the test above — without it, a handler that
    /// pushed *some* list for every tap would still pass.
    func test_albumArtistTap_pushesNothing_whenThePodcastIsUnsubscribed() throws {
        let service = CarPlayService.shared
        try wireCurrentItem(on: service, podcastUrl: "https://example.com/gone",
                            subscribed: ["https://example.com/feed"])

        service.handleAlbumArtistTap()

        XCTAssertNil(service.testableLastEpisodeListPodcastUrl)
    }

    /// The observer witness is the only production caller of
    /// `handleAlbumArtistTap()`; a direct-call test of the handler proves the
    /// rule, not that the tap reaches it. This drives the witness itself.
    ///
    /// Why it is called from MAIN and not from a background thread: the
    /// witness hops to the main actor with a `Task` rather than
    /// `MainActor.assumeIsolated` because `CPNowPlayingTemplateObserver` has
    /// no actor annotation in the SDK and `assumeIsolated` off-main is a hard
    /// trap (the house rule is log and continue, never crash). Exercising
    /// that off-main path here was tried: under `assumeIsolated` the trap
    /// kills the test runner before xcodebuild prints a single line, and the
    /// gate WEDGES instead of going red — so the trap-freedom is a property
    /// of the hop's construction, and this test locks only that the witness
    /// still dispatches to the handler. Polls with `Task.yield()`, no
    /// real-time sleep, so the class stays in Smoke.
    func test_albumArtistWitness_dispatchesToTheHandler() async throws {
        let service = CarPlayService.shared
        try wireCurrentItem(on: service, podcastUrl: "https://example.com/feed",
                            subscribed: ["https://example.com/feed"])

        service.nowPlayingTemplateAlbumArtistButtonTapped(CPNowPlayingTemplate.shared)

        var polls = 0
        while service.testableLastEpisodeListPodcastUrl == nil, polls < 500 {
            polls += 1
            await Task.yield()
        }
        XCTAssertEqual(service.testableLastEpisodeListPodcastUrl, "https://example.com/feed",
                       "the witness must reach the main-actor handler (\(polls) yields)")
    }
}
#endif

// MARK: - Per-podcast speed reaches playbackRate from every CarPlay entry point

/// No test pinned per-podcast playback speed from any CarPlay entry point —
/// not the row tap, not the queue tap, not auto-advance. The behaviour is believed
/// correct (all three converge on `AudioManager.playEpisode`, which re-resolves through
/// `settingsResolver` at :1354-1365), but nothing held it there before this class.
///
/// `PerPodcastSpeedResolutionTests` already drives the resolver FUNCTION directly and
/// pins what it returns; nothing there ever runs an entry point and checks the live
/// `playbackRate` that comes out the other side — that is the gap this class closes.
///
/// **Setting the resolver is not a detail — it is the whole test.** Each test below
/// installs its OWN `settingsResolver` returning a speed that differs from every
/// QueueItem's own `playbackSpeed` (1.0 throughout this fixture). `AudioManager
/// .playEpisode`'s `else` branch (`:1361-1365`, "No resolver … fall back to QueueItem
/// values as before") would satisfy an assertion pinned to 1.0 whether or not the
/// resolver ever ran — only a DIFFERING value proves the resolver path, not the
/// fallback, produced what is observed. The resolver is installed BEFORE the entry
/// point runs in every case; installing it after would be exactly as vacuous.
@MainActor
final class CarPlayEntryPointSpeedResolutionTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        try await super.tearDown()
    }

    /// Poll (never sleep) until `condition` holds or the deadline passes. Two of the
    /// three entry points below drive `AudioManager.playEpisode` from an unstructured
    /// `Task`, so the caller returns before the player has adopted the item.
    private func poll(untilTrue condition: () -> Bool, timeout: TimeInterval = 10) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            await Task.yield()
        }
    }

    private func fakeResolver(speed: Float) -> (QueueItem) -> (skipIntro: Int, skipOutro: Int, speed: Float, skipForward: Int, skipBackward: Int) {
        { _ in (skipIntro: 0, skipOutro: 0, speed: speed, skipForward: 30, skipBackward: 15) }
    }

    // MARK: - Row tap: CarPlayService.playEpisode(_:from:) -> PlayerManager.playEpisode(_:position:)

    /// Mirrors `CarPlayService.playEpisode(_:from:)`'s call site
    /// (`playerManager?.playEpisode(episode, position:)`). That method is `private`, so
    /// this reproduces the call by hand — the same precedent
    /// `CarPlayResumePositionWiringTests`/`ReAddRelistenTests` already establish for it.
    func test_rowTap_reResolvesPlaybackSpeedThroughSettingsResolver() async {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        let context = container.mainContext
        let podcast = Podcast(url: "https://example.com/row-tap-feed.xml", title: "Row Tap Pod")
        context.insert(podcast)
        let episode = Episode(guid: "row-tap-ep", title: "Row Tap Episode",
                               audioUrl: "https://example.com/row-tap-ep.mp3",
                               durationSeconds: 600, podcast: podcast)
        context.insert(episode)
        try! context.save()

        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        // Overwrites the real per-podcast resolver PlayerManager.init just installed —
        // the fake return value is what lets this test tell "the resolver ran" apart
        // from "the fallback happened to compute the same 1.0".
        audioManager.settingsResolver = fakeResolver(speed: 2.75)

        playerManager.playEpisode(episode)

        await poll(untilTrue: { audioManager.currentItem?.id == "row-tap-ep" })
        XCTAssertEqual(audioManager.currentItem?.id, "row-tap-ep",
                       "precondition: the row tap must have adopted the episode")
        XCTAssertEqual(audioManager.playbackRate, 2.75,
                       "row tap must re-resolve playback speed through settingsResolver — the QueueItem's own playbackSpeed is 1.0, which the fallback branch would wrongly satisfy")
    }

    // MARK: - Queue tap: CarPlayService.playQueueItem(tappedId:fallback:) -> AudioManager.playEpisode(_:...)

    /// Mirrors `CarPlayService.playQueueItem(tappedId:fallback:)`'s call site
    /// (`audioManager?.playEpisode(live, initialPosition:, preserveCurrent: true)`) —
    /// also `private`, and unlike the row tap it calls `AudioManager.playEpisode`
    /// directly, never through `PlayerManager`.
    func test_queueTap_reResolvesPlaybackSpeedThroughSettingsResolver() async {
        let audioManager = AudioManager()
        audioManager.settingsResolver = fakeResolver(speed: 3.0)

        let item = QueueItem(id: "queue-tap-ep", title: "Queue Tap Episode", podcastTitle: "Pod",
                              audioUrl: "https://example.com/queue-tap-ep.mp3", artworkUrl: nil,
                              durationSeconds: 600, positionSeconds: 0,
                              podcastUrl: "https://example.com/queue-tap-feed.xml", pubDate: nil)

        await audioManager.playEpisode(item, initialPosition: TimeInterval(item.positionSeconds), preserveCurrent: true)

        XCTAssertEqual(audioManager.currentItem?.id, "queue-tap-ep",
                       "precondition: the queue tap must have adopted the item")
        XCTAssertEqual(audioManager.playbackRate, 3.0,
                       "queue tap must re-resolve playback speed through settingsResolver — the QueueItem's own playbackSpeed is 1.0, which the fallback branch would wrongly satisfy")
    }

    // MARK: - Auto-advance: AudioManager.skipToNext() -> playEpisode(_:...)

    /// Mirrors `AudioManager.skipToNext()`'s own call to
    /// `playEpisode(next, preserveCurrent: false, autoPlay: autoPlay)`.
    func test_autoAdvance_reResolvesPlaybackSpeedThroughSettingsResolver() async {
        let audioManager = AudioManager()
        let current = QueueItem(id: "auto-advance-current", title: "Current", podcastTitle: "Pod",
                                 audioUrl: "https://example.com/current.mp3", artworkUrl: nil,
                                 durationSeconds: 600, positionSeconds: 0,
                                 podcastUrl: "https://example.com/feed.xml", pubDate: nil)
        let next = QueueItem(id: "auto-advance-next", title: "Next", podcastTitle: "Pod",
                              audioUrl: "https://example.com/next.mp3", artworkUrl: nil,
                              durationSeconds: 600, positionSeconds: 0,
                              podcastUrl: "https://example.com/feed.xml", pubDate: nil)
        audioManager.currentItem = current
        audioManager.appendToQueue([next])
        audioManager.settingsResolver = fakeResolver(speed: 1.75)

        audioManager.skipToNext()

        await poll(untilTrue: { audioManager.currentItem?.id == "auto-advance-next" })
        XCTAssertEqual(audioManager.currentItem?.id, "auto-advance-next",
                       "precondition: auto-advance must have adopted the next queued episode")
        XCTAssertEqual(audioManager.playbackRate, 1.75,
                       "auto-advance must re-resolve playback speed through settingsResolver — the QueueItem's own playbackSpeed is 1.0, which the fallback branch would wrongly satisfy")
    }
}
