import XCTest
@testable import YourPods

final class TranscriptPlaybackItemBuilderTests: XCTestCase {
    func test_copiesCurrentSnapshotWithoutLosingMetadataOrPlayedState() throws {
        var original = transcriptItem()
        original.isPlayed = true
        original.authHeaders = ["Authorization": "fixture-only"]
        original.isPrivateFeed = true
        original.localFileUrl = URL(fileURLWithPath: "/fixture/old.mp3")
        let snapshot = PlaybackEpisodeSnapshot(queueItem: original)
        let built = try XCTUnwrap(TranscriptPlaybackItemBuilder.build(snapshot, position: 42.75))
        var expected = original
        expected.positionSeconds = 42
        expected.localAudioResolutionPolicy = .verifiedSource
        XCTAssertEqual(built, expected)
        XCTAssertEqual(snapshot.queueItem, original, "Projection never mutates the input")
    }

    func test_invalidIdentityAndUnsafeIntegerPositionsAreRejected() {
        let identityCases = [transcriptItem(id: ""), transcriptItem(feed: ""), transcriptItem(audio: "")]
        for item in identityCases {
            XCTAssertNil(TranscriptPlaybackItemBuilder.build(.init(queueItem: item), position: 3))
        }
        // Double(Int.max) rounds upward on 64-bit systems and cannot safely convert to Int.
        for position in [Double(-1), -.infinity, .infinity, .nan, Double(Int.max)] {
            XCTAssertNil(TranscriptPlaybackItemBuilder.build(.init(queueItem: transcriptItem()), position: position))
        }
        for position in [Double(0), 0.75, 42.75, Double(Int.max).nextDown] {
            XCTAssertNotNil(TranscriptPlaybackItemBuilder.build(.init(queueItem: transcriptItem()), position: position))
        }
    }
}

