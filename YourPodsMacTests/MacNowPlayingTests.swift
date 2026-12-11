// YourPodsMacTests/MacNowPlayingTests.swift
import XCTest
import MediaPlayer
@testable import YourPods

/// The Mac's Now Playing helpers. Read-only: pure functions and the drawn placeholder.
@MainActor
final class MacNowPlayingTests: XCTestCase {
    /// The keyboard's ⏭ key reaches the app as next-track. On the Mac it skips forward until the
    /// listener picks otherwise in Headphone Controls.
    func test_theNextTrackKey_skipsForwardByDefault() {
        XCTAssertEqual(RemoteCommandAction.defaultNextTrack, .skipForward)
    }

    func test_onlyARealLaunchReports() {
        XCTAssertTrue(MacNowPlaying.reportsPlaybackState(isTestHost: false))
        XCTAssertFalse(MacNowPlaying.reportsPlaybackState(isTestHost: true),
                       "a test run must not take the system's Now Playing slot")
    }

    func test_line_perState() {
        let rows: [(state: MPNowPlayingPlaybackState, line: String)] = [
            (.playing, "⟦mac-nowplaying⟧ playbackState=playing"),
            (.paused, "⟦mac-nowplaying⟧ playbackState=paused"),
            (.stopped, "⟦mac-nowplaying⟧ playbackState=stopped"),
        ]
        for row in rows {
            XCTAssertEqual(MacNowPlaying.line(row.state), row.line)
        }
    }

    func test_placeholderArtwork_isDrawnAtFullSize() {
        let image = NowPlayingPlaceholderArtwork.image
        XCTAssertEqual(image.size, NSSize(width: 600, height: 600))
        XCTAssertFalse(image.representations.isEmpty, "drawn once into a bitmap, not lazily")
    }
}
