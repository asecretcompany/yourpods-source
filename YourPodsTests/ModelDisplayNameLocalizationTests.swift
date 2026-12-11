import XCTest
@testable import YourPods

/// The labels these models hand to `Text(_: String)` / `Label(_: String, …)` render verbatim, so each one must already be
/// localized: `String(localized:defaultValue:comment:)` with a key in the app catalog (MODEL-4, L10N-4, COMP-5).
final class ModelDisplayNameLocalizationTests: XCTestCase {
    func test_everyModelPickerLabel_isACatalogKeyAskedForByTheModel() throws {
        let rows: [(key: String, english: String, actual: String)] = [
            ("autopilot.mode.off", "Off", AutoQueueMode.off.displayName),
            ("autopilot.mode.addToQueue", "Add to Queue", AutoQueueMode.normal.displayName),
            ("autopilot.mode.playNext", "Play Next", AutoQueueMode.priority.displayName),
            ("autopilot.mode.off.subtitle", "Don't auto-add new episodes", AutoQueueMode.off.subtitle),
            ("autopilot.mode.addToQueue.subtitle", "New episodes are added to the bottom of Up Next", AutoQueueMode.normal.subtitle),
            ("autopilot.mode.playNext.subtitle", "New episodes are added to the top of Up Next", AutoQueueMode.priority.subtitle),
            ("downloadCleanup.oncePlayed", "Once Played", DownloadCleanupPolicy.oncePlayed.displayName),
            ("downloadCleanup.afterOneWeek", "After 1 Week", DownloadCleanupPolicy.afterOneWeek.displayName),
            ("downloadCleanup.afterOneMonth", "After 1 Month", DownloadCleanupPolicy.afterOneMonth.displayName),
            ("downloadCleanup.never", "Never", DownloadCleanupPolicy.never.displayName),
            ("downloadNetwork.wifiOnly", "Wi-Fi Only", AutoDownloadNetworkPolicy.wifiOnly.displayName),
            ("downloadNetwork.cellularOnly", "Cellular Only", AutoDownloadNetworkPolicy.cellularOnly.displayName),
            ("downloadNetwork.wifiAndCellular", "Wi-Fi & Cellular", AutoDownloadNetworkPolicy.wifiAndCellular.displayName),
            ("library.arrange.newest", "Newest First", EpisodeArrangement.newest.displayName),
            ("library.arrange.byDate", "By Date", EpisodeArrangement.byDate.displayName),
            ("library.arrange.byShow", "By Show", EpisodeArrangement.byShow.displayName),
            ("episode.swipe.addToQueue", "Add to Queue", EpisodeSwipeAction.addToQueue.displayName),
            ("episode.swipe.playNext", "Play Next", EpisodeSwipeAction.playNext.displayName),
            ("episode.swipe.markPlayed", "Mark as Played", EpisodeSwipeAction.markPlayed.displayName),
            ("episode.swipe.hide", "Hide", EpisodeSwipeAction.hide.displayName),
            ("episode.swipe.playNow", "Play Now", EpisodeSwipeAction.playNow.displayName),
        ]
        let strings = LocalizationCatalogFixture.strings(in: try LocalizationCatalogFixture.load("YourPods/YourPods/Localizable.xcstrings"))
        let source = try ["PodcastSettings", "AutoDownloadNetworkPolicy", "LibraryViewMode"].map {
            try String(contentsOf: LocalizationCatalogFixture.repositoryRoot
                .appendingPathComponent("YourPods/YourPods/Models/\($0).swift"), encoding: .utf8)
        }.joined()
        for row in rows {
            XCTAssertEqual(row.actual, row.english, "\(row.key): the English text must not change")
            XCTAssertTrue(source.contains("String(localized: \"\(row.key)\""), "\(row.key): the model must ask the catalog for it")
            let localizations = (strings[row.key] as? [String: Any])?["localizations"] as? [String: Any] ?? [:]
            for locale in ["de", "es", "fr", "it", "nl"] {
                XCTAssertNotNil(localizations[locale], "\(row.key) has no \(locale) translation")
            }
        }
    }
}
