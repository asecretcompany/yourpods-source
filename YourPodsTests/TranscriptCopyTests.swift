import XCTest
@testable import YourPods

/// Copy Transcript in a transcript line's menu: offered only where Save Transcript is,
/// never for an Ultra transcript, and it asks for Mac Extras where Save would.
final class TranscriptCopyTests: XCTestCase {

    func test_copyTranscriptAction_followsSaveAvailability() {
        let table: [(TranscriptExportAvailability?, TranscriptCopy.Action?)] = [
            (.available, .copy), (.locked, .unlock), (.ultraSource, nil), (.inactive, nil),
            (.noSelection, nil), (.invalidTiming, nil), (nil, nil),
        ]
        for (availability, expected) in table {
            XCTAssertEqual(TranscriptCopy.action(for: availability), expected, String(describing: availability))
        }
    }

    func test_text_joinsLinesWithSpeakers_skipsBlank_noTimestamps() {
        let a = TranscriptItem(text: "Hello there", start: 0, duration: 2)
        let b = TranscriptItem(text: "  ", start: 2, duration: 1)
        let c = TranscriptItem(text: "Welcome back", start: 3, duration: 2)
        XCTAssertEqual(TranscriptCopy.text(of: [a, b, c], speakers: [a.id: "Ana"]), "Ana: Hello there\nWelcome back")
    }
}
