// YourPodsMacTests/MacDockMenuTests.swift
import AppKit
import XCTest
@testable import YourPods

@MainActor
final class MacDockMenuTests: XCTestCase {
    func test_dockMenu_offersFourPlaybackCommands_inOrder() {
        let playing = PlaybackMenuCommand.State(hasCurrentEpisode: true, upNextCount: 1, rate: 1.0)
        let menu = MacDockMenu.make(state: playing, isPlaying: true, target: self, action: #selector(choose(_:)))
        XCTAssertEqual(menu.items.map(\.title), [String(localized: "Pause"), String(localized: "Skip Back"),
                                                 String(localized: "Skip Forward"), String(localized: "Next Episode")])
        XCTAssertEqual(menu.items.map(\.tag), [0, 1, 2, 3])
        XCTAssertTrue(menu.items.allSatisfy(\.isEnabled))
        XCTAssertTrue(menu.items.allSatisfy { $0.action == #selector(choose(_:)) })
        XCTAssertTrue(menu.items.allSatisfy { $0.target === self })
    }

    func test_dockMenu_offersPlay_andDisablesEverything_withNothingToPlay() {
        let idle = PlaybackMenuCommand.State(hasCurrentEpisode: false, upNextCount: 0, rate: 1.0)
        let menu = MacDockMenu.make(state: idle, isPlaying: false, target: self, action: #selector(choose(_:)))
        XCTAssertEqual(menu.items.first?.title, String(localized: "Play"))
        XCTAssertFalse(menu.items.contains(where: \.isEnabled))
    }

    /// Nothing is loaded but an episode is queued: Play starts the queue, and the rest have nothing to act on.
    func test_dockMenu_withOnlyUpNext_enablesPlayOnly() {
        let queued = PlaybackMenuCommand.State(hasCurrentEpisode: false, upNextCount: 1, rate: 1.0)
        let menu = MacDockMenu.make(state: queued, isPlaying: false, target: self, action: #selector(choose(_:)))
        XCTAssertEqual(menu.items.first?.title, String(localized: "Play"))
        XCTAssertEqual(menu.items.map(\.isEnabled), [true, false, false, false], "only Play is enabled")
    }

    func test_symbolsDescribeCommands_withoutAssumingSkipIntervals() {
        let cases: [(PlaybackMenuCommand, Bool, String)] = [
            (.playPause, false, "play"), (.playPause, true, "pause"),
            (.skipBack, false, "gobackward"), (.skipForward, false, "goforward"),
            (.nextEpisode, false, "forward.end")
        ]
        for (command, isPlaying, expected) in cases {
            XCTAssertEqual(MacDockMenu.symbolName(for: command, isPlaying: isPlaying), expected)
        }
    }

    func test_dockImagesAreTemplates_withExistingAccessibleTitles_andOS27Visibility() throws {
        let state = PlaybackMenuCommand.State(hasCurrentEpisode: true, upNextCount: 1, rate: 1.0)
        for isPlaying in [false, true] {
            let menu = MacDockMenu.make(state: state, isPlaying: isPlaying, target: self, action: #selector(choose(_:)))
            for item in menu.items {
                let image = try XCTUnwrap(item.image, item.title)
                XCTAssertTrue(image.isTemplate, item.title)
                XCTAssertEqual(image.accessibilityDescription, item.title)
                if #available(macOS 27.0, *) {
                    XCTAssertEqual(item.preferredImageVisibility, .visible, item.title)
                }
            }
        }
    }

    @objc private func choose(_ sender: NSMenuItem) {}
}
