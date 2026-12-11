import XCTest
@testable import YourPods

/// The note editor's time and clip draft: the text a person types, what a draft is
/// worth saving as, and which of its values moved. The web's `parseTimeInput` and
/// `noteEditChanges` (the web app's note editor) are the reference.
final class NoteEditDraftTests: XCTestCase {

    // MARK: - NoteTimeText

    func test_parse_table() {
        let rows: [(text: String, seconds: Double?)] = [
            ("75", 75), ("2:05", 125), ("1:02:03", 3723), (" 2:05 ", 125),
            ("1:75", 135),          // the web is lenient about a part over 59
            ("1.5", 1.5),
            ("a:b", nil), ("", nil), ("   ", nil), ("-5", nil), ("1:2:3:4", nil),
            ("2:", nil), (":30", nil), ("nan", nil), ("inf", nil), ("0x10", nil), ("1e3", nil),
            // A ceiling at 99:59:59: a longer run of digits is finite, but `DurationFormatting` must never see it.
            ("99:59:59", 359_999), ("100:00:00", nil), ("359999", 359_999), ("360000", nil),
            ("9999999999999999999", nil), ("999999999999999999:00", nil),
        ]
        for row in rows {
            XCTAssertEqual(NoteTimeText.parse(row.text), row.seconds, "parse(\"\(row.text)\")")
        }
    }

    func test_format_isTheTimestampFormat_andDropsFractions() {
        XCTAssertEqual(NoteTimeText.format(125.9), "2:05")
        XCTAssertEqual(NoteTimeText.format(3723), "1:02:03")
        XCTAssertEqual(NoteTimeText.format(0), "0:00")
    }

    // MARK: - NoteEditDraft

    func test_setHasClip_defaultsToTheTimeAndThirtySeconds_cappedAtTheDuration() {
        let rows: [(duration: Double?, start: Double, end: Double)] = [
            (nil, 100, 130),
            (110, 100, 110),
            (500, 100, 130),
            // The web reads `episodeDuration || t + 30`: a duration of 0 (or less) is "unknown", not a cap.
            (0, 100, 130),
            (-1, 100, 130),
            (.nan, 100, 130),
        ]
        for row in rows {
            var draft = NoteEditDraft(timestampSec: 100, transcriptStartSec: nil, transcriptEndSec: nil,
                                      durationSec: row.duration)
            XCTAssertFalse(draft.hasClip, "a note with no bounds starts without a clip")
            draft.setHasClip(true, durationSec: row.duration)
            XCTAssertTrue(draft.hasClip)
            XCTAssertEqual(draft.clipStartSec, row.start, "duration \(String(describing: row.duration)): start")
            XCTAssertEqual(draft.clipEndSec, row.end, "duration \(String(describing: row.duration)): end")
        }
    }

    func test_setHasClip_off_clearsTheFlag() {
        var draft = NoteEditDraft(timestampSec: 100, transcriptStartSec: 90, transcriptEndSec: 120, durationSec: nil)
        XCTAssertTrue(draft.hasClip)
        draft.setHasClip(false, durationSec: nil)
        XCTAssertFalse(draft.hasClip)
    }

    func test_init_holdsTheNotesOwnClip_onlyWhenBothBoundsAreGiven() {
        let rows: [(start: Double?, end: Double?, hasClip: Bool)] = [
            (190, 215, true), (190, nil, false), (nil, 215, false), (nil, nil, false),
        ]
        for row in rows {
            let draft = NoteEditDraft(timestampSec: 200, transcriptStartSec: row.start, transcriptEndSec: row.end,
                                      durationSec: 3_000)
            XCTAssertEqual(draft.hasClip, row.hasClip, "\(String(describing: row.start))…\(String(describing: row.end))")
            if row.hasClip {
                XCTAssertEqual(draft.clipStartSec, 190)
                XCTAssertEqual(draft.clipEndSec, 215)
            } else {
                XCTAssertEqual(draft.clipStartSec, 200, "not shown, but ready: the time")
                XCTAssertEqual(draft.clipEndSec, 230)
            }
        }
    }

    func test_isValid_table() {
        func draft(time: Double, clip: (Double, Double)?) -> NoteEditDraft {
            NoteEditDraft(timestampSec: time, transcriptStartSec: clip?.0, transcriptEndSec: clip?.1, durationSec: nil)
        }
        let rows: [(name: String, draft: NoteEditDraft, valid: Bool)] = [
            ("time -1", draft(time: -1, clip: nil), false),
            ("time nan", draft(time: .nan, clip: nil), false),
            ("clip 10…10", draft(time: 5, clip: (10, 10)), false),
            ("clip 10…9", draft(time: 5, clip: (10, 9)), false),
            ("clip -1…5", draft(time: 5, clip: (-1, 5)), false),
            ("clip 10…nan", draft(time: 5, clip: (10, .nan)), false),
            ("clip 10…40", draft(time: 5, clip: (10, 40)), true),
            ("no clip at time 0", draft(time: 0, clip: nil), true),
        ]
        for row in rows {
            XCTAssertEqual(row.draft.isValid, row.valid, row.name)
        }
    }

    func test_isValid_ignoresTheClipFields_whenThereIsNoClip() {
        var draft = NoteEditDraft(timestampSec: 5, transcriptStartSec: 10, transcriptEndSec: 9, durationSec: nil)
        XCTAssertFalse(draft.isValid)
        draft.setHasClip(false, durationSec: nil)
        XCTAssertTrue(draft.isValid, "a removed clip's leftover range is not saved, so it cannot block the save")
    }

    /// The clip blocks a save only where it will be sent: a stored range with end <= start (a zero-length transcript
    /// line, or a note the web saved unchecked) that the person never touched goes out as `.unchanged`.
    func test_canSave_checksTheClipOnlyWhereItWillBeSent() {
        let degenerate = NoteEditDraft(timestampSec: 5, transcriptStartSec: 0, transcriptEndSec: 0, durationSec: nil)
        let good = NoteEditDraft(timestampSec: 5, transcriptStartSec: 10, transcriptEndSec: 40, durationSec: nil)
        let plain = NoteEditDraft(timestampSec: 5, transcriptStartSec: nil, transcriptEndSec: nil, durationSec: nil)
        typealias Edit = (NoteEditDraft) -> NoteEditDraft
        let rows: [(name: String, original: NoteEditDraft?, edit: Edit, canSave: Bool)] = [
            ("an untouched degenerate clip", degenerate, { $0 }, true),
            ("a degenerate clip, time moved", degenerate, { var d = $0; d.timestampSec = 9; return d }, true),
            ("a degenerate clip, removed", degenerate, { var d = $0; d.setHasClip(false, durationSec: nil); return d }, true),
            ("a degenerate clip, start moved (sent, still invalid)", degenerate, { var d = $0; d.clipStartSec = 5; return d }, false),
            ("a degenerate clip, fixed", degenerate, { var d = $0; d.clipEndSec = 30; return d }, true),
            ("a good clip, end set invalid", good, { var d = $0; d.clipEndSec = 5; return d }, false),
            ("no clip, one added (valid default)", plain, { var d = $0; d.setHasClip(true, durationSec: nil); return d }, true),
            ("no clip, one added then made invalid", plain, { var d = $0; d.setHasClip(true, durationSec: nil); d.clipEndSec = d.clipStartSec; return d }, false),
            ("time moved to -1", good, { var d = $0; d.timestampSec = -1; return d }, false),
            ("create: a valid clip", nil, { _ in good }, true),
            ("create: a degenerate clip is sent whole, so it blocks", nil, { _ in degenerate }, false),
            ("create: no clip", nil, { _ in plain }, true),
        ]
        for row in rows {
            XCTAssertEqual(row.edit(row.original ?? plain).canSave(against: row.original), row.canSave, row.name)
        }
    }

    // MARK: - Typed text counts before Return

    /// `applying` reads the text typed in each field as its value without waiting for Return, so Save follows the keystrokes: a
    /// valid end typed into an invalid draft enables Save at once. Mirrors the commit rule (`commit(text:to:)`).
    func test_applying_readsTypedTextAsTheValue_table() {
        // A clip of 10…9: invalid until the end is fixed.
        let broken = NoteEditDraft(timestampSec: 5, transcriptStartSec: 10, transcriptEndSec: 9, durationSec: nil)
        let rows: [(name: String, time: String, start: String, end: String, expected: (Double, Double, Double), canSave: Bool)] = [
            ("nothing typed (text reads as the values)", "0:05", "0:10", "0:09", (5, 10, 9), false),
            ("a valid end typed", "0:05", "0:10", "0:40", (5, 10, 40), true),
            ("an end typed that is not a time reverts", "0:05", "0:10", "abc", (5, 10, 9), false),
            ("EDGE: 65 and 1:75 parse like the web", "65", "1:05", "1:75", (65, 65, 135), true),
            ("a start typed past the end", "0:05", "0:50", "0:09", (5, 50, 9), false),
            ("a time over the ceiling is refused", "100:00:00", "0:10", "0:40", (5, 10, 40), true),
        ]
        for row in rows {
            let typed = broken.applying(timeText: row.time, clipStartText: row.start, clipEndText: row.end)
            XCTAssertEqual(typed.timestampSec, row.expected.0, "\(row.name): time")
            XCTAssertEqual(typed.clipStartSec, row.expected.1, "\(row.name): start")
            XCTAssertEqual(typed.clipEndSec, row.expected.2, "\(row.name): end")
            XCTAssertEqual(typed.canSave(against: nil), row.canSave, "\(row.name): canSave")
        }
    }

    func test_applying_ignoresClipText_whenTheClipIsOff() {
        var draft = NoteEditDraft(timestampSec: 5, transcriptStartSec: 10, transcriptEndSec: 40, durationSec: nil)
        draft.setHasClip(false, durationSec: nil)
        let typed = draft.applying(timeText: "0:05", clipStartText: "9:00", clipEndText: "9:30")
        XCTAssertEqual(typed.clipStartSec, 10)
        XCTAssertEqual(typed.clipEndSec, 40)
    }

    func test_applying_keepsAFractionTheFieldCannotShow() {
        let draft = NoteEditDraft(timestampSec: 65.5, transcriptStartSec: nil, transcriptEndSec: nil, durationSec: nil)
        XCTAssertEqual(draft.applying(timeText: "1:05", clipStartText: "", clipEndText: "").timestampSec, 65.5,
                       "text that reads as the value leaves it exactly as it was")
    }

    func test_commit_reportsOnlyTextThatIsNotATime() {
        var draft = NoteEditDraft(timestampSec: 65.5, transcriptStartSec: nil, transcriptEndSec: nil, durationSec: nil)
        let rows: [(text: String, accepted: Bool, value: Double)] = [
            ("1:05", true, 65.5), ("1:75", true, 135), ("65", true, 65), ("abc", false, 65), ("", false, 65),
        ]
        for row in rows {
            XCTAssertEqual(draft.commit(text: row.text, to: \.timestampSec), row.accepted, "\"\(row.text)\"")
            XCTAssertEqual(draft.timestampSec, row.value, "\"\(row.text)\"")
        }
    }

    /// The clip footer warns only about a range that will be sent: an untouched degenerate stored range is not sent.
    func test_clipBlocksSave_onlyWhereTheClipWillBeSent() {
        let degenerate = NoteEditDraft(timestampSec: 5, transcriptStartSec: 0, transcriptEndSec: 0, durationSec: nil)
        let good = NoteEditDraft(timestampSec: 5, transcriptStartSec: 10, transcriptEndSec: 40, durationSec: nil)
        var touched = degenerate
        touched.clipStartSec = 5
        var removed = degenerate
        removed.setHasClip(false, durationSec: nil)
        XCTAssertFalse(degenerate.clipBlocksSave(against: degenerate), "untouched: not sent, so no warning")
        XCTAssertTrue(touched.clipBlocksSave(against: degenerate), "moved and still invalid: sent, so blocked")
        XCTAssertFalse(removed.clipBlocksSave(against: degenerate), "removed: not sent")
        XCTAssertTrue(degenerate.clipBlocksSave(against: nil), "a new note sends the clip whole")
        XCTAssertFalse(good.clipBlocksSave(against: nil))
    }

    func test_theEditor_judgesSaveAndTheFooterOnTheTypedDraft() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/Components/AddEditNoteSheet.swift"),
                                encoding: .utf8)
        XCTAssertTrue(source.contains("typedDraft.canSave(against: originalForSave)"), "Save follows the keystrokes")
        XCTAssertTrue(source.contains("draft.applying(timeText: timeText, clipStartText: clipStartText, clipEndText: clipEndText)"))
        XCTAssertTrue(source.contains("typed.clipBlocksSave(against: originalForSave)"), "the warning shows only for a clip that will be sent")
        XCTAssertTrue(source.contains("if !draft.commit(text: typed.wrappedValue, to: path) {"), "the revert log fires only for text that is not a time")
    }

    func test_usableClip_table() {
        let rows: [(start: Double?, end: Double?, usable: Bool)] = [
            (10, 40, true), (0, 5, true), (0, 0, false), (10, 10, false), (10, 9, false), (-1, 5, false),
            (nil, 5, false), (5, nil, false), (nil, nil, false), (.nan, 5, false), (5, .infinity, false),
        ]
        for row in rows {
            let clip = NoteEditDraft.usableClip(start: row.start, end: row.end)
            XCTAssertEqual(clip != nil, row.usable, "\(String(describing: row.start))…\(String(describing: row.end))")
            if row.usable { XCTAssertEqual(clip?.start, row.start); XCTAssertEqual(clip?.end, row.end) }
        }
    }

    func test_changes_sendOnlyWhatMoved() {
        typealias Edit = (NoteEditDraft) -> NoteEditDraft
        let clipped = NoteEditDraft(timestampSec: 125, transcriptStartSec: 120.4, transcriptEndSec: 240.2, durationSec: 3_000)
        let plain = NoteEditDraft(timestampSec: 125, transcriptStartSec: nil, transcriptEndSec: nil, durationSec: 3_000)
        let rows: [(name: String, original: NoteEditDraft, edit: Edit, time: Double?, clip: NoteClipEdit)] = [
            ("untouched, clipped", clipped, { $0 }, nil, .unchanged),
            ("untouched, plain", plain, { $0 }, nil, .unchanged),
            ("time moved", plain, { var d = $0; d.timestampSec = 95; return d }, 95, .unchanged),
            ("clip removed when one existed", clipped, { var d = $0; d.setHasClip(false, durationSec: 3_000); return d },
             nil, .cleared),
            ("clip 'removed' when none existed", plain, { var d = $0; d.setHasClip(false, durationSec: 3_000); return d },
             nil, .unchanged),
            ("clip added", plain, { var d = $0; d.setHasClip(true, durationSec: 3_000); return d },
             nil, .set(startSec: 125, endSec: 155)),
            ("clip end moved", clipped, { var d = $0; d.clipEndSec = 300; return d },
             nil, .set(startSec: 120.4, endSec: 300)),
            ("clip start moved", clipped, { var d = $0; d.clipStartSec = 100; return d },
             nil, .set(startSec: 100, endSec: 240.2)),
            ("the same bounds", clipped, { var d = $0; d.clipStartSec = 120.4; d.clipEndSec = 240.2; return d },
             nil, .unchanged),
            ("time and clip both moved", clipped, { var d = $0; d.timestampSec = 130; d.clipEndSec = 250; return d },
             130, .set(startSec: 120.4, endSec: 250)),
        ]
        for row in rows {
            let changes = row.edit(row.original).changes(from: row.original)
            XCTAssertEqual(changes.timestampSec, row.time, "\(row.name): time")
            XCTAssertEqual(changes.clip, row.clip, "\(row.name): clip")
        }
    }
}
