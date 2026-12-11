import XCTest
import SwiftData
@testable import YourPods

/// A CarPlay row must find its show or episode when tapped, not keep the model it was built from.
@MainActor
final class CarPlayLibraryTapTests: XCTestCase {
    private func carPlaySource() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Services/CarPlayService.swift"), encoding: .utf8)
    }

    func test_libraryRowHandlers_resolveTheirModelAtTapTime() throws {
        let source = try carPlaySource()
        func code(_ name: String) throws -> String {
            MainActorLibraryTraversalGuardTests.squeezedCode(of: try XCTUnwrap(
                MainActorLibraryTraversalGuardTests.functionBody(named: name, in: source), name))
        }
        let podcastRow = try code("buildPodcastListItem")
        XCTAssertFalse(podcastRow.contains("showEpisodes(for:podcast)"), "the Podcasts row hands the build-time model to the tap")
        XCTAssertTrue(podcastRow.contains("podcastForTap(url:"))
        XCTAssertTrue(try code("buildRecentlyUpdatedTab").contains("subscribedEpisode(feedURL:"))
        XCTAssertTrue(try code("showEpisodes").contains("subscribedEpisode(feedURL:"))
    }

    func test_podcastForTap_findsNothingForAShowThatLeftTheLibrary() throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let kept = Podcast(url: "https://kept.example/feed", title: "Kept")
        container.mainContext.insert(kept)
        try container.mainContext.save()
        XCTAssertTrue(CarPlayService.podcastForTap(url: kept.url, in: [kept]) === kept)
        XCTAssertNil(CarPlayService.podcastForTap(url: "https://gone.example/feed", in: [kept]),
                     "a row whose show was unsubscribed resolves to nothing, and the tap is ignored")
    }
}
