// YourPods/YourPods/Views/EpisodeExport/EpisodeExportSheetLogic.swift
import Foundation
import SwiftUI

// MARK: - Which sections the note is built from

/// The export sheet's decisions about sections. Pure, so the rules are table-tested
/// instead of driven through SwiftUI.
///
/// The listener's choice is kept as the ids of the sections that are OFF
/// (`SettingsManager.episodeExportUncheckedSections`, seeded with `transcript` and `translations`). A
/// section that is not in that list is on, so a section added by a later build starts on.
enum EpisodeExportSelection {
    /// The sections in `sections` that are ticked: those whose id is not in `unchecked`.
    static func ticked(unchecked: [String], among sections: [EpisodeNoteSection]) -> Set<EpisodeNoteSection> {
        let off = Set(unchecked)
        return Set(sections.filter { !off.contains($0.rawValue) })
    }

    /// `unchecked` after the listener turns `section` on or off. Every other id stays, in order, including
    /// ids this build does not know, which a newer build wrote.
    static func updated(unchecked: [String], section: EpisodeNoteSection, isTicked: Bool) -> [String] {
        var list = unchecked
        if isTicked {
            list.removeAll { $0 == section.rawValue }
        } else if !list.contains(section.rawValue) {
            list.append(section.rawValue)
        }
        return list
    }

    /// The sections the note is built from: ticked rows that are ready. A ticked row that is still
    /// loading, cannot load or has no content adds nothing.
    static func sectionsToBuild(unchecked: [String],
                                rows: [EpisodeNoteSection: EpisodeNoteRowState]) -> Set<EpisodeNoteSection> {
        let ready = EpisodeNoteSection.allCases.filter {
            if case .ready? = rows[$0] { return true }
            return false
        }
        return ticked(unchecked: unchecked, among: ready)
    }
}

// MARK: - The two buttons

/// What Export… and Save to Folder offer (Buttons).
enum EpisodeExportButtons {
    enum FolderAction: Equatable {
        /// A folder is set: save into it.
        case save
        /// No folder yet: pick one, then save.
        case chooseThenSave
    }

    struct State: Equatable {
        /// Both buttons share one rule: something ticked is ready, and no export is under way.
        let isEnabled: Bool
        let folderAction: FolderAction
    }

    static func state(unchecked: [String], rows: [EpisodeNoteSection: EpisodeNoteRowState],
                      hasFolder: Bool, isWorking: Bool) -> State {
        let buildable = !EpisodeExportSelection.sectionsToBuild(unchecked: unchecked, rows: rows).isEmpty
        return State(isEnabled: buildable && !isWorking, folderAction: hasFolder ? .save : .chooseThenSave)
    }
}

// MARK: - Rows

/// One row of the sheet. The gatherer already worded its detail line ("12 notes", "Needs a
/// connection"); this decides which rows exist, in what order, and how each one is drawn.
struct EpisodeExportRow: Equatable, Identifiable {
    enum Phase: Equatable {
        /// Still loading: a progress indicator and no switch.
        case loading
        /// Has content: a switch.
        case ready
        /// Cannot load: a disabled switch and the reason as its detail.
        case unavailable
    }

    let section: EpisodeNoteSection
    let phase: Phase
    /// The line under the row's name. Nil while it loads.
    let detail: String?
    let isTicked: Bool

    var id: EpisodeNoteSection { section }
    var isEnabled: Bool { phase == .ready }

    /// The rows to draw, in note order. A section with no content, or none reported yet, gets no row.
    static func visibleRows(rows: [EpisodeNoteSection: EpisodeNoteRowState], unchecked: [String]) -> [EpisodeExportRow] {
        let off = Set(unchecked)
        return EpisodeNoteSection.allCases.compactMap { section in
            guard let state = rows[section] else { return nil }
            switch state {
            case .empty:
                return nil
            case .loading:
                return EpisodeExportRow(section: section, phase: .loading, detail: nil, isTicked: false)
            case .ready(let detail):
                // A row whose detail would only repeat its name has an empty one: no second line.
                return EpisodeExportRow(section: section, phase: .ready, detail: detail.isEmpty ? nil : detail,
                                        isTicked: !off.contains(section.rawValue))
            case .unavailable(let reason):
                return EpisodeExportRow(section: section, phase: .unavailable, detail: reason, isTicked: false)
            }
        }
    }

    /// Whether the transcript source picker sits under `row`: more than one source exists. It stays while the
    /// row reloads after a new choice, so the listener can switch back, and it stays when the chosen source failed
    /// to load (the row is then `.unavailable` and dimmed), because the picker is how the listener tries the other one.
    static func showsTranscriptPicker(row: EpisodeExportRow, choiceCount: Int) -> Bool {
        row.section == .transcript && choiceCount > 1
    }
}

// MARK: - What VoiceOver is told

enum EpisodeExportAnnouncements {
    struct Failure: Equatable {
        let section: EpisodeNoteSection
        let reason: String
    }

    /// The rows that became unavailable between two snapshots, in note order. A row that was already
    /// unavailable for the same reason is not announced again.
    static func newFailures(old: [EpisodeNoteSection: EpisodeNoteRowState],
                            new: [EpisodeNoteSection: EpisodeNoteRowState]) -> [Failure] {
        EpisodeNoteSection.allCases.compactMap { section in
            guard case .unavailable(let reason)? = new[section] else { return nil }
            if case .unavailable(let before)? = old[section], before == reason { return nil }
            return Failure(section: section, reason: reason)
        }
    }

    /// "Summary, Needs a connection": the row's name and why it cannot be exported.
    static func failureText(title: String, reason: String) -> String {
        [title, reason].joined(separator: EpisodeAccessibility.listSeparator)
    }

    /// "Vault › YourPods › Hard Fork": where a saved note went, read from the file the writer returned so
    /// the words cannot drift from the real path.
    static func savedLocation(folderName: String, writtenFile: URL) -> String {
        let podcastFolder = writtenFile.deletingLastPathComponent()
        let appFolder = podcastFolder.deletingLastPathComponent()
        return [folderName, appFolder.lastPathComponent, podcastFolder.lastPathComponent]
            .filter { !$0.isEmpty }
            .joined(separator: " \u{203A} ")
    }

    /// An announcement that is not cut off by a screen change. The sheet closes right after a save, and
    /// the close would otherwise interrupt the message.
    static func highPriority(_ text: String) -> AttributedString {
        var message = AttributedString(text)
        message.accessibilitySpeechAnnouncementPriority = .high
        return message
    }
}

// MARK: - Folder picking and the episode going away

enum EpisodeExportFolderPick {
    /// Whether a folder picker's error deserves the unreachable-folder alert. Cancelling the picker is not
    /// a failure.
    static func isFailure(_ error: Error) -> Bool {
        (error as? CocoaError)?.code != .userCancelled
    }
}

enum EpisodeExportLiveness {
    /// Whether the exported episode was deleted while the sheet was open. Only a stored episode can be
    /// deleted: a transient one (a snapshot, or a queue item with no row) never had a context to lose.
    /// Once a delete is saved the model reports `isDeleted == false` and no context, which is why
    /// provenance is captured when the sheet opens.
    static func isGone(wasStored: Bool, isDeleted: Bool, hasContext: Bool) -> Bool {
        wasStored && (isDeleted || !hasContext)
    }
}

// MARK: - Words

/// The sheet's own words, as `String(localized:)` calls so the accessibility guard and the catalog guard can see them.
/// The keys are the sheet's own; the English is the `defaultValue`.
enum EpisodeExportCopy {
    /// "Export as Markdown…" in the Share menu of the episode page and of the mini player.
    static var shareMenuTitle: String {
        String(localized: "export.menu.exportMarkdown", defaultValue: "Export as Markdown…",
               comment: "Menu item in an episode's Share menu and in the player's Share… submenu: saves the episode as one Markdown note. The ellipsis means a sheet follows.")
    }

    /// The same words in the Mac Episode menu, under a key of its own so a menu can be reworded alone.
    static var macMenuTitle: String {
        String(localized: "export.mac.menuItem", defaultValue: "Export as Markdown…",
               comment: "Command in the Mac Episode menu: saves the focused episode as one Markdown note after a sheet asks what to include. No key equivalent.")
    }

    static var sheetTitle: String {
        String(localized: "export.sheet.title", defaultValue: "Export Episode",
               comment: "Title of the sheet where the listener ticks which parts of one episode go into an exported Markdown note.")
    }

    static var exportButton: String {
        String(localized: "export.sheet.export", defaultValue: "Export…",
               comment: "Button that hands the note to the share sheet (iPhone, iPad) or a save panel (Mac). The ellipsis means more input follows.")
    }

    static var saveToFolderButton: String {
        String(localized: "export.sheet.saveToFolder", defaultValue: "Save to Folder",
               comment: "Button that saves the note into the export folder the listener chose earlier.")
    }

    static var chooseFolderButton: String {
        String(localized: "export.folder.choose", defaultValue: "Choose Folder…",
               comment: "Button that opens a folder picker so the listener can choose where exported notes are saved, for example an Obsidian vault.")
    }

    /// Title of the alert shown when saving into the export folder failed. It also heads the inline line when Export… could
    /// not make its file.
    static var errorTitle: String {
        String(localized: "export.error.title", defaultValue: "Couldn’t Save",
               comment: "Title of the alert shown when an exported note could not be saved.")
    }

    static var folderAlertMessage: String {
        String(localized: "export.error.folderUnreachable",
               defaultValue: "YourPods can’t reach your export folder. Choose it again, or use Export… instead.",
               comment: "Message of the alert shown when the chosen export folder cannot be reached. The alert's buttons are Choose Folder…, Export… and Cancel.")
    }

    /// Shown when the episode has nothing to export.
    static var nothingToExport: String {
        String(localized: "export.sheet.empty", defaultValue: "Nothing in this episode can be exported yet.",
               comment: "Shown in the export sheet when the episode has no notes, chapters, show notes or transcript to put in the note.")
    }

    /// "Saved to Vault › YourPods › Hard Fork". The argument is the folder path as the listener sees it.
    static func saved(location: String) -> String {
        String(localized: "export.saved", defaultValue: "Saved to \(location)",
               comment: "Spoken and shown when a note was saved into the export folder. The argument is a path such as 'Vault › YourPods › Hard Fork'.")
    }

    /// The picker's names for the transcript sources: the transcript reader's own words, so the two pickers agree.
    /// `device` names where a generated transcript was made; the sheet passes `SyncChoiceDevice.current`.
    static func sourceName(_ source: EpisodeNoteTranscriptSource, device: SyncChoiceDevice) -> String {
        switch source {
        case .publisher:
            return String(localized: "From Podcast", defaultValue: "From Podcast")
        case .device:
            return TranscriptDeviceCopy.generatedSource(device)
        case .ultra:
            return "YourPods Ultra"   // a product name, never translated
        }
    }

    /// The label above the picker: the reader's own key.
    static var transcriptPickerLabel: String {
        String(localized: "Transcript Source", defaultValue: "Transcript Source")
    }

    /// A row's name. These are separate keys from the note's headings so the sheet can change its casing without touching
    /// the shared vectors.
    static func rowTitle(for section: EpisodeNoteSection) -> String {
        switch section {
        case .myNotes:
            String(localized: "export.row.myNotes", defaultValue: "My notes", comment: "Name of the export sheet row for the listener's own notes on the episode.")
        case .summary:
            String(localized: "export.row.summary", defaultValue: "Summary", comment: "Name of the export sheet row for the YourPods Ultra summary and key points.")
        case .topics:
            String(localized: "export.row.topics", defaultValue: "Topics", comment: "Name of the export sheet row for the YourPods Ultra topics.")
        case .moments:
            String(localized: "export.row.moments", defaultValue: "Moments", comment: "Name of the export sheet row for the YourPods Ultra best moments.")
        case .chapters:
            String(localized: "export.row.chapters", defaultValue: "Chapters", comment: "Name of the export sheet row for the episode's chapters.")
        case .showNotes:
            String(localized: "export.row.showNotes", defaultValue: "Show notes", comment: "Name of the export sheet row for the publisher's episode description.")
        case .transcript:
            String(localized: "export.row.transcript", defaultValue: "Transcript", comment: "Name of the export sheet row for the episode's transcript.")
        case .translations:
            String(localized: "export.row.translations", defaultValue: "Translations", comment: "Name of the export sheet row that adds every translation of the episode to the note.")
        }
    }

    /// The words the rows speak, which the gatherer takes because it localizes nothing itself. A detail that
    /// would only repeat the row's name is empty, and the sheet then draws no second line.
    static func rowCopy() -> EpisodeNoteRowCopy {
        EpisodeNoteRowCopy(
            needsConnection: String(localized: "export.row.needsConnection", defaultValue: "Needs a connection",
                                    comment: "Reason shown under an export sheet row that is switched off because it needs the internet and the device is offline."),
            couldNotLoad: String(localized: "export.row.couldNotLoad", defaultValue: "Couldn’t load",
                                 comment: "Reason shown under an export sheet row that is switched off because its content exists but could not be read."),
            ultraTranscriptOnly: String(localized: "transcript.export.ultraUnavailable",
                                        defaultValue: "Ultra transcripts can't be exported.",
                                        comment: "Shown in place of the transcript export controls while an Ultra transcript is open. Plain text that VoiceOver reads as it is; there is no Mac Extras offer. 'Ultra' is a product name and is not translated."),
            notes: { count in
                String(localized: "export.detail.notes", defaultValue: "\(count) notes",
                       comment: "Detail line of the My notes row. Argument 1 is how many notes the listener wrote on this episode. Needs a plural form.")
            },
            summary: { keyPoints in
                guard keyPoints > 0 else { return "" }
                return String(localized: "export.detail.summaryKeyPoints", defaultValue: "Summary and \(keyPoints) key points",
                              comment: "Detail line of the Summary row. Argument 1 is how many key points come with the summary. Needs a plural form.")
            },
            topics: { count in
                String(localized: "export.detail.topics", defaultValue: "\(count) topics",
                       comment: "Detail line of the Topics row. Argument 1 is how many topics the episode has. Needs a plural form.")
            },
            moments: { count in
                String(localized: "export.detail.moments", defaultValue: "\(count) moments",
                       comment: "Detail line of the Moments row. Argument 1 is how many best moments the episode has. Needs a plural form.")
            },
            chapters: { count in
                String(localized: "export.detail.chapters", defaultValue: "\(count) chapters",
                       comment: "Detail line of the Chapters row. Argument 1 is how many chapters the episode has. Needs a plural form.")
            },
            showNotes: "",
            transcript: { source in
                switch source {
                case .publisher:
                    return String(localized: "export.detail.transcriptPublisher", defaultValue: "Publisher transcript",
                                  comment: "Detail line of the Transcript row when the transcript comes from the podcast's publisher.")
                case .device:
                    #if os(macOS)
                    return String(localized: "export.detail.transcriptMac", defaultValue: "Transcript (transcribed on this Mac)",
                                  comment: "Detail line of the Transcript row when this Mac generated the transcript.")
                    #else
                    return String(localized: "export.detail.transcriptDevice", defaultValue: "Transcript (transcribed on this device)",
                                  comment: "Detail line of the Transcript row when this device generated the transcript.")
                    #endif
                case .ultra:
                    return String(localized: "export.detail.transcriptUltra", defaultValue: "Transcript (YourPods Ultra)",
                                  comment: "Detail line of the Transcript row when the transcript comes from YourPods Ultra. 'YourPods Ultra' is a product name: keep it untranslated.")
                }
            },
            translations: { names in
                String(localized: "export.detail.translations", defaultValue: "Translations: \(names.joined(separator: ", "))",
                       comment: "Detail line of the Translations row in the export sheet. Argument 1 is the names of the languages, already joined with commas, for example 'Deutsch, Français'.")
            })
    }
}
