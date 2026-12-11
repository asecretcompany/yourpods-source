// YourPodsTests/EpisodeExportSheetLogicTests.swift
import XCTest
import SwiftUI
@testable import YourPods

/// The export sheet's decisions, table-driven: no SwiftUI is rendered.
final class EpisodeExportSheetLogicTests: XCTestCase {
    private let ready = EpisodeNoteRowState.ready(detail: "x")
    private let all = EpisodeNoteSection.allCases

    // MARK: - Which rows start ticked

    func test_ticked_followsTheStoredOffList() {
        let rows: [(why: String, unchecked: [String], among: [EpisodeNoteSection], expected: Set<EpisodeNoteSection>)] = [
            ("the seeded list leaves the transcript and the translations off", ["transcript", "translations"], all,
             [.myNotes, .summary, .topics, .moments, .chapters, .showNotes]),
            ("an empty list ticks everything", [], all, Set(all)),
            ("a section missing from the list starts on", ["transcript"], all, Set(all).subtracting([.transcript])),
            ("only the sections that have a row are considered", ["transcript"], [.myNotes, .transcript], [.myNotes]),
            ("EDGE: an id this build does not know is ignored", ["futureSection"], [.myNotes], [.myNotes]),
            ("EDGE: no rows, nothing ticked", ["transcript"], [], []),
        ]
        for row in rows {
            XCTAssertEqual(EpisodeExportSelection.ticked(unchecked: row.unchecked, among: row.among), row.expected, row.why)
        }
    }

    func test_updated_addsAndRemovesIds_andKeepsTheRest() {
        let rows: [(why: String, before: [String], section: EpisodeNoteSection, isTicked: Bool, after: [String])] = [
            ("unticking a ticked row records its id", [], .summary, false, ["summary"]),
            ("unticking twice records it once", ["summary"], .summary, false, ["summary"]),
            ("ticking removes the id", ["transcript", "translations"], .transcript, true, ["translations"]),
            ("ticking a row that is already on changes nothing", ["transcript"], .summary, true, ["transcript"]),
            ("EDGE: an id from a newer build survives", ["futureSection", "transcript"], .transcript, true, ["futureSection"]),
            ("the order of the other ids is kept", ["b", "transcript", "a"], .summary, false, ["b", "transcript", "a", "summary"]),
        ]
        for row in rows {
            XCTAssertEqual(EpisodeExportSelection.updated(unchecked: row.before, section: row.section, isTicked: row.isTicked),
                           row.after, row.why)
        }
    }

    // MARK: - What the note is built from, and when the buttons work

    func test_sectionsToBuild_keepsTickedReadyRowsOnly() {
        let rows: [(why: String, unchecked: [String], rows: [EpisodeNoteSection: EpisodeNoteRowState], expected: Set<EpisodeNoteSection>)] = [
            ("a ready, ticked row", [], [.myNotes: ready], [.myNotes]),
            ("a ready row the listener turned off", ["myNotes"], [.myNotes: ready], []),
            ("a loading row is left out", [], [.myNotes: ready, .summary: .loading], [.myNotes]),
            ("an unavailable row is left out", [], [.summary: .unavailable(reason: "Needs a connection")], []),
            ("a row with no content is left out", [], [.chapters: .empty], []),
            ("the seeded list builds without the transcript", ["transcript", "translations"],
             [.transcript: ready, .showNotes: ready], [.showNotes]),
        ]
        for row in rows {
            XCTAssertEqual(EpisodeExportSelection.sectionsToBuild(unchecked: row.unchecked, rows: row.rows), row.expected, row.why)
        }
    }

    func test_buttons_enableOnlyWhenSomethingTickedIsReady_andPickTheFolderAction() {
        typealias Rows = [EpisodeNoteSection: EpisodeNoteRowState]
        let table: [(why: String, unchecked: [String], rows: Rows, hasFolder: Bool, isWorking: Bool, enabled: Bool, action: EpisodeExportButtons.FolderAction)] = [
            ("nothing loaded yet", [], [:], false, false, false, .chooseThenSave),
            ("one ready, ticked row", [], [.myNotes: ready], false, false, true, .chooseThenSave),
            ("a folder is set", [], [.myNotes: ready], true, false, true, .save),
            ("every ticked row is still loading", [], [.myNotes: .loading], true, false, false, .save),
            ("one ticked row loading, another ready", [], [.myNotes: .loading, .chapters: ready], true, false, true, .save),
            ("nothing ticked", ["myNotes"], [.myNotes: ready], true, false, false, .save),
            ("only an unavailable row", [], [.summary: .unavailable(reason: "Needs a connection")], false, false, false, .chooseThenSave),
            ("an export is under way", [], [.myNotes: ready], true, true, false, .save),
        ]
        for row in table {
            let state = EpisodeExportButtons.state(unchecked: row.unchecked, rows: row.rows, hasFolder: row.hasFolder, isWorking: row.isWorking)
            XCTAssertEqual(state, EpisodeExportButtons.State(isEnabled: row.enabled, folderAction: row.action), row.why)
        }
    }

    // MARK: - Rows

    func test_visibleRows_areInNoteOrder_withoutEmptySections() {
        let rows: [EpisodeNoteSection: EpisodeNoteRowState] = [
            .transcript: .ready(detail: "Publisher transcript"),
            .myNotes: .ready(detail: "12 notes"),
            .summary: .unavailable(reason: "Needs a connection"),
            .chapters: .empty,
            .showNotes: .loading,
            .moments: .ready(detail: ""),
        ]
        let visible = EpisodeExportRow.visibleRows(rows: rows, unchecked: ["transcript", "translations"])

        XCTAssertEqual(visible.map(\.section), [.myNotes, .summary, .moments, .showNotes, .transcript])
        XCTAssertEqual(visible.map(\.phase), [.ready, .unavailable, .ready, .loading, .ready])
        XCTAssertEqual(visible.map(\.detail), ["12 notes", "Needs a connection", nil, nil, "Publisher transcript"] as [String?],
                       "a loading row has no detail yet, and an empty detail means no second line")
        XCTAssertEqual(visible.map(\.isTicked), [true, false, true, false, false], "only a ready row can be ticked, and the transcript starts off")
        XCTAssertEqual(visible.map(\.isEnabled), [true, false, true, false, true])
    }

    func test_showsTranscriptPicker_onlyForTheTranscriptRow_withMoreThanOneSource() {
        func row(_ section: EpisodeNoteSection, _ phase: EpisodeExportRow.Phase) -> EpisodeExportRow {
            EpisodeExportRow(section: section, phase: phase, detail: nil, isTicked: false)
        }
        let table: [(why: String, row: EpisodeExportRow, choices: Int, shown: Bool)] = [
            ("two sources", row(.transcript, .ready), 2, true),
            ("one source", row(.transcript, .ready), 1, false),
            ("no source", row(.transcript, .ready), 0, false),
            ("another row", row(.chapters, .ready), 2, false),
            ("stays while the row reloads after a new choice", row(.transcript, .loading), 2, true),
            ("stays after a failed load, so the other source can be picked", row(.transcript, .unavailable), 2, true),
        ]
        for entry in table {
            XCTAssertEqual(EpisodeExportRow.showsTranscriptPicker(row: entry.row, choiceCount: entry.choices), entry.shown, entry.why)
        }
    }

    // MARK: - What VoiceOver hears

    func test_newFailures_reportsOnlyRowsThatJustBecameUnavailable() {
        let offline = EpisodeNoteRowState.unavailable(reason: "Needs a connection")
        let table: [(why: String, old: [EpisodeNoteSection: EpisodeNoteRowState], new: [EpisodeNoteSection: EpisodeNoteRowState], expected: [EpisodeExportAnnouncements.Failure])] = [
            ("loading to unavailable", [.summary: .loading], [.summary: offline],
             [.init(section: .summary, reason: "Needs a connection")]),
            ("absent to unavailable", [:], [.topics: offline], [.init(section: .topics, reason: "Needs a connection")]),
            ("already unavailable for the same reason", [.summary: offline], [.summary: offline], []),
            ("unavailable for a new reason", [.summary: offline], [.summary: .unavailable(reason: "Try again later")],
             [.init(section: .summary, reason: "Try again later")]),
            ("loading to ready", [.summary: .loading], [.summary: ready], []),
            ("note order", [:], [.moments: offline, .summary: offline],
             [.init(section: .summary, reason: "Needs a connection"), .init(section: .moments, reason: "Needs a connection")]),
        ]
        for entry in table {
            XCTAssertEqual(EpisodeExportAnnouncements.newFailures(old: entry.old, new: entry.new), entry.expected, entry.why)
        }
    }

    func test_failureText_joinsNameAndReasonWithTheListSeparator() {
        XCTAssertEqual(EpisodeExportAnnouncements.failureText(title: "Summary", reason: "Needs a connection"),
                       "Summary\(EpisodeAccessibility.listSeparator)Needs a connection")
    }

    func test_savedLocation_readsThePathFromTheWrittenFile() {
        let table: [(why: String, folder: String, file: String, expected: String)] = [
            ("a vault", "Vault", "/x/Vault/YourPods/Hard Fork/The AI Election.md", "Vault \u{203A} YourPods \u{203A} Hard Fork"),
            ("a second copy", "Vault", "/x/Vault/YourPods/Hard Fork/The AI Election 2.md", "Vault \u{203A} YourPods \u{203A} Hard Fork"),
            ("EDGE: no folder name leaves out the first part", "", "/x/Vault/YourPods/Hard Fork/a.md", "YourPods \u{203A} Hard Fork"),
        ]
        for entry in table {
            XCTAssertEqual(EpisodeExportAnnouncements.savedLocation(folderName: entry.folder, writtenFile: URL(fileURLWithPath: entry.file)),
                           entry.expected, entry.why)
        }
    }

    func test_highPriority_marksTheAnnouncementSoTheSheetClosingDoesNotCutItOff() {
        let message = EpisodeExportAnnouncements.highPriority("Saved")
        XCTAssertEqual(String(message.characters), "Saved")
        XCTAssertEqual(message.accessibilitySpeechAnnouncementPriority, .high)
    }

    // MARK: - Folder picking, and the episode going away

    func test_folderPick_cancellingIsNotAFailure() {
        let table: [(why: String, error: Error, isFailure: Bool)] = [
            ("the user cancelled", CocoaError(.userCancelled), false),
            ("a cancel that arrived as an NSError", NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError), false),
            ("no permission", CocoaError(.fileReadNoPermission), true),
            ("an error from another domain", URLError(.cancelled), true),
        ]
        for entry in table {
            XCTAssertEqual(EpisodeExportFolderPick.isFailure(entry.error), entry.isFailure, entry.why)
        }
    }

    func test_isGone_isOnlyTrueForAStoredEpisodeThatLostItsRow() {
        let table: [(why: String, stored: Bool, deleted: Bool, context: Bool, gone: Bool)] = [
            ("stored and alive", true, false, true, false),
            ("stored, deleted but not saved yet", true, true, true, true),
            ("stored, delete saved: no context left", true, false, false, true),
            ("EDGE: transient, never stored, no context", false, false, false, false),
            ("EDGE: transient and flagged deleted", false, true, false, false),
        ]
        for entry in table {
            XCTAssertEqual(EpisodeExportLiveness.isGone(wasStored: entry.stored, isDeleted: entry.deleted, hasContext: entry.context),
                           entry.gone, entry.why)
        }
    }

    // MARK: - Words

    func test_rowTitle_namesEachSection() {
        let table: [(EpisodeNoteSection, String)] = [
            (.myNotes, "My notes"), (.summary, "Summary"), (.topics, "Topics"), (.moments, "Moments"),
            (.chapters, "Chapters"), (.showNotes, "Show notes"), (.transcript, "Transcript"), (.translations, "Translations"),
        ]
        for (section, expected) in table {
            XCTAssertEqual(EpisodeExportCopy.rowTitle(for: section), expected, "\(section)")
        }
    }

    func test_copy_matchesTheSpecWords() {
        XCTAssertEqual(EpisodeExportCopy.sheetTitle, "Export Episode")
        XCTAssertEqual(EpisodeExportCopy.shareMenuTitle, "Export as Markdown…")
        XCTAssertEqual(EpisodeExportCopy.macMenuTitle, "Export as Markdown…")
        XCTAssertEqual(EpisodeExportCopy.exportButton, "Export…")
        XCTAssertEqual(EpisodeExportCopy.saveToFolderButton, "Save to Folder")
        XCTAssertEqual(EpisodeExportCopy.chooseFolderButton, "Choose Folder…")
        XCTAssertEqual(EpisodeExportCopy.errorTitle, "Couldn’t Save")
        XCTAssertTrue(EpisodeExportCopy.folderAlertMessage.hasPrefix("YourPods can"), "the folder alert's sentence")
        XCTAssertTrue(EpisodeExportCopy.folderAlertMessage.hasSuffix("Choose it again, or use Export… instead."))
        XCTAssertEqual(EpisodeExportCopy.saved(location: "Vault \u{203A} YourPods \u{203A} Hard Fork"),
                       "Saved to Vault \u{203A} YourPods \u{203A} Hard Fork")
    }

    func test_sourceName_usesTheTranscriptReadersOwnWords() {
        let devices: [(SyncChoiceDevice, String)] = [
            (.mac, "Generated on This Mac"), (.iPhone, "Generated on This iPhone"), (.iPad, "Generated on This iPad"),
        ]
        for (device, generated) in devices {
            let table: [(EpisodeNoteTranscriptSource, String)] = [
                (.publisher, "From Podcast"), (.device, generated), (.ultra, "YourPods Ultra"),
            ]
            for (source, expected) in table {
                XCTAssertEqual(EpisodeExportCopy.sourceName(source, device: device), expected, "\(source) on \(device)")
            }
        }
        XCTAssertEqual(EpisodeExportCopy.transcriptPickerLabel, "Transcript Source")
    }

    /// The rows' detail lines. The gatherer localizes nothing, so these words reach the rows only through this copy.
    func test_rowCopy_wordsTheDetailLines() {
        let copy = EpisodeExportCopy.rowCopy()
        XCTAssertEqual(copy.needsConnection, "Needs a connection")
        XCTAssertFalse(copy.couldNotLoad.isEmpty)
        XCTAssertNotEqual(copy.couldNotLoad, copy.needsConnection)
        XCTAssertEqual(copy.notes(12), "12 notes")
        XCTAssertEqual(copy.notes(1), "1 note", "the catalog's plural form")
        XCTAssertEqual(copy.summary(5), "Summary and 5 key points")
        XCTAssertEqual(copy.summary(0), "", "a summary with no key points has nothing to add to its name")
        XCTAssertEqual(copy.topics(6), "6 topics")
        XCTAssertEqual(copy.moments(14), "14 moments")
        XCTAssertEqual(copy.chapters(8), "8 chapters")
        XCTAssertEqual(copy.showNotes, "", "show notes would only repeat the row's name")
        XCTAssertEqual(copy.transcript(.publisher), "Publisher transcript")
        XCTAssertEqual(copy.transcript(.ultra), "Transcript (YourPods Ultra)")
        XCTAssertEqual(copy.ultraTranscriptOnly, "Ultra transcripts can't be exported.", "the reader's own sentence, key transcript.export.ultraUnavailable")
        XCTAssertEqual(copy.translations(["Deutsch", "Français"]), "Translations: Deutsch, Français")
        XCTAssertEqual(copy.translations(["German"]), "Translations: German")
        #if os(macOS)
        XCTAssertEqual(copy.transcript(.device), "Transcript (transcribed on this Mac)")
        #else
        XCTAssertEqual(copy.transcript(.device), "Transcript (transcribed on this device)")
        #endif
    }
}
