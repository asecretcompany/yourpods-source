import Foundation

/// Parsing and formatting of the time fields in the note editor.
enum NoteTimeText {
    /// The longest time `parse` accepts, 99:59:59 (359 999 s): a longer run of digits is a finite number, but no episode is that
    /// long, and the clock formatter must never be handed one.
    static let maxSeconds: Double = 359_999

    /// Web `AddNoteModal.parseTimeInput`: "s", "m:ss" or "h:mm:ss" after trimming; every part a non-negative number; else nil.
    ///
    /// A part is digits with an optional decimal point, so `nan`, `inf`, `1e3` and `0x10` (all of which `Double` would
    /// read) are refused. Like the web, a part over 59 is allowed: `1:75` is 135 seconds.
    ///
    /// Above `maxSeconds` the answer is nil.
    static func parse(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var seconds = 0.0
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
                  let value = Double(part), value.isFinite else { return nil }
            seconds = seconds * 60 + value
            // Checked per part so an overlong run cannot overflow to infinity before the ceiling sees it.
            guard seconds <= maxSeconds else { return nil }
        }
        return seconds
    }

    /// `DurationFormatting.timestamp`: whole seconds, so a fractional value does not round-trip through it.
    static func format(_ seconds: Double) -> String {
        DurationFormatting.timestamp(seconds)
    }
}

/// What the note editor holds for a note's time and clip range while it is open.
struct NoteEditDraft: Equatable {
    var timestampSec: Double
    var hasClip: Bool
    var clipStartSec: Double
    var clipEndSec: Double

    /// `hasClip` when both bounds are given; otherwise the clip fields hold `setHasClip(true)`'s default range (not shown).
    init(timestampSec: Double, transcriptStartSec: Double?, transcriptEndSec: Double?, durationSec: Double?) {
        self.timestampSec = timestampSec
        self.hasClip = false
        self.clipStartSec = timestampSec
        self.clipEndSec = timestampSec
        if let transcriptStartSec, let transcriptEndSec {
            hasClip = true
            clipStartSec = transcriptStartSec
            clipEndSec = transcriptEndSec
        } else {
            setHasClip(true, durationSec: durationSec)
            hasClip = false
        }
    }

    /// Turning on resets the range to `timestampSec` … `min(timestampSec + 30, durationSec)`, or 30 seconds long when the duration
    /// is unknown. The web reads `episodeDuration || t + 30`, so a duration of 0 (a feed that says `0`) is unknown, not a cap.
    /// Turning off keeps the fields, which are then not saved.
    mutating func setHasClip(_ on: Bool, durationSec: Double?) {
        hasClip = on
        guard on else { return }
        clipStartSec = timestampSec
        let cap = durationSec.flatMap { $0 > 0 ? $0 : nil }
        clipEndSec = min(timestampSec + 30, cap ?? timestampSec + 30)
    }

    /// The time is a finite, non-negative position; and, with a clip, the start is non-negative and the end after it.
    var isValid: Bool {
        guard timeIsValid else { return false }
        guard hasClip else { return true }
        return clipIsValid
    }

    /// The pair as a clip range the editor can start from: both bounds given and a range (start >= 0, end after it); else nil.
    /// A new note opened on a zero-length transcript line starts with the clip off and keeps the quote, rather than opening
    /// with a range it could not save.
    static func usableClip(start: Double?, end: Double?) -> (start: Double, end: Double)? {
        guard let start, let end, start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
        return (start, end)
    }

    /// Whether the editor may save: the time and the clip, but only where they will be sent.
    ///
    /// With an `original` (editing), the time is checked when it moved and the clip when it will be sent as `.set`, so a stored
    /// range with end <= start that nobody touched does not block a text-only edit. Without one (creating), a clip is sent
    /// whole, so it is checked whenever it is on.
    func canSave(against original: NoteEditDraft?) -> Bool {
        guard let original else { return isValid }
        if changes(from: original).timestampSec != nil, !timeIsValid { return false }
        return !clipBlocksSave(against: original)
    }

    /// Whether the clip is going to be sent and is not a range: the one thing the clip footer warns about. An untouched stored
    /// range with end <= start is not sent, so it blocks nothing.
    func clipBlocksSave(against original: NoteEditDraft?) -> Bool {
        guard hasClip else { return false }
        guard let original else { return !clipIsValid }
        if case .set = changes(from: original).clip { return !clipIsValid }
        return false
    }

    private var timeIsValid: Bool { timestampSec.isFinite && timestampSec >= 0 }

    /// Both bounds are finite, the start is not negative and the end is after it.
    var clipIsValid: Bool {
        clipStartSec.isFinite && clipEndSec.isFinite && clipStartSec >= 0 && clipEndSec > clipStartSec
    }

    /// Takes `text` as the value at `path`, as committing the field does. Text that still reads as the current value is left alone,
    /// so a fraction the field cannot show (1:05.5 reads 1:05) is kept exactly. Text that parses replaces the value. Text that is
    /// not a time changes nothing and returns false (the field reverts).
    @discardableResult
    mutating func commit(text: String, to path: WritableKeyPath<NoteEditDraft, Double>) -> Bool {
        guard text != NoteTimeText.format(self[keyPath: path]) else { return true }
        guard let parsed = NoteTimeText.parse(text) else { return false }
        self[keyPath: path] = parsed
        return true
    }

    /// This draft with the text typed in each field taken as its value, as committing every field would, without waiting for
    /// Return. Save is judged on this, so a valid time typed into an invalid draft enables Save at once. The clip fields count only
    /// while the clip is on.
    func applying(timeText: String, clipStartText: String, clipEndText: String) -> NoteEditDraft {
        var committed = self
        committed.commit(text: timeText, to: \.timestampSec)
        if hasClip {
            committed.commit(text: clipStartText, to: \.clipStartSec)
            committed.commit(text: clipEndText, to: \.clipEndSec)
        }
        return committed
    }

    /// Web `noteEdit.noteEditChanges`: what moved since `original`; a value left alone is not sent, so an edit here
    /// cannot undo a change another device made to it.
    func changes(from original: NoteEditDraft) -> (timestampSec: Double?, clip: NoteClipEdit) {
        let time = timestampSec != original.timestampSec ? timestampSec : nil
        guard hasClip else { return (time, original.hasClip ? .cleared : .unchanged) }
        let moved = !original.hasClip || clipStartSec != original.clipStartSec || clipEndSec != original.clipEndSec
        return (time, moved ? .set(startSec: clipStartSec, endSec: clipEndSec) : .unchanged)
    }
}
