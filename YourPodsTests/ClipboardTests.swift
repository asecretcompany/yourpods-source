import UIKit
import XCTest
@testable import YourPods

/// `Clipboard.copy`: the one place the app writes text to the system clipboard.
final class ClipboardTests: XCTestCase {

    @MainActor
    func test_copy_putsTheTextOnTheGivenPasteboard() throws {
        // A board of the test's own, so the run never touches the simulator's general pasteboard.
        let board = try XCTUnwrap(UIPasteboard(name: UIPasteboard.Name("yourpods.tests.\(UUID())"), create: true))
        defer { UIPasteboard.remove(withName: board.name) }
        Clipboard.copy("https://example.com/feed.xml", what: "test", to: board)
        XCTAssertEqual(board.string, "https://example.com/feed.xml")
    }
}
