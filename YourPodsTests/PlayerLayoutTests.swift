import XCTest
import SwiftUI
@testable import YourPods

final class PlayerLayoutTests: XCTestCase {
    func test_preferredAxis_usesContainerAndAccessibility() {
        let rows: [(CGSize, Bool, Axis)] = [
            (CGSize(width: 390, height: 700), false, .vertical),
            (CGSize(width: 800, height: 500), false, .horizontal),
            (CGSize(width: 639, height: 400), false, .vertical),
            (CGSize(width: 640, height: 400), false, .horizontal),
            (CGSize(width: 640, height: 640), false, .vertical),
            (CGSize(width: 800, height: 500), true, .vertical),
            (CGSize(width: 500, height: 800), false, .vertical),
            (.zero, false, .vertical)
        ]
        for (size, isAccessibilitySize, expected) in rows {
            XCTAssertEqual(PlayerLayout.preferredAxis(for: size, isAccessibilitySize: isAccessibilitySize), expected,
                           "container \(size), accessibility \(isAccessibilitySize)")
        }
    }

    func test_artworkSide_fitsBothDimensionsWithoutOverflow() {
        let rows: [(CGSize, CGFloat)] = [
            (CGSize(width: 390, height: 700), 300),
            (CGSize(width: 200, height: 180), 180),
            (CGSize(width: 180, height: 200), 180),
            (CGSize(width: 300, height: 300), 300),
            (CGSize(width: 0.5, height: 1), 0.5),
            (.zero, 0),
            (CGSize(width: 0, height: 180), 0),
            (CGSize(width: 200, height: 0), 0),
            (CGSize(width: -1, height: 180), 0),
            (CGSize(width: 200, height: -1), 0),
            (CGSize(width: CGFloat.infinity, height: 180), 0),
            (CGSize(width: 200, height: CGFloat.infinity), 0),
            (CGSize(width: -CGFloat.infinity, height: 180), 0),
            (CGSize(width: 200, height: -CGFloat.infinity), 0),
            (CGSize(width: CGFloat.nan, height: 180), 0),
            (CGSize(width: 200, height: CGFloat.nan), 0)
        ]
        for (size, expected) in rows {
            let side = PlayerLayout.artworkSide(in: size)
            XCTAssertEqual(side, expected, "available pane \(size)")
            XCTAssertTrue(side.isFinite)
            XCTAssertGreaterThanOrEqual(side, 0)
        }
    }

    // MARK: - Show notes under the controls (Duo unfolded, iPad: 2026-12-08)

    /// Regular width (iPad, the unfolded Duo, every Mac window) has room below the controls for the episode's notes; compact width
    /// (iPhone, the folded Duo, a narrow iPad split) keeps the player as it was.
    func test_showsNotes_onlyWithRoom_andOnlyWithNotes() {
        let rows: [(name: String, hasRoom: Bool, notes: String?, shown: Bool)] = [
            ("room and notes", true, "<p>About the show</p>", true),
            ("compact width", false, "<p>About the show</p>", false),
            ("no notes", true, nil, false),
            ("EDGE: whitespace only", true, "  \n\t", false),
        ]
        for row in rows {
            XCTAssertEqual(PlayerLayout.showsNotes(hasRoom: row.hasRoom, notes: row.notes), row.shown, row.name)
        }
        XCTAssertTrue(PlayerLayout.hasRoomForNotes(horizontalSizeClass: .regular))
        XCTAssertFalse(PlayerLayout.hasRoomForNotes(horizontalSizeClass: .compact))
        XCTAssertFalse(PlayerLayout.hasRoomForNotes(horizontalSizeClass: nil), "EDGE: no size class yet")
    }

    /// The notes sit under the controls in the one controls column both layouts share, are imported from HTML only in a task (the
    /// import uses WebKit, which must never run in `body`, and the player's body runs on every position tick), and open links through
    /// the show notes' own filter.
    func test_theNotesSection_isMountedUnderTheControls_andImportsInATask() throws {
        let player = try Self.read("YourPods/YourPods/Views/PlayerView.swift")
        let controls = try XCTUnwrap(player.range(of: "private func playerControls("))
        let tips = try XCTUnwrap(player.range(of: "PlayerTipRows(podcastUrl:", range: controls.upperBound..<player.endIndex))
        let gate = try XCTUnwrap(player.range(of: "PlayerLayout.showsNotes(hasRoom: hasRoomForNotes",
                                              range: tips.upperBound..<player.endIndex), "gated after the tips")
        let mount = try XCTUnwrap(player.range(of: "PlayerShowNotesSection(notes:", range: gate.upperBound..<player.endIndex))
        XCTAssertLessThan(mount.lowerBound, try XCTUnwrap(player.range(of: "private var transcriptDescriptorTaskKey")).lowerBound,
                          "inside playerControls")
        let sectionStart = try XCTUnwrap(player.range(of: "private struct PlayerShowNotesSection"))
        let section = String(player[sectionStart.lowerBound...])
        XCTAssertTrue(section.contains(".task(id: notes)"), "imported once per notes value")
        let task = try XCTUnwrap(section.range(of: ".task(id: notes)"))
        XCTAssertTrue(section[task.upperBound...].contains("htmlAttributedString()"), "the WebKit import is inside the task")
        let bodyPart = String(section[..<task.lowerBound])
        XCTAssertFalse(bodyPart.contains("htmlAttributedString("), "never in body")
        XCTAssertFalse(bodyPart.contains("strippingHTML("), "no per-tick HTML work in body")
        XCTAssertTrue(section.contains(".environment(\\.openURL, EpisodeDetailSheet.showNotesLinks)"))
        XCTAssertTrue(section.contains("Text(\"About This Episode\")"), "the heading Episode Details already uses and translates")
        XCTAssertTrue(section.contains(".accessibilityAddTraits(.isHeader)"))
        XCTAssertTrue(section.contains(".textSelection(.enabled)"))
    }

    /// The Mac draws an unstyled `Button` as a bordered push button, too wide for five in a row, so the fitting row fell back to a
    /// column (2026-12-08). The rows are plain on the Mac, like the mini player and Episode Details; iOS keeps its tinted default. The
    /// notes show on every Mac window, and the iOS size class decides only on iOS.
    func test_theMacPlayer_drawsPlainRowButtons_andAlwaysHasRoomForNotes() throws {
        let player = try Self.read("YourPods/YourPods/Views/PlayerView.swift")
        let rowStart = try XCTUnwrap(player.range(of: "private struct PlayerFittingRow"))
        let row = String(player[rowStart.lowerBound...].prefix(900))
        let mac = try XCTUnwrap(row.range(of: "#if os(macOS)"))
        let plain = try XCTUnwrap(row.range(of: ".buttonStyle(.plain)"))
        XCTAssertLessThan(mac.lowerBound, plain.lowerBound, "plain only on the Mac")
        let room = try XCTUnwrap(player.range(of: "private var hasRoomForNotes: Bool"))
        let roomBody = String(player[room.upperBound...].prefix(400))
        XCTAssertTrue(roomBody.contains("PlayerLayout.hasRoomForNotes(horizontalSizeClass: horizontalSizeClass)"))
        XCTAssertTrue(roomBody.contains("#else") && roomBody.contains("true"), "every Mac window")
        XCTAssertFalse(player.contains("#if os(iOS)\n/// The episode's notes under the full player's controls"), "the section compiles on the Mac too")
    }

    private static func read(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
}
