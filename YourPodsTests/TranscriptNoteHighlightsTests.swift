import SwiftUI
import XCTest
@testable import YourPods

/// W6a: a note that quotes part of the transcript highlights those lines in the reader. The overlap rule, the colours and the
/// excerpt are pure and tested directly; the reader's wiring (what runs in `body`, what runs in `.task(id:)`) is held by source
/// scans, because the sheet cannot be rendered in a unit test.
@MainActor
final class TranscriptNoteHighlightsTests: XCTestCase {
    // MARK: - Fixtures

    private static let cues = [
        TranscriptItem(text: "c0", start: 0, duration: 5),
        TranscriptItem(text: "c1", start: 5, duration: 5),
        TranscriptItem(text: "c2", start: 10, duration: 5),
    ]

    private static func note(_ id: String, _ start: Double, _ end: Double, color: String? = nil) -> TranscriptNoteHighlight {
        TranscriptNoteHighlight(annotationId: id, colorName: color, noteText: "text \(id)", startSec: start, endSec: end)
    }

    // MARK: - The overlap rule

    func test_map_followsTheWebsOverlapRule_table() {
        let a = Self.note("A", 4, 6), b = Self.note("B", 10, 10), c = Self.note("C", 15, 20), d = Self.note("D", 2, 12)
        let rows: [(name: String, notes: [TranscriptNoteHighlight], expected: [String?])] = [
            ("A 4-6 straddles c0 and c1", [a], ["A", "A", nil]),
            ("EDGE: B 10-10 is empty, so it matches nothing", [b], [nil, nil, nil]),
            ("EDGE: C 15-20 starts where c2 ends", [c], [nil, nil, nil]),
            ("A then D: the first note in order wins where both overlap", [a, d], ["A", "A", "D"]),
            ("D then A: D wins everywhere", [d, a], ["D", "D", "D"]),
            ("no notes", [], [nil, nil, nil]),
        ]
        for row in rows {
            let map = TranscriptNoteHighlights.map(items: Self.cues, notes: row.notes)
            let got = Self.cues.map { map[$0.id]?.annotationId }
            XCTAssertEqual(got, row.expected, row.name)
        }
        XCTAssertTrue(TranscriptNoteHighlights.map(items: [], notes: [a]).isEmpty, "no cues, no highlights")
    }

    // MARK: - Colour and excerpt

    func test_tint_defaultsToPurple() {
        XCTAssertEqual(TranscriptNoteHighlights.tint(for: nil), .purple)
        XCTAssertEqual(TranscriptNoteHighlights.tint(for: "teal"), .purple)
        XCTAssertEqual(TranscriptNoteHighlights.tint(for: "red"), .red)
        XCTAssertEqual(TranscriptNoteHighlights.tint(for: "blue"), .blue)
        XCTAssertEqual(TranscriptNoteHighlights.tint(for: "green"), .green)
        XCTAssertEqual(TranscriptNoteHighlights.tint(for: "purple"), .purple)
        XCTAssertEqual(TranscriptNoteHighlights.tint(for: "yellow"), .yellow)
    }

    func test_excerpt_isTheFirst30Characters() {
        let long = String(repeating: "abcde", count: 8)
        XCTAssertEqual(TranscriptNoteHighlights.excerpt(long), String(long.prefix(30)))
        XCTAssertEqual(TranscriptNoteHighlights.excerpt(long).count, 30, "no ellipsis added")
        XCTAssertEqual(TranscriptNoteHighlights.excerpt("short"), "short")
        XCTAssertEqual(TranscriptNoteHighlights.excerpt(""), "")
        let emoji = String(repeating: "👩‍👩‍👧", count: 31)
        XCTAssertEqual(TranscriptNoteHighlights.excerpt(emoji).count, 30, "EDGE: counts characters, not scalars")
    }

    // MARK: - The editor opened from a highlight

    func test_editing_passesTheNotesListArguments() throws {
        let annotation = Annotation(episodeUrl: "https://f.example/a.mp3", podcastUrl: "https://f.example/feed",
                                    episodeGuid: "g1", timestampSec: 42, noteText: "n", chapterTitle: "Ch", chapterStartSec: 30,
                                    transcriptText: "quoted", transcriptStartSec: 40, transcriptEndSec: 44,
                                    podcastTitle: "P", episodeTitle: "E", artUrl: "https://f.example/art.png",
                                    durationSec: 600, transcriptUrl: "https://f.example/t.vtt")
        let sheet = AddEditNoteSheet.editing(annotation)
        XCTAssertTrue(sheet.existingAnnotation === annotation)
        XCTAssertEqual(sheet.episodeUrl, "https://f.example/a.mp3")
        XCTAssertEqual(sheet.podcastUrl, "https://f.example/feed")
        XCTAssertEqual(sheet.episodeGuid, "g1")
        XCTAssertEqual(sheet.timestampSec, 42)
        XCTAssertEqual(sheet.podcastTitle, "P")
        XCTAssertEqual(sheet.episodeTitle, "E")
        XCTAssertEqual(sheet.artUrl, "https://f.example/art.png")
        XCTAssertEqual(sheet.durationSec, 600)
        XCTAssertEqual(sheet.transcriptUrl, "https://f.example/t.vtt")
        XCTAssertEqual(sheet.chapterTitle, "Ch")
        XCTAssertEqual(sheet.chapterStartSec, 30)
        XCTAssertEqual(sheet.transcriptText, "quoted")
        XCTAssertEqual(sheet.transcriptStartSec, 40)
        XCTAssertEqual(sheet.transcriptEndSec, 44)
    }

    // MARK: - The reader's wiring

    private static let sheetPath = "YourPods/YourPods/Views/Components/TranscriptListSheet.swift"

    func test_theHighlightMap_isNeverBuiltInBody() throws {
        var body = try Self.body(of: "var body: some View", in: Self.sheetPath)
        XCTAssertFalse(body.contains("TranscriptNoteHighlights.map("), "the sheet re-renders twice a second: the map is rebuilt on change only")
        // The keyed task is a modifier in body, but its closure runs on a key change. Everything else in body is per render.
        let task = try XCTUnwrap(body.range(of: ".task(id: TranscriptNotesKey("))
        let closure = try XCTUnwrap(Self.balanced(in: body, from: task.upperBound, open: "{", close: "}"))
        let closureRange = try XCTUnwrap(body.range(of: closure))
        body.removeSubrange(closureRange)
        XCTAssertFalse(body.contains("transcriptHighlights("), "the note read is only in the keyed task")
        XCTAssertFalse(body.contains("annotation(id:"), "and no note is fetched while rendering")
        // The row and the note button run per row on every tick too. A note is looked up in `openNote`, from an action, only.
        for declaration in ["private func transcriptRow(", "private func noteButton("] {
            let function = try Self.body(of: declaration, in: Self.sheetPath)
            for forbidden in ["annotation(id:", "transcriptHighlights(", "TranscriptNoteHighlights.map(", "annotationService"] {
                XCTAssertFalse(function.contains(forbidden), "\(declaration) never reads notes: found \(forbidden)")
            }
        }
        let source = try Self.read(Self.sheetPath)
        XCTAssertEqual(source.components(separatedBy: "TranscriptNoteHighlights.map(").count - 1, 1,
                       "one recompute function builds the map")
    }

    func test_theNotesAreLoadedInAKeyedTask() throws {
        let source = try Self.read(Self.sheetPath)
        let task = try XCTUnwrap(source.range(of: ".task(id: TranscriptNotesKey("), "the notes load in a keyed task")
        let loaded = try XCTUnwrap(source.range(of: "transcriptHighlights(episodeUrl:"))
        let block = try XCTUnwrap(Self.balanced(in: source, from: task.upperBound, open: "{", close: "}"))
        XCTAssertTrue(block.contains("transcriptHighlights(episodeUrl:"), "the read is inside the task closure")
        XCTAssertEqual(source.components(separatedBy: "transcriptHighlights(episodeUrl:").count - 1, 1, "read once")
        XCTAssertGreaterThan(loaded.lowerBound, task.lowerBound)
        XCTAssertTrue(source.contains("revision: notesRevision"), "a note edit re-keys the task")
        let key = try Self.body(of: "private struct TranscriptNotesKey", in: Self.sheetPath)
        XCTAssertTrue(key.contains("Hashable"), "the key is Hashable")
        XCTAssertTrue(source.contains(".onChange(of: access.contentRevision) { _, _ in recomputeNoteHighlights() }"),
                      "a loaded transcript recomputes too")
    }

    func test_theReaderOpensTheEditor_andRefreshesAfterBothSheets() throws {
        let source = try Self.read(Self.sheetPath)
        XCTAssertTrue(source.contains("AddEditNoteSheet.editing("))
        XCTAssertTrue(source.contains(".sheet(item: $editingNote, onDismiss: { notesRevision &+= 1 })"))
        XCTAssertTrue(source.contains(".sheet(item: $noteTranscriptItem, onDismiss: { notesRevision &+= 1 })"))
        let editor = try XCTUnwrap(Self.sheetBody(marker: ".sheet(item: $editingNote, onDismiss: { notesRevision &+= 1 })", in: source))
        for environment in [".environment(podcastManager)", ".environment(playerManager)", ".environment(downloadManager)",
                            ".environment(settings)", ".environment(navigationState)"] {
            XCTAssertTrue(editor.contains(environment), "the editor sheet injects \(environment)")
        }
        let note = try Self.body(of: "private func noteButton(", in: Self.sheetPath)
        XCTAssertTrue(note.contains("openNote(highlight)"), "the note button opens the note")
        let open = try Self.body(of: "private func openNote(", in: Self.sheetPath)
        XCTAssertTrue(open.contains("annotation(id:"), "and looks the live note up when tapped")
        XCTAssertTrue(open.contains("editingNote = note"))
        XCTAssertTrue(open.contains("Self.logger.debug("), "a vanished note logs")
        XCTAssertTrue(note.contains("a11y.transcript.note"))
        XCTAssertTrue(note.contains("a11y.transcript.note.hint"))
    }

    /// Replaces `test_anEpisodeChange_closesTheNoteEditor`, which pinned an unconditional clear. The editor edits a note by id and
    /// needs no episode, so the reader's episode changing must not close it unless a reader fixed to one episode moves to another.
    func test_noteEditorSurvivesEpisodeChange_table() {
        func request(_ audioURL: String) -> TranscriptPresentationRequest {
            TranscriptPresentationRequest(TranscriptEpisodeDescriptor(
                id: TranscriptEpisodeID(feedURL: "https://f.example/feed", guid: audioURL), episodeTitle: "E", podcastTitle: "P",
                feedLanguage: nil, audioURL: audioURL, transcriptURL: nil, transcriptType: nil, durationSeconds: nil,
                publishedAt: nil, artworkURL: nil))
        }
        let note = "https://f.example/a.mp3"
        let rows: [(name: String, newRequest: TranscriptPresentationRequest?, follows: Bool, survives: Bool)] = [
            ("a player's reader auto-advances to another episode: the editor stays", request("https://f.example/b.mp3"), true, true),
            ("a player's reader loses its episode: the editor stays", nil, true, true),
            ("the episode page moves to another episode: the editor closes", request("https://f.example/b.mp3"), false, false),
            ("the episode page re-publishes the note's own episode: the editor stays", request(note), false, true),
            ("EDGE: the episode page has no episode for a moment: not a move, the editor stays", nil, false, true),
        ]
        for row in rows {
            XCTAssertEqual(TranscriptListSheet.noteEditorSurvivesEpisodeChange(
                noteEpisodeURL: note, newRequest: row.newRequest, readerFollowsPlayback: row.follows), row.survives, row.name)
        }
    }

    func test_theEpisodeChangeHandler_asksBeforeClosingTheEditor() throws {
        let source = try Self.read(Self.sheetPath)
        let marker = try XCTUnwrap(source.range(of: ".onChange(of: episodePresentationRequest) { _, newRequest in"))
        let handler = try XCTUnwrap(Self.balanced(in: source, from: marker.lowerBound, open: "{", close: "}"))
        let ask = try XCTUnwrap(handler.range(of: "noteEditorSurvivesEpisodeChange("), "the editor closes only when the rule says so")
        let clear = try XCTUnwrap(handler.range(of: "editingNote = nil"), "and then it is cleared")
        XCTAssertLessThan(ask.lowerBound, clear.lowerBound)
        XCTAssertTrue(handler.contains("readerFollowsPlayback: readerFollowsPlayback"))
        let early = try XCTUnwrap(handler.range(of: "guard noteTranscriptItem?.request != newRequest"))
        XCTAssertLessThan(clear.lowerBound, early.lowerBound, "the add-note guard does not apply to the editor")
        XCTAssertTrue(handler.contains("noteTranscriptItem = nil"), "beside the existing clears")
    }

    /// Add Note opened an empty box the first time on the Mac (2026-12-08): the sheet's content read a second `@State` that `body`
    /// never reads, so its first presentation saw the value from before the menu action set it. The line and its episode request
    /// travel together in the sheet's item.
    func test_theAddNoteSheet_readsItsRequestFromTheItem_notFromASecondState() throws {
        let source = try Self.read(Self.sheetPath)
        XCTAssertFalse(source.contains("notePresentationRequest"), "no second state beside the sheet's item")
        let target = try Self.body(of: "struct TranscriptNoteTarget", in: Self.sheetPath)
        XCTAssertTrue(target.contains("Identifiable"))
        XCTAssertTrue(target.contains("let item: TranscriptItem"))
        XCTAssertTrue(target.contains("let request: TranscriptPresentationRequest"))
        let row = try Self.body(of: "private func transcriptRow(", in: Self.sheetPath)
        XCTAssertTrue(row.contains("noteTranscriptItem = TranscriptNoteTarget(item: item, request: request)"), "one write opens it")
        let sheet = try XCTUnwrap(Self.sheetBody(marker: ".sheet(item: $noteTranscriptItem, onDismiss: { notesRevision &+= 1 })", in: source))
        XCTAssertTrue(sheet.contains("target.request == episodePresentationRequest"), "still refuses another episode's line")
    }

    /// The editor's host is the sheet's own chain, beside the Add Note sheet, not the transcript branch: a failed reload or an
    /// episode change empties that branch, and its host would take the open editor down with `editingNote` still set.
    func test_theEditorSheet_isHostedBesideAddNote_notInTheTranscriptBranch() throws {
        let source = try Self.read(Self.sheetPath)
        XCTAssertEqual(source.components(separatedBy: ".sheet(item: $editingNote").count - 1, 1, "one editor host")
        let editor = try XCTUnwrap(source.range(of: ".sheet(item: $editingNote"))
        let add = try XCTUnwrap(source.range(of: ".sheet(item: $noteTranscriptItem"))
        let between = source[min(editor.upperBound, add.lowerBound)..<max(editor.lowerBound, add.lowerBound)]
        XCTAssertLessThan(between.count, 1200, "beside the Add Note sheet")
        let unlockHost = try XCTUnwrap(source.range(of: ".background(unlockSheetHost)"))
        XCTAssertGreaterThan(editor.lowerBound, unlockHost.lowerBound,
                             "on the sheet's top-level chain after the NavigationStack, so not inside the transcript branch")
    }

    func test_theNoteButtonInset_isDerivedFromTheRowsConstants() throws {
        let source = try Self.read(Self.sheetPath)
        XCTAssertFalse(source.contains(".padding(.leading, 68)"), "no hand-copied 68")
        XCTAssertTrue(source.contains("noteLeadingInset: CGFloat = rowInset + timestampColumnWidth + timestampGap"))
        let row = try Self.body(of: "private func transcriptRow(", in: Self.sheetPath)
        for constant in ["Self.timestampColumnWidth", "Self.timestampGap", "Self.rowInset"] {
            XCTAssertTrue(row.contains(constant), "the row lays out with \(constant)")
        }
    }

    func test_theLineRow_keepsItsModifiers_andReadsAsHavingANote() throws {
        let row = try Self.body(of: "private func transcriptRow(", in: Self.sheetPath)
        let lines = row.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let valueLines = lines.filter { $0.hasPrefix(".accessibilityValue(") }
        XCTAssertEqual(valueLines.count, 1, "one value on the line Button")
        let value = try XCTUnwrap(valueLines.first)
        XCTAssertTrue(value.contains("highlight != nil ? \"a11y.transcript.cue.hasNote\" : \"\""), "a bare-literal ternary: \(value)")
        XCTAssertFalse(value.contains("String(localized") || value.contains("Text("))
        XCTAssertTrue(row.contains("\"Edit Note\""), "the context menu offers Edit Note on a highlighted line")
        // Selectable text (2026-12-06): the line stays a Button, so a tap still jumps; copying lives in its menu.
        XCTAssertFalse(row.contains(".textSelection"), "selectable text inside the line Button would cost it tap-to-jump")
        XCTAssertTrue(row.contains("\"transcript.copyLine\""), "the line's menu offers Copy Line")
        // Placement (R-14): the row is a VStack of the line Button and, after it, the note Button. Every modifier sits on the line
        // Button, so it comes after the Button opens, before the note Button, and nothing follows the VStack.
        let open = try XCTUnwrap(row.range(of: "VStack(alignment: .leading, spacing: 0) {"), "the row is a VStack holding both buttons")
        let stack = try XCTUnwrap(Self.balanced(in: row, from: open.lowerBound, open: "{", close: "}"))
        let stackRange = try XCTUnwrap(row.range(of: stack))
        let tail = row[stackRange.upperBound...]
        for modifier in [".buttonStyle", ".contextMenu", ".accessibility"] {
            XCTAssertFalse(tail.contains(modifier), "\(modifier) is not on the VStack")
        }
        let lineButton = try XCTUnwrap(stack.range(of: "Button {"), "the line Button opens the stack")
        let sibling = try XCTUnwrap(stack.range(of: "noteButton("), "the note Button is in the stack")
        XCTAssertTrue(stack[stack.startIndex..<lineButton.lowerBound].allSatisfy { $0 == "{" || $0.isWhitespace },
                      "nothing but the line Button leads the stack")
        let between = stack[lineButton.upperBound..<sibling.lowerBound]
        for modifier in [".buttonStyle(.plain)", ".contextMenu", ".accessibilityLabel(Self.cueAccessibilityLabel(",
                         ".accessibilityHint(", ".accessibilityAddTraits(isCurrent", ".accessibilityValue("] {
            XCTAssertTrue(between.contains(modifier), "\(modifier) is on the line Button, before the note Button")
        }
        XCTAssertFalse(stack[sibling.upperBound...].contains(".accessibilityValue("), "and none follow the note Button")
        // The context menu has its own `if let highlight`, so look after the line Button's last modifier, right before the sibling.
        let lastModifier = try XCTUnwrap(between.range(of: ".accessibilityValue(", options: .backwards))
        let gate = try XCTUnwrap(between[lastModifier.upperBound...].range(of: "if let highlight {"),
                                 "the note Button is shown only for a highlighted line, after the line Button's modifiers")
        XCTAssertTrue(between[gate.upperBound...].allSatisfy { $0.isWhitespace }, "and the gate holds nothing but the note Button")
        let source = try Self.read(Self.sheetPath)
        XCTAssertTrue(source.contains(".id(item.id)"), ".id stays on the outer view")
    }

    // MARK: - Source reading

    private static func read(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private static func body(of declaration: String, in path: String) throws -> String {
        let source = try read(path)
        let start = try XCTUnwrap(source.range(of: declaration), "\(declaration) in \(path)")
        return try XCTUnwrap(balanced(in: source, from: start.lowerBound, open: "{", close: "}", includeFrom: start.lowerBound),
                             "\(declaration) has a body")
    }

    private static func sheetBody(marker: String, in source: String) -> String? {
        guard let start = source.range(of: marker) else { return nil }
        return balanced(in: source, from: start.upperBound, open: "{", close: "}")
    }

    /// The text from the first `open` at or after `from` to its matching `close`.
    private static func balanced(in source: String, from: String.Index, open: Character, close: Character,
                                 includeFrom: String.Index? = nil) -> String? {
        var depth = 0
        var index = from
        var first: String.Index?
        // Skips a `(…)` argument list or a `{` that belongs to an earlier closure only by scanning for the next `open`.
        while index < source.endIndex {
            let ch = source[index]
            if ch == open { depth += 1; if first == nil { first = index } }
            if ch == close, first != nil {
                depth -= 1
                if depth == 0 { return String(source[(includeFrom ?? first!)...index]) }
            }
            index = source.index(after: index)
        }
        return nil
    }
}
