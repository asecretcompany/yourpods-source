import AppIntents
import MediaPlayer
import UIKit
import XCTest
@testable import YourPods

@MainActor
final class NowPlayingEntityIdentifierPublishingTests: XCTestCase {
    private static let persistenceKeys = ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime"]
    private var savedDefaults: [String: Any] = [:]
    private var savedMetadata: [String: Any]?
    private var audio: AudioManager?

    override func setUp() async throws {
        try await super.setUp()
        savedMetadata = MPNowPlayingInfoCenter.default().nowPlayingInfo
        for key in Self.persistenceKeys { savedDefaults[key] = UserDefaults.standard.object(forKey: key) }
        clearAudioPersistenceDefaults()
    }

    override func tearDown() async throws {
        // Nil URLs mean artwork tasks never suspend on network I/O. Drain them
        // before releasing their manager and restoring the previous global state.
        for _ in 0..<3 { await Task.yield() }
        audio?.onQueueChanged = nil
        audio?.onQueueMembershipChanged = nil
        audio = nil
        clearAudioPersistenceDefaults()
        for (key, value) in savedDefaults { UserDefaults.standard.set(value, forKey: key) }
        savedDefaults = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = savedMetadata
        savedMetadata = nil
        try await super.tearDown()
    }

    private func manager() -> AudioManager {
        if let audio { return audio }
        let manager = AudioManager()
        audio = manager
        return manager
    }

    private func item(id: String = "episode-1", feed: String = "https://example.com/feed",
                      start: Int? = nil, end: Int? = nil) -> QueueItem {
        var value = QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Show",
                  audioUrl: "https://example.com/audio.mp3", artworkUrl: nil,
                  durationSeconds: 600, podcastUrl: feed, pubDate: nil,
                  startSec: start, endSec: end)
        value.isPrivateFeed = false
        return value
    }

    private func publish(_ item: QueueItem, position: Double = 41, duration: Double = 600) {
        let audio = manager()
        audio.currentItem = item
        audio.testableSetPlaybackState(position: position, duration: duration)
        audio.testableUpdateNowPlayingInfo(for: item)
    }

    private func image() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }

    @available(iOS 27, *)
    private func identifiers() throws -> [MPAppEntityIdentifier] {
        try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyAppEntityIdentifiers] as? [MPAppEntityIdentifier])
    }

    @available(iOS 27, *)
    private func assertPair(for item: QueueItem, file: StaticString = #filePath, line: UInt = #line) throws {
        let actual = try identifiers()
        let expected = NowPlayingEntityIdentifiers.mediaPlayerIdentifiers(for: item)
        XCTAssertEqual(actual.count, 2, file: file, line: line)
        XCTAssertEqual(expected.count, 2, file: file, line: line)
        for (value, canonical) in zip(actual, expected) {
            XCTAssertTrue(value.isEqual(canonical), file: file, line: line)
        }
        // Literal existing entity-query IDs independently pin the canonical helper.
        let episode = try XCTUnwrap(MPAppEntityIdentifier(entityIdentifier:
            EntityIdentifier(for: EpisodeEntity.self, identifier: "\(item.podcastUrl)|\(item.id)")))
        let show = try XCTUnwrap(MPAppEntityIdentifier(entityIdentifier:
            EntityIdentifier(for: PodcastEntity.self, identifier: item.podcastUrl)))
        if actual.count == 2 {
            XCTAssertTrue(actual[0].isEqual(episode), file: file, line: line)
            XCTAssertTrue(actual[1].isEqual(show), file: file, line: line)
        }
    }

    private func assertMetadata(_ item: QueueItem, position: Double, duration: Double,
                                file: StaticString = #filePath, line: UInt = #line) {
        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        XCTAssertEqual(info?[MPMediaItemPropertyTitle] as? String, item.title, file: file, line: line)
        XCTAssertEqual(info?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, position, file: file, line: line)
        XCTAssertEqual(info?[MPMediaItemPropertyPlaybackDuration] as? Double, duration, file: file, line: line)
    }

    func test_wholeEpisode_publishesEpisodeAndShow() throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Now Playing entity publication requires iOS 27") }
        let current = item()
        publish(current)
        try assertPair(for: current)
        assertMetadata(current, position: 41, duration: 600)
        XCTAssertNil(manager().testablePlayerItemUrl)
        XCTAssertEqual(manager().testablePlayerRate, 0)
    }

    func test_episodeSwitch_replacesIDs_andStaleArtworkCannotRestoreThem() throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Now Playing entity publication requires iOS 27") }
        let a = item(id: "A"), b = item(id: "B")
        publish(a)
        let token = manager().testableNowPlayingLoadToken
        publish(b, position: 82, duration: 900)
        manager().testableApplyNowPlayingArtwork(image(), forItemId: a.id, token: token)
        try assertPair(for: b)
        assertMetadata(b, position: 82, duration: 900)
        XCTAssertNotEqual(manager().testableCurrentArtworkItemId, a.id)
    }

    func test_ineligibleSuccessor_removesPreviousIDs() throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Now Playing entity publication requires iOS 27") }
        let successors = [item(id: ""), item(feed: ""), item(start: 10), item(end: 20),
                          item(start: 10, end: 10), item(start: 20, end: 10), item(start: 10, end: 20),
                          item(id: QueueItem.playlistSegmentIdPrefix + "1")]
        for successor in successors {
            publish(item())
            try assertPair(for: item())
            publish(successor, position: 73, duration: 300)
            XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyAppEntityIdentifiers])
            assertMetadata(successor, position: 73, duration: 300)
        }
    }

    func test_progressStateAndCurrentArtwork_preserveIDsAndLiveTiming() throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Now Playing entity publication requires iOS 27") }
        let current = item()
        publish(current)
        let original = try identifiers()
        manager().testableSetPlaybackState(position: 120, duration: 600)
        manager().testableUpdateNowPlayingProgress()
        manager().testableUpdateNowPlayingPlaybackState()
        manager().testableApplyNowPlayingArtwork(image(), forItemId: current.id, token: manager().testableNowPlayingLoadToken)
        let after = try identifiers()
        XCTAssertEqual(after.count, original.count)
        for (value, previous) in zip(after, original) { XCTAssertTrue(value.isEqual(previous)) }
        assertMetadata(current, position: 120, duration: 600)
        XCTAssertNotNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork])
    }

    private func assertArtwork(matches image: UIImage, file: StaticString = #filePath, line: UInt = #line) throws {
        let artwork = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
        XCTAssertEqual(artwork.bounds.size, image.size, file: file, line: line)
        let rendered = try XCTUnwrap(artwork.image(at: image.size))
        let actual = try XCTUnwrap(rendered.pngData())
        let expected = try XCTUnwrap(image.pngData())
        XCTAssertEqual(actual, expected, file: file, line: line)
    }

    func test_cachedArtworkReturn_stillUpdatesOrRemovesIDs() throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Now Playing entity publication requires iOS 27") }
        let a = item(), b = item(feed: "https://other.example/feed")
        publish(a)
        let art = image()
        manager().testableApplyNowPlayingArtwork(art, forItemId: a.id, token: manager().testableNowPlayingLoadToken)
        try assertArtwork(matches: art)
        publish(b, position: 85)
        try assertPair(for: b)
        try assertArtwork(matches: art)
        let bounded = item(feed: b.podcastUrl, start: 10, end: 20)
        publish(bounded, position: 15)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyAppEntityIdentifiers])
        try assertArtwork(matches: art)
        assertMetadata(bounded, position: 15, duration: 600)
    }

    func test_clear_removesIDs() throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Now Playing entity publication requires iOS 27") }
        publish(item())
        try assertPair(for: item())
        manager().testableClearNowPlayingInfo()
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
    }
    func test_privacyChangeRejectsCapturedPublicMetadataAndRetainsTiming() throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Publication requires iOS 27") }
        let capturedPublic = item()
        publish(capturedPublic, position: 91, duration: 600)
        try assertPair(for: capturedPublic)
        manager().currentItem?.isPrivateFeed = true
        manager().testableUpdateNowPlayingInfo(for: capturedPublic)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyAppEntityIdentifiers])
        assertMetadata(capturedPublic, position: 91, duration: 600)
    }

}
