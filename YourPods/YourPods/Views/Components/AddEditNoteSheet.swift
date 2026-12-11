import os
import SwiftData
import SwiftUI

/// Modal sheet for creating or editing an annotation (note).
///
/// Presented from PlayerView (add), ChapterListSheet (add w/ chapter context),
/// TranscriptListSheet (add w/ transcript context), and NotesView (edit).
///
/// The episode title, time and context rows open the note's episode page over the editor,
/// so a half-typed note is still there on the way back. The managers are read only to hand
/// them on to that page: a macOS sheet is its own window and inherits none of them.
struct AddEditNoteSheet: View {
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(SettingsManager.self) private var settingsManager
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.modelContext) private var modelContext
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(\.transcriptTools) private var transcriptTools
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.savedListLibrary) private var savedListLibrary
    @Environment(\.ultraRun) private var ultraRun
    @Environment(\.macUnlockSheetHost) private var macUnlockHost
    @Environment(\.dismiss) private var dismiss

    /// The editor for an existing note, opened with the arguments the Notes list passes.
    static func editing(_ annotation: Annotation) -> AddEditNoteSheet {
        AddEditNoteSheet(
            episodeUrl: annotation.episodeUrl,
            podcastUrl: annotation.podcastUrl,
            episodeGuid: annotation.episodeGuid,
            timestampSec: annotation.timestampSec,
            podcastTitle: annotation.podcastTitle,
            episodeTitle: annotation.episodeTitle,
            artUrl: annotation.artUrl,
            durationSec: annotation.durationSec,
            transcriptUrl: annotation.transcriptUrl,
            chapterTitle: annotation.chapterTitle,
            chapterStartSec: annotation.chapterStartSec,
            transcriptText: annotation.transcriptText,
            transcriptStartSec: annotation.transcriptStartSec,
            transcriptEndSec: annotation.transcriptEndSec,
            existingAnnotation: annotation
        )
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "annotations")

    // MARK: - Input Context

    /// Episode metadata — required for creating a new note.
    let episodeUrl: String
    let podcastUrl: String
    var episodeGuid: String?
    var timestampSec: Double
    var podcastTitle: String?
    var episodeTitle: String?
    var artUrl: String?
    var durationSec: Double?
    var transcriptUrl: String?

    /// Pre-filled context from chapters or transcript.
    var chapterTitle: String?
    var chapterStartSec: Double?
    var transcriptText: String?
    var transcriptStartSec: Double?
    var transcriptEndSec: Double?

    /// Existing annotation to edit (nil = create new).
    var existingAnnotation: Annotation?

    /// Whether the context rows open the episode page. Off where the editor was opened from
    /// that page, so a tap doesn't stack a second copy of it.
    var linksToEpisode = true

    // MARK: - State

    @State private var noteText: String = ""
    @State private var selectedColor: String? = nil
    @State private var tagsText: String = ""

    /// The note's time and clip range as edited, the same as first built (`originalDraft`, to tell what moved), and the
    /// text typed into each field. A field's text becomes its draft value when it is committed (return, or focus leaving).
    @State private var draft = NoteEditDraft(timestampSec: 0, transcriptStartSec: nil, transcriptEndSec: nil, durationSec: nil)
    @State private var originalDraft = NoteEditDraft(timestampSec: 0, transcriptStartSec: nil, transcriptEndSec: nil, durationSec: nil)
    @State private var timeText = ""
    @State private var clipStartText = ""
    @State private var clipEndText = ""
    @FocusState private var focusedTimeField: TimeField?

    /// The three editable times.
    private enum TimeField: Hashable { case time, clipStart, clipEnd }

    /// Set when the note could not be written to storage. The sheet stays open
    /// so the typed note is not lost behind a dismissal that saved nothing.
    @State private var showSaveFailedAlert = false

    /// The note's episode, when it is in the library. `nil` leaves the context rows as text.
    @State private var linkedEpisode: NoteEpisodeSnapshot?
    @State private var episodeSheetItem: NoteEpisodeDisplay?
    @State private var hasInitializedDraft = false
    @State private var lookupRevision = 0

    /// `name` is the **stored** colour identifier — it is compared against
    /// `selectedColor` and persisted with the note, so it must never be
    /// localized (same rule as `WireString`). The spoken label is a separate
    /// value; see `colorLabel(for:)`.
    private let colorOptions: [(name: String, color: Color)] = [
        ("blue", .blue),
        ("green", .green),
        ("purple", .purple),
        ("yellow", .yellow),
        ("red", .red),
    ]

    /// VoiceOver name for a note colour.
    ///
    /// Previously the stored identifier was used directly as the
    /// accessibility label, so VoiceOver read the lowercase wire value
    /// ("blue") and it could never be translated. The identifier stays as it
    /// is on disk; only what is spoken changes.
    static func colorLabel(for name: String) -> String {
        switch name {
        case "blue":   return String(localized: "a11y.note.color.blue",   defaultValue: "Blue",   comment: "VoiceOver name of a note highlight colour.")
        case "green":  return String(localized: "a11y.note.color.green",  defaultValue: "Green",  comment: "VoiceOver name of a note highlight colour.")
        case "purple": return String(localized: "a11y.note.color.purple", defaultValue: "Purple", comment: "VoiceOver name of a note highlight colour.")
        case "yellow": return String(localized: "a11y.note.color.yellow", defaultValue: "Yellow", comment: "VoiceOver name of a note highlight colour.")
        case "red":    return String(localized: "a11y.note.color.red",    defaultValue: "Red",    comment: "VoiceOver name of a note highlight colour.")
        default:       return name
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                // Context header
                Section {
                    episodeLink {
                        VStack(alignment: .leading, spacing: 4) {
                            if let episodeTitle {
                                Text(episodeTitle)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(2)
                            }
                            Text(formatTime(draft.timestampSec))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // Chapter / Transcript context
                if chapterTitle != nil || transcriptText != nil {
                    Section {
                        if let chapterTitle {
                            episodeLink {
                                Label(chapterTitle, systemImage: "book.pages")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let transcriptText {
                            episodeLink {
                                // The quoted line exactly as the listener saw it: the feed's words, or a translation when the note was made on a translated line (the web quotes the translated text). Shown verbatim and never re-derived.
                                Text(verbatim: transcriptText)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .italic()
                            }
                        }
                    } header: {
                        Text("Context")
                    }
                }

                // Note text
                Section {
                    TextEditor(text: $noteText)
                        .frame(minHeight: 100)
                        .accessibilityLabel("Note text")
                } header: {
                    Text("Note")
                }

                // Color
                Section {
                    HStack(spacing: 12) {
                        // "None" option
                        Button {
                            selectedColor = nil
                        } label: {
                            Circle()
                                .strokeBorder(selectedColor == nil ? Color.primary : Color.gray.opacity(0.3), lineWidth: 2)
                                .frame(width: 28, height: 28)
                                .overlay {
                                    if selectedColor == nil {
                                        Image(systemName: "checkmark")
                                            .font(.caption2.bold())
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("No color")
                        .macTooltip("No color")

                        ForEach(colorOptions, id: \.name) { option in
                            Button {
                                selectedColor = option.name
                            } label: {
                                Circle()
                                    .fill(option.color)
                                    .frame(width: 28, height: 28)
                                    .overlay {
                                        if selectedColor == option.name {
                                            Image(systemName: "checkmark")
                                                .font(.caption2.bold())
                                                .foregroundStyle(.white)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Self.colorLabel(for: option.name))
                            .macTooltip(Self.colorLabel(for: option.name))
                            .accessibilityAddTraits(selectedColor == option.name ? .isSelected : [])
                        }
                    }
                } header: {
                    Text("Color")
                }

                // Tags
                Section {
                    TextField("tag1, tag2, tag3", text: $tagsText)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .accessibilityLabel("Tags")
                } header: {
                    Text("Tags")
                } footer: {
                    Text("Comma-separated. Tags are normalized to lowercase.")
                }

                // Time
                Section {
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            noteTimeField
                            useCurrentPositionButton
                        }
                        VStack(alignment: .leading) {
                            noteTimeField
                            useCurrentPositionButton
                        }
                    }
                } header: {
                    Text(String(localized: "note.time.label", defaultValue: "Time",
                                comment: "Header of the section in the note editor holding the moment in the episode the note points to, typed as 1:02:03."))
                }

                // Clip range
                Section {
                    Toggle(isOn: Binding(get: { draft.hasClip }, set: { setClip($0) })) {
                        Label("Clip Range", systemImage: "waveform.badge.minus")
                    }
                    if draft.hasClip {
                        LabeledContent {
                            timeField(.clipStart, trailing: true)
                                .accessibilityLabel(String(localized: "a11y.note.clip.start", defaultValue: "Clip start",
                                                           comment: "VoiceOver label of the field in the note editor holding where the note's clip of the episode begins."))
                        } label: {
                            Text(String(localized: "note.clip.start", defaultValue: "Start",
                                        comment: "Label of the field in the note editor holding where the note's clip of the episode begins."))
                        }
                        LabeledContent {
                            timeField(.clipEnd, trailing: true)
                                .accessibilityLabel(String(localized: "a11y.note.clip.end", defaultValue: "Clip end",
                                                           comment: "VoiceOver label of the field in the note editor holding where the note's clip of the episode ends."))
                        } label: {
                            Text(String(localized: "note.clip.end", defaultValue: "End",
                                        comment: "Label of the field in the note editor holding where the note's clip of the episode ends."))
                        }
                    }
                } footer: {
                    if draft.hasClip, let clipFooter {
                        Text(clipFooter)
                    }
                }
            }
            .navigationTitle(existingAnnotation != nil ? "Edit Note" : "Add Note")
            #if os(iOS)
            .inlineNavigationBarTitle()
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton("Cancel", systemImage: "xmark", semantic: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    AdaptiveToolbarButton("Save", systemImage: "checkmark", semantic: .confirm) {
                        // A field still being typed in counts: commit it before the draft is read.
                        commitAllTimeFields()
                        guard canSaveDraft else {
                            Self.logger.debug("Note editor: Save refused, the time or clip being sent is not valid")
                            return
                        }
                        if saveNote() {
                            dismiss()
                        } else {
                            showSaveFailedAlert = true
                        }
                    }
                    .disabled(noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !canSaveDraft)
                }
            }
            .alert("Couldn't Save Note", isPresented: $showSaveFailedAlert) {
                Button("OK", role: .cancel) { }
            } message: {
                Text("Your note wasn't saved. Try again in a moment.")
            }
            .onAppear {
                guard !hasInitializedDraft else { return }
                hasInitializedDraft = true
                if let existing = existingAnnotation {
                    noteText = existing.noteText
                    selectedColor = existing.color
                    tagsText = existing.tags.joined(separator: ", ")
                    // The note's own time and clip, not the context the sheet was opened with.
                    draft = NoteEditDraft(timestampSec: existing.timestampSec,
                                          transcriptStartSec: existing.transcriptStartSec,
                                          transcriptEndSec: existing.transcriptEndSec,
                                          durationSec: draftDurationSec)
                } else {
                    // A new note opened on a zero-length line starts with the clip off (the quote stays).
                    let clip = NoteEditDraft.usableClip(start: transcriptStartSec, end: transcriptEndSec)
                    draft = NoteEditDraft(timestampSec: timestampSec,
                                          transcriptStartSec: clip?.start,
                                          transcriptEndSec: clip?.end,
                                          durationSec: draftDurationSec)
                }
                originalDraft = draft
                timeText = NoteTimeText.format(draft.timestampSec)
                clipStartText = NoteTimeText.format(draft.clipStartSec)
                clipEndText = NoteTimeText.format(draft.clipEndSec)
            }
            .onChange(of: focusedTimeField) { old, new in
                if let old, old != new { commitTimeField(old) }
            }
            // Only a save that can change the link restarts the lookup (views-other-11).
            .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)
                .map { @Sendable notification in NoteEpisodeLink.SaveSummary(userInfo: notification.userInfo) }
                .receive(on: DispatchQueue.main)) { summary in
                let linked = linkedEpisode.map { (episode: $0.episodeID, podcast: $0.podcastID) }
                if NoteEpisodeLink.saveAffects(linked: linked, summary: summary) { lookupRevision &+= 1 }
            }
            .task(id: NoteEpisodeLookupRequest(guid: episodeGuid,
                                               subscriptions: podcastManager.noteEpisodeSubscriptionIDs,
                                               revision: lookupRevision)) {
                // The link stays as it was while the lookup runs: blanking it first turned every row to plain
                // text, and dropped VoiceOver's focus, for as long as each lookup took.
                guard linksToEpisode else { return }
                let snapshot = await NoteEpisodeLink.resolving { await podcastManager.noteEpisodeSnapshot(guid: episodeGuid) }
                guard !Task.isCancelled else { return }
                linkedEpisode = snapshot
            }
            .sheet(item: $episodeSheetItem) { item in
                EpisodeDetailSheet(
                    episode: item.episode,
                    settingsOverride: item.settings,
                    clip: NoteEpisodeLink.clip(transcriptStartSec: transcriptStartSec,
                                               transcriptEndSec: transcriptEndSec)
                )
                .environment(playerManager)
                .environment(podcastManager)
                .environment(downloadManager)
                .environment(settingsManager)
                .environment(navigationState)
                .environment(\.transcriptPresentation, transcriptPresentation)
                .environment(\.transcriptTools, transcriptTools)
                .environment(\.ultraStore, ultraStore)
                .environment(\.ultraRun, ultraRun)
                .environment(\.savedListLibrary, savedListLibrary)
                .environment(\.macUnlockSheetHost, macUnlockHost)
                .modelContext(modelContext)
            }
        }
    }

    // MARK: - Episode link

    /// `label` as a button that opens the note's episode page, or as plain text when the
    /// episode isn't in the library.
    @ViewBuilder
    private func episodeLink<Content: View>(@ViewBuilder _ label: () -> Content) -> some View {
        if linkedEpisode != nil {
            Button {
                Task {
                    // Resolve again at activation: a removed episode/subscription
                    // must not open from an earlier appearance snapshot.
                    guard let snapshot = await NoteEpisodeLink.resolving({ await podcastManager.noteEpisodeSnapshot(guid: episodeGuid) }),
                          !Task.isCancelled else { linkedEpisode = nil; return }
                    episodeSheetItem = NoteEpisodeDisplay(snapshot)
                }
            } label: {
                HStack(spacing: 8) {
                    label()
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(String(localized: "a11y.note.openEpisode.hint",
                                      defaultValue: "Opens this episode's page",
                                      comment: "VoiceOver hint on the episode title, time, chapter and quoted transcript at the top of the note editor. Activating any of them opens the page for the episode the note belongs to."))
        } else {
            label()
        }
    }

    // MARK: - Save

    /// Persist the note. Returns `false` when nothing was written — the caller
    /// keeps the sheet open and surfaces the failure rather than dismissing on
    /// a save that was skipped or failed.
    private func saveNote() -> Bool {
        let trimmedText = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return false }

        let parsedTags = tagsText
            .split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard let service = podcastManager.annotationService else { return false }

        if let existing = existingAnnotation {
            // Only what moved is sent, so an edit here cannot undo a change another device made to the time or clip.
            let moved = draft.changes(from: originalDraft)
            return service.updateAnnotation(
                id: existing.annotationId,
                noteText: trimmedText,
                color: selectedColor,
                tags: parsedTags,
                timestampSec: moved.timestampSec,
                clip: moved.clip
            )
        } else {
            return service.createAnnotation(
                episodeUrl: episodeUrl,
                podcastUrl: podcastUrl,
                episodeGuid: episodeGuid,
                timestampSec: draft.timestampSec,
                noteText: trimmedText,
                chapterTitle: chapterTitle,
                chapterStartSec: chapterStartSec,
                transcriptText: transcriptText,
                transcriptStartSec: draft.hasClip ? draft.clipStartSec : nil,
                transcriptEndSec: draft.hasClip ? draft.clipEndSec : nil,
                color: selectedColor,
                tags: parsedTags,
                podcastTitle: podcastTitle,
                episodeTitle: episodeTitle,
                artUrl: artUrl,
                durationSec: durationSec,
                transcriptUrl: transcriptUrl
            ) != nil
        }
    }

    // MARK: - Time and clip fields

    /// The episode length the clip default is capped at: the note's own, else the one the sheet was opened with.
    private var draftDurationSec: Double? { existingAnnotation?.durationSec ?? durationSec }

    /// Whether the note's episode is the one loaded in the player, so its position is a position in this episode.
    /// Compared as non-nil values: `nil == nil` is true, which would offer the button for a note with no guid.
    private var canUseCurrentPosition: Bool {
        guard let guid = episodeGuid, let current = playerManager.currentEpisodeGuid else { return false }
        return guid == current
    }

    /// Whether Save may proceed: an existing note's time and clip are checked where they will be sent, a new note's wherever
    /// they are on.
    private var canSaveDraft: Bool {
        typedDraft.canSave(against: originalForSave)
    }

    /// The draft with the text typed in each time field taken as its value, so Save and the footer follow the keystrokes
    /// instead of waiting for Return.
    private var typedDraft: NoteEditDraft {
        draft.applying(timeText: timeText, clipStartText: clipStartText, clipEndText: clipEndText)
    }

    private var originalForSave: NoteEditDraft? { existingAnnotation != nil ? originalDraft : nil }

    /// What sits under the clip range: its length when it is a range, the warning when it is not and would be sent, else nothing.
    /// (An untouched stored range with end <= start is not sent, so the warning would contradict the enabled Save.)
    private var clipFooter: String? {
        let typed = typedDraft
        if typed.clipIsValid {
            return String(localized: "note.clip.length",
                          defaultValue: "Clip length: \(NoteTimeText.format(typed.clipEndSec - typed.clipStartSec))",
                          comment: "Footer under the clip range in the note editor. The argument is the clip's length as minutes and seconds, such as 0:30.")
        }
        guard typed.clipBlocksSave(against: originalForSave) else { return nil }
        return String(localized: "note.clip.invalid", defaultValue: "The end must be after the start.",
                      comment: "Footer under the clip range in the note editor when the end is not after the start, so the note cannot be saved yet.")
    }

    private func text(for field: TimeField) -> Binding<String> {
        switch field {
        case .time: return $timeText
        case .clipStart: return $clipStartText
        case .clipEnd: return $clipEndText
        }
    }

    private func keyPath(for field: TimeField) -> WritableKeyPath<NoteEditDraft, Double> {
        switch field {
        case .time: return \.timestampSec
        case .clipStart: return \.clipStartSec
        case .clipEnd: return \.clipEndSec
        }
    }

    /// A time field: typed as seconds, m:ss or h:mm:ss, and committed on return or when focus leaves.
    @ViewBuilder
    private func timeField(_ field: TimeField, trailing: Bool = false) -> some View {
        TextField("", text: text(for: field))
            .focused($focusedTimeField, equals: field)
            .monospacedDigit()
            .autocorrectionDisabled()
            .multilineTextAlignment(trailing ? .trailing : .leading)
            #if os(iOS)
            .keyboardType(.numbersAndPunctuation)
            #endif
            .onSubmit { commitTimeField(field) }
            .accessibilityHint(String(localized: "a11y.note.time.hint", defaultValue: "Hours, minutes and seconds, such as 1:02:03.",
                                      comment: "VoiceOver hint on the time fields of the note editor, saying how to type a time."))
    }

    private var noteTimeField: some View {
        timeField(.time)
            .accessibilityLabel(String(localized: "a11y.note.time", defaultValue: "Note time",
                                       comment: "VoiceOver label of the field in the note editor holding the moment in the episode the note points to."))
    }

    @ViewBuilder
    private var useCurrentPositionButton: some View {
        if canUseCurrentPosition {
            Button {
                draft.timestampSec = playerManager.currentPosition
                timeText = NoteTimeText.format(draft.timestampSec)
            } label: {
                Text(String(localized: "note.time.useCurrent", defaultValue: "Use Current Position",
                            comment: "Button in the note editor that sets the note's time to where the episode is playing now."))
            }
            .buttonStyle(.borderless)
        }
    }

    /// Takes the text typed into `field` as its value. Text that still reads as the draft's value is untouched, so a
    /// fractional value the field cannot show (1:05.5 reads 1:05) is kept exactly. Text that is not a time reverts.
    private func commitTimeField(_ field: TimeField) {
        let path = keyPath(for: field)
        let typed = text(for: field)
        // Logs only when the text is not a time. Text like "1:75" or "65" parses (the web allows it) and is taken, not reverted.
        if !draft.commit(text: typed.wrappedValue, to: path) {
            Self.logger.debug("Note editor: text typed in a time field is not a time, reverted")
        }
        typed.wrappedValue = NoteTimeText.format(draft[keyPath: path])
    }

    private func commitAllTimeFields() {
        commitTimeField(.time)
        if draft.hasClip {
            commitTimeField(.clipStart)
            commitTimeField(.clipEnd)
        }
    }

    /// The clip switch. Turning it on starts the range at the note's time, 30 seconds long.
    private func setClip(_ on: Bool) {
        commitTimeField(.time)
        draft.setHasClip(on, durationSec: draftDurationSec)
        if on {
            clipStartText = NoteTimeText.format(draft.clipStartSec)
            clipEndText = NoteTimeText.format(draft.clipEndSec)
        }
    }

    // MARK: - Helpers

    private func formatTime(_ seconds: Double) -> String {
        DurationFormatting.timestamp(seconds)
    }
}
