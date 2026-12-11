import XCTest
@testable import YourPods

final class TranscriptLoadIdentityTests: XCTestCase {
    func test_lateLoadCannotReplaceAnotherFeed() {
        var owner = TranscriptLoadOwnership()
        let first = owner.begin(episodeID: TranscriptEpisodeID(feedURL: "https://first.example/feed", guid: "shared"))
        let second = owner.begin(episodeID: TranscriptEpisodeID(feedURL: "https://second.example/feed", guid: "shared"))
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(owner.owns(first))
        XCTAssertTrue(owner.owns(second))
    }

    func test_repeatedRequestGetsNewToken_andRevokesPriorPublication() {
        var owner = TranscriptLoadOwnership()
        let episode = TranscriptEpisodeID(feedURL: "https://one.example/feed", guid: "episode")
        let first = owner.begin(episodeID: episode)
        let second = owner.begin(episodeID: episode)
        XCTAssertGreaterThan(second.requestToken, first.requestToken)
        XCTAssertFalse(owner.owns(first))
        XCTAssertTrue(owner.owns(second))
    }

    func test_sourceAndPreferenceRevisionArePartOfTaskIdentity() {
        let episode = TranscriptEpisodeID(feedURL: "https://one.example/feed", guid: "episode")
        let original = TranscriptLoadIdentity(episodeID: episode, source: .publisher, preferenceRevision: 0, requestToken: 1)
        let changedSource = TranscriptLoadIdentity(episodeID: episode, source: .generatedOnThisMac, preferenceRevision: 0, requestToken: 1)
        let changedRevision = TranscriptLoadIdentity(episodeID: episode, source: .publisher, preferenceRevision: 1, requestToken: 1)
        XCTAssertEqual(Set([original, changedSource, changedRevision]).count, 3)
        var owner = TranscriptLoadOwnership()
        let first = owner.begin(episodeID: episode)
        let second = owner.begin(episodeID: episode, source: .generatedOnThisMac, preferenceRevision: 1)
        XCTAssertFalse(owner.owns(first))
        XCTAssertTrue(owner.owns(second))
    }

    func test_invalidationRevokesLateMetadataAndTranscriptResults() {
        var owner = TranscriptLoadOwnership()
        let identity = owner.begin(episodeID: TranscriptEpisodeID(feedURL: "https://one.example/feed", guid: "episode"))
        owner.invalidate()
        XCTAssertNil(owner.currentIdentity)
        XCTAssertFalse(owner.owns(identity))
    }
}
