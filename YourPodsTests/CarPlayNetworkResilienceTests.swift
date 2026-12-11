import XCTest
@testable import YourPods

/// Tests for CarPlay resilience improvements:
/// - Play handler should use play() not playEpisode() for instant resume
/// - Deferred initialization when dependencies aren't ready
///
/// These tests verify the logic contracts that CarPlayService must satisfy,
/// mirroring the handler behavior without requiring actual CarPlay framework.
@MainActor
final class CarPlayNetworkResilienceTests: XCTestCase {
    
    // MARK: - Play Handler Should Use play()
    
    /// The CarPlay "Now Playing" current item handler should call play()
    /// which handles both hot resume and cold-start bootstrap,
    /// rather than playEpisode() which does full URL resolution.
    func test_carPlayPlayHandler_shouldCallPlay_notPlayEpisode() {
        let manager = AudioManager()
        
        // Simulate a restored (cold-start) state: currentItem exists but player has no loaded item
        let item = QueueItem(
            id: "restored-ep", title: "Restored Episode", podcastTitle: "Test Pod",
            audioUrl: "https://example.com/episode.mp3", artworkUrl: nil,
            durationSeconds: 300, positionSeconds: 120,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        manager.currentItem = item
        
        // play() should handle cold-start bootstrap via its internal check:
        // if player.currentItem == nil, let restoredItem = currentItem { ... }
        // This is instant and doesn't require URL resolution.
        
        // Verify that play() can be called without error on a cold-start state
        // (The actual handler change is in CarPlayService, but we verify the
        //  AudioManager.play() contract handles the cold-start case)
        manager.play()
        
        // After play(), the current item should still be set
        XCTAssertEqual(manager.currentItem?.id, "restored-ep",
                       "play() should preserve the current item during cold-start bootstrap")
    }
    
    /// play() should work for hot resume (player already has content loaded)
    ///
    /// FIX: the original version of this test built
    /// a bare `AudioManager()` with NO loaded `AVPlayerItem`, set `currentItem` directly,
    /// called `play()`, and asserted only `errorMessage == nil`. That is structurally
    /// identical to `test_carPlayPlayHandler_shouldCallPlay_notPlayEpisode` directly
    /// above — which even says so in its own comment — so it passed whether or not the
    /// hot-resume branch ever ran. `play()`'s hot-resume branch
    /// (`player.currentItem != nil`, AudioManager.swift :1067's `else`) had NO coverage
    /// at all.
    ///
    /// This version loads a REAL `AVPlayerItem` into the engine first (`autoPlay: false`,
    /// so `play()` is never implicitly invoked during setup) — that is what actually
    /// makes `player.currentItem != nil` true for the branch under test.
    /// `positionSeconds: 0` keeps that load from ever reaching `await player.seek` — a
    /// recorded hazard against an asset that can never resolve — which this test has no
    /// reason to exercise at all.
    func test_play_hotResume_worksWithoutURLResolution() async {
        let manager = AudioManager()

        let item = QueueItem(
            id: "hot-ep", title: "Hot Episode", podcastTitle: "Test Pod",
            audioUrl: "https://example.com/episode.mp3", artworkUrl: nil,
            durationSeconds: 300, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )

        // Load the item into the real AVQueuePlayer without starting playback, so the
        // subsequent play() below is genuinely a hot resume, not a cold-start bootstrap.
        await manager.playEpisode(item, autoPlay: false)
        XCTAssertNotNil(manager.testablePlayerItemUrl,
                        "precondition: the engine must hold a real item for this to be hot resume, not cold-start")

        manager.play()

        // Hot resume (player.currentItem != nil) takes the synchronous
        // startPlayerAtCurrentRate() path and sets isPlaying immediately; cold-start
        // instead kicks an unstructured Task and returns with isPlaying still false.
        // This is the distinction the old assertion (errorMessage == nil alone) could
        // not tell apart from the cold-start test directly above.
        XCTAssertTrue(manager.isPlaying,
                     "hot resume must start playback synchronously, without routing back through playEpisode")
        XCTAssertNil(manager.errorMessage,
                     "play() should not produce an error for hot resume")
    }
    
    // MARK: - Offline Banner Auto-Dismissal
    
    /// The OfflineBanner uses @Observable NetworkMonitor, so when
    /// isConnected changes back to true, the banner should auto-hide.
    /// This test verifies the logic function used by the view.
    func test_offlineBanner_autoHides_whenConnectivityRestored() {
        // When connected, banner should not show
        let showWhenConnected = OfflineBannerLogic.shouldShowBanner(
            isConnected: true, isVaultMode: false
        )
        XCTAssertFalse(showWhenConnected,
                       "Banner should not show when connected")
        
        // When disconnected, banner should show (non-vault)
        let showWhenDisconnected = OfflineBannerLogic.shouldShowBanner(
            isConnected: false, isVaultMode: false
        )
        XCTAssertTrue(showWhenDisconnected,
                      "Banner should show when disconnected in non-vault mode")
        
        // When disconnected but vault mode, banner should not show
        let showWhenVault = OfflineBannerLogic.shouldShowBanner(
            isConnected: false, isVaultMode: true
        )
        XCTAssertFalse(showWhenVault,
                       "Banner should not show in vault mode even when disconnected")
    }
}
