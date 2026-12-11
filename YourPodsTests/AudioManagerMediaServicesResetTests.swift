import XCTest
import AVFoundation
@testable import YourPods

/// Media-services reset recovery.
///
/// When `mediaserverd` restarts out from under the process, every AVFoundation
/// object the app holds is orphaned: the `AVQueuePlayer` keeps answering, but
/// `play()` returns without error, `rate` stays 0, and no notification fires.
/// Apple's required remedy is to dispose and rebuild the player, re-apply the
/// session category/mode/policy, and re-activate (here, through the reload, only
/// when playback was wanted).
///
/// This is the mechanism behind the 2026-08-17 field report — Siri interrupted
/// playback, audio never came back, the play button did nothing, and ONLY a
/// force-quit restored it. Force-quit-only recovery is the signature: nothing
/// in-process could rebuild the audio stack, because the player was a
/// process-lifetime `let` and `play()`'s only reload branch is gated on
/// `player.currentItem == nil` — the one condition an orphaning does NOT
/// produce.
@MainActor
final class AudioManagerMediaServicesResetTests: XCTestCase {

    private func makeItem(id: String, title: String = "Episode") -> QueueItem {
        QueueItem(
            id: id,
            title: title,
            podcastTitle: "Podcast",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 0,
            podcastUrl: "https://example.com/feed",
            pubDate: nil
        )
    }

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

    // MARK: - Rebuild

    /// The orphaned player must be replaced, not reused. Identity is the only
    /// observable proof — a reused instance is exactly the wedge, since every
    /// method on it succeeds silently while producing no audio.
    func test_rebuildsPlayer_whenMediaServicesReset() {
        let manager = AudioManager()
        let before = manager.testablePlayerIdentity

        manager.testableHandleMediaServicesReset()

        XCTAssertNotEqual(before, manager.testablePlayerIdentity,
                          "A media-services reset must replace the AVQueuePlayer — the old instance is orphaned and will never produce audio again")
    }

    /// Rebuilding must not lose the listener's place. `currentItem` and
    /// `currentPosition` are load-bearing: the UI, the lock screen, and the
    /// sync push all read them.
    func test_preservesCurrentItemAndPosition_whenMediaServicesReset() {
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1", title: "Kept Across Reset")
        manager.currentPosition = 1234

        manager.testableHandleMediaServicesReset()

        XCTAssertEqual(manager.currentItem?.id, "ep-1",
                       "The episode must survive a media-services reset")
        XCTAssertEqual(manager.currentPosition, 1234, accuracy: 0.001,
                       "Playback position must survive a media-services reset")
    }

    /// EDGE: the rebuilt player is empty and is not playing. Reporting
    /// `isPlaying == true` here is the exact lie that traps the transport
    /// control — `togglePlayPause()` branches on this flag, so a false `true`
    /// turns the user's next play tap into `pause()`.
    func test_doesNotReportPlaying_immediatelyAfterMediaServicesReset() {
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        manager.isPlaying = true

        manager.testableHandleMediaServicesReset()

        XCTAssertFalse(manager.isPlaying,
                       "A freshly rebuilt player has no item and no rate — claiming isPlaying traps togglePlayPause() into sending the next play tap to pause()")
    }

    // MARK: - Observer registration guard
    //
    // The handler above is dead code unless something actually calls it. The
    // whole field bug was the absence of this observer, so a source scan is
    // the regression guard — same rationale as `AVAssetSyncAccessGuardTests`
    // and `WidgetInteractivityGuardTests`. A behavioural test cannot cover it:
    // XCTest cannot make `mediaserverd` reset.

    func test_audioManagerObservesMediaServicesWereResetNotification() throws {
        var repoRoot = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/ThisFile.swift
        repoRoot.deleteLastPathComponent()               // …/YourPodsTests
        repoRoot.deleteLastPathComponent()               // repo root
        let source = repoRoot.appendingPathComponent("YourPods/YourPods/Audio/AudioManager.swift")

        let contents = try String(contentsOf: source, encoding: .utf8)
        XCTAssertGreaterThan(contents.count, 10_000,
                             "AudioManager.swift read back implausibly small — the path in this test is wrong")

        XCTAssertTrue(contents.contains("mediaServicesWereResetNotification"),
                      "AudioManager must observe AVAudioSession.mediaServicesWereResetNotification — without it the app is structurally blind to a mediaserverd restart and only a force-quit recovers playback")
    }
}
