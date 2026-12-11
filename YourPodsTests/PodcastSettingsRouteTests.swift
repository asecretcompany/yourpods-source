import XCTest
import SwiftData
@testable import YourPods

/// The "Show Settings" route a tip uses to open a followed show's settings sheet, and the feature-use signals that sheet sends.
/// `followedPodcast` is a pure lookup, tested on real models in an in-memory store. The presenter and the sheet are source
/// scans, because a macOS sheet inherits no environment and a signal wired to the wrong picker would fail silently. No test
/// here touches `TipsCenter.shared`: it is bound to the host's real settings, and a test must not turn the listener's tips off.
@MainActor
final class PodcastSettingsRouteTests: XCTestCase {

    private func container() throws -> ModelContainer {
        try ModelContainer(for: Podcast.self, Episode.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    /// `path`'s source with comments blanked (so a comment cannot satisfy a scan) and whitespace removed (so a line
    /// break or an indent cannot defeat one).
    private func compactSource(_ path: String) throws -> String {
        let text = try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
        return String(SourceScanning.masked(text, keepStrings: true)).filter { !$0.isWhitespace }
    }

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    // MARK: - The lookup

    func test_followedPodcast_resolvesOnlyFollowedShows() throws {
        let container = try container()
        let followed = Podcast(url: "https://followed.example/feed", title: "Followed")
        let alsoFollowed = Podcast(url: "https://also-followed.example/feed", title: "Also Followed")
        let unfollowed = Podcast(url: "https://unfollowed.example/feed", title: "Unfollowed")
        let emptyURL = Podcast(url: "", title: "No Feed URL")
        for podcast in [followed, alsoFollowed, unfollowed, emptyURL] { container.mainContext.insert(podcast) }
        try container.mainContext.save()
        let subscriptions = [followed, alsoFollowed, emptyURL]

        let rows: [(name: String, feedURL: String?, expected: Podcast?)] = [
            ("a followed show", followed.url, followed),
            ("another followed show", alsoFollowed.url, alsoFollowed),
            ("a show that is stored but not in the followed list", unfollowed.url, nil),
            ("a URL nobody follows", "https://nobody.example/feed", nil),
            ("nil", nil, nil),
            ("an empty string, even with a show whose URL is empty", "", nil),
        ]
        for row in rows {
            let found = PodcastSettingsRoute.followedPodcast(feedURL: row.feedURL, in: subscriptions)
            if let expected = row.expected {
                XCTAssertTrue(found === expected, row.name)
            } else {
                XCTAssertNil(found, row.name)
            }
        }
    }

    /// An unfollowed show can linger in the manager's array for a moment: deleted but not yet saved, saved and detached, or
    /// never stored. The route never hands the sheet such a model, and never reads its URL to decide.
    func test_followedPodcast_ignoresAShowThatIsBeingDeletedOrDetached() throws {
        let container = try container()
        let context = container.mainContext
        let live = Podcast(url: "https://live.example/feed", title: "Live")
        let deleting = Podcast(url: "https://deleting.example/feed", title: "Deleting")
        let deleted = Podcast(url: "https://deleted.example/feed", title: "Deleted")
        let neverStored = Podcast(url: "https://never-stored.example/feed", title: "Never Stored")
        for podcast in [live, deleting, deleted] { context.insert(podcast) }
        try context.save()
        let urls = (live: live.url, deleting: deleting.url, deleted: deleted.url, neverStored: neverStored.url)

        context.delete(deleted)
        try context.save()                                         // saved: no longer in the store
        context.delete(deleting)                                  // marked, not yet saved
        XCTAssertTrue(deleting.isDeleted, "precondition: a delete that is not yet saved reads as deleted")
        XCTAssertNil(deleted.modelContext, "precondition: a saved delete detaches the model")
        XCTAssertNil(neverStored.modelContext, "precondition: a model that was never inserted has no context")

        let subscriptions = [deleting, deleted, neverStored, live]
        XCTAssertNil(PodcastSettingsRoute.followedPodcast(feedURL: urls.deleting, in: subscriptions), "deleted, not yet saved")
        XCTAssertNil(PodcastSettingsRoute.followedPodcast(feedURL: urls.deleted, in: subscriptions), "deleted and saved")
        XCTAssertNil(PodcastSettingsRoute.followedPodcast(feedURL: urls.neverStored, in: subscriptions), "never stored")
        XCTAssertTrue(PodcastSettingsRoute.followedPodcast(feedURL: urls.live, in: subscriptions) === live,
                      "a show that is stored and not deleted still resolves, with the others ahead of it in the list")
    }

    // MARK: - The presenter

    /// A macOS sheet is a window that inherits nothing, so the route has to hand the sheet what `PodcastDetailView` hands it.
    func test_route_injectsWhatPodcastDetailViewInjects() throws {
        let marker = "PodcastSettingsSheet(podcast:"

        // The premise: what the show page's own settings sheet gets today.
        let detail = try compactSource("YourPods/YourPods/Views/PodcastDetailView.swift")
        let detailChain = try XCTUnwrap(detail.components(separatedBy: marker).dropFirst().first?.components(separatedBy: ".sheet(").first,
                                        "PodcastDetailView presents PodcastSettingsSheet")
        for injected in [".environment(\\.ultraStore", ".environment(\\.savedListLibrary", ".environment(settingsManager)"] {
            XCTAssertTrue(detailChain.contains(injected), "premise: PodcastDetailView's settings sheet gets \(injected)")
        }

        // The route.
        let route = try compactSource("YourPods/YourPods/Tips/PodcastSettingsRoute.swift")
        let chain = try XCTUnwrap(route.components(separatedBy: marker).dropFirst().first, "the route presents PodcastSettingsSheet")
        for injected in [".environment(\\.ultraStore", ".environment(\\.savedListLibrary", ".environment(settings"] {
            XCTAssertTrue(chain.contains(injected), "the route's sheet must get \(injected), as PodcastDetailView's does")
        }
        // Read in the presenter's own scope, and the Mac's settings read stays optional (a required read would make the
        // Mac sheet sweep demand the manager from every presenter).
        XCTAssertTrue(route.contains("@Environment(\\.ultraStore)"), "the route reads the Ultra store to pass it on")
        XCTAssertTrue(route.contains("@Environment(\\.savedListLibrary)"), "the route reads the saved-list library to pass it on")
        XCTAssertTrue(route.contains("@Environment(SettingsManager.self)privatevarsettings:SettingsManager?"),
                      "the route reads the settings as an optional, as PodcastSettingsSheet does")
    }

    // MARK: - The signals

    /// Using a per-show setting retires the tip that teaches it: Speed, either skip distance, and Trim Silence or
    /// Volume Boost, each only when a value is chosen (picking "Global Setting" clears the override, which is not use),
    /// and opening the sheet. Counted, and pinned to the setter that owns each call: a count alone would pass with a
    /// signal in the wrong picker.
    func test_settingsSheet_signalsFeatureUse() throws {
        let sheet = try compactSource("YourPods/YourPods/Views/Components/PodcastSettingsSheet.swift")
        let counts: [(feature: String, count: Int)] = [
            (".perShowSkipDistance", 2), (".perShowSpeed", 1), (".perShowSoundOption", 2), (".podcastSettingsOpened", 1),
        ]
        for row in counts {
            XCTAssertEqual(occurrences(of: "featureUsed(\(row.feature))", in: sheet), row.count, "featureUsed(\(row.feature))")
        }
        XCTAssertEqual(occurrences(of: "featureUsed(", in: sheet), 6, "no other picker, button or row signals use")

        let setters: [(write: String, feature: String)] = [
            ("playbackSpeed=$0", ".perShowSpeed"),
            ("skipForwardSeconds=$0", ".perShowSkipDistance"),
            ("skipBackwardSeconds=$0", ".perShowSkipDistance"),
            ("trimSilence=$0", ".perShowSoundOption"),
            ("volumeBoost=$0", ".perShowSoundOption"),
        ]
        for row in setters {
            XCTAssertEqual(occurrences(of: "\(row.write)if$0!=nil{TipsCenter.shared.featureUsed(\(row.feature))}", in: sheet), 1,
                           "\(row.write) is followed by featureUsed(\(row.feature)), only for a chosen value")
        }
        XCTAssertEqual(occurrences(of: ".onAppear{TipsCenter.shared.featureUsed(.podcastSettingsOpened)}", in: sheet), 1,
                       "opening the sheet signals from .onAppear")
    }
}
