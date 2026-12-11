// YourPods/YourPods/Views/EpisodeExport/EpisodeExportSheet.swift
import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import os

/// Export Episode: one row per section that has content, then Export… and Save to Folder.
///
/// Nothing loads until the sheet opens. Each row loads on its own, so a slow or failed source disables only
/// its own row. Closing the sheet cancels what is still loading and removes every temporary file (plan
/// Review Focus 5). The sheet only reads what Ultra already holds: it never unlocks anything.
///
/// What it reads from the environment, which a Mac sheet window does not inherit, so every presenter
/// re-injects it: `SettingsManager` (the remembered choice and the folder), `PodcastManager` (the notes), and the two
/// optional keys `\.ultraStore` and `\.transcriptPresentation` (a missing key reads nil and only dims those rows).
struct EpisodeExportSheet: View {
    private static let log = Logger(subsystem: "com.yourpods", category: "export")

    private let episode: Episode
    private let playingChapters: [Chapter]?

    @Environment(SettingsManager.self) private var settings
    @Environment(PodcastManager.self) private var podcastManager
    // Optional keys, never `@Environment(UltraStore.self)`: a missing object traps a Mac sheet window, a missing key reads nil.
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(\.dismiss) private var dismiss

    /// Built when the sheet appears, because the live sources need the environment values above.
    @State private var gatherer: EpisodeNoteGatherer?
    @State private var session = EpisodeExportSession()
    /// The note's own words in the app's language. Read once, when the sheet starts loading: the mini player rebuilds
    /// this view's initializer on every position tick while the sheet is up.
    @State private var wording = EpisodeNoteWording.english
    /// The file Export… hands to the share sheet or save panel. That presentation clears it when it ends;
    /// the session still holds the file until this sheet closes.
    @State private var exportURL: URL?
    @State private var isChoosingFolder = false
    @State private var isWorking = false
    @State private var showFolderAlert = false
    @State private var failure: String?
    @State private var workTask: Task<Void, Never>?
    /// Whether the episode was a stored row when the sheet opened. A transient episode never had one to lose. State, not a
    /// `let`: the presenter rebuilds this initializer on every pass (the mini player on every position tick), and once a
    /// delete is saved the episode reports no context, which would turn a recomputed value into `false` just when it matters.
    @State private var wasStored: Bool

    /// - Parameters:
    ///   - episode: The episode to export. It is only read.
    ///   - playingChapters: The chapters the presenting surface shows for this episode. The episode page passes its resolved
    ///     Ultra-or-publisher list, and the mini player passes the coordinator's `visibleChapters` (nil while a run owns the
    ///     player). The Mac menu passes nil, so the feed chain answers. The export never fetches Ultra's chapters itself
    ///     (`UltraFilesGateTests`).
    init(episode: Episode, playingChapters: [Chapter]? = nil) {
        self.episode = episode
        self.playingChapters = playingChapters
        _wasStored = State(initialValue: episode.modelContext != nil)
    }

    private var folderStore: EpisodeExportFolderStore { EpisodeExportFolderStore(settings: settings) }

    private var episodeIsGone: Bool {
        EpisodeExportLiveness.isGone(wasStored: wasStored, isDeleted: episode.isDeleted,
                                     hasContext: episode.modelContext != nil)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let gatherer {
                    exportForm(gatherer)
                } else {
                    EpisodeExportProgress()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(EpisodeExportCopy.sheetTitle)
            #if os(iOS)
            .inlineNavigationBarTitle()
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .task { startGathering() }
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)
            .receive(on: DispatchQueue.main)) { _ in closeIfTheEpisodeIsGone() }
        .onDisappear { closeUnlessHandingOff() }
        .fileExport(url: $exportURL)
        // Its own view: SwiftUI shows one file panel per view, and `fileExport` already owns this one's.
        .background {
            Color.clear.fileImporter(isPresented: $isChoosingFolder, allowedContentTypes: [.folder],
                                     allowsMultipleSelection: false) { result in
                handleFolderPick(result)
            }
        }
        .alert(EpisodeExportCopy.errorTitle, isPresented: $showFolderAlert) {
            Button(EpisodeExportCopy.chooseFolderButton) { isChoosingFolder = true }
            Button(EpisodeExportCopy.exportButton) { export() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(EpisodeExportCopy.folderAlertMessage)
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 440)
        #endif
    }

    // MARK: - The form

    private func exportForm(_ gatherer: EpisodeNoteGatherer) -> some View {
        let unchecked = settings.episodeExportUncheckedSections
        let rows = EpisodeExportRow.visibleRows(rows: gatherer.rows, unchecked: unchecked)
        let buttons = EpisodeExportButtons.state(unchecked: unchecked, rows: gatherer.rows,
                                                 hasFolder: folderStore.isSet, isWorking: isWorking)
        return Form {
            Section {
                if rows.isEmpty {
                    if gatherer.rows.isEmpty {
                        EpisodeExportProgress()
                    } else {
                        Text(EpisodeExportCopy.nothingToExport)
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(rows) { row in
                    rowView(row)
                    if EpisodeExportRow.showsTranscriptPicker(row: row, choiceCount: gatherer.transcriptChoices.count) {
                        transcriptPicker(gatherer)
                    }
                }
            }
        }
        .formStyle(.grouped)
        // The actions sit under the scrolling rows, not at the end of them: the sheet opens at its half-height detent,
        // where the last rows of a Form are cut off and Save to Folder / Choose Folder… could not be reached without a scroll.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 10) {
                if let failure {
                    Text(failure)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                buttonRows(buttons)
                    .buttonStyle(.bordered)
                    #if os(iOS)
                    // Full-size tap targets (44 pt); the Form rows these replaced were.
                    .controlSize(.large)
                    #endif
            }
            .padding(.horizontal)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
        }
        .onChange(of: gatherer.rows) { old, new in announceFailures(from: old, to: new) }
    }

    @ViewBuilder
    private func rowView(_ row: EpisodeExportRow) -> some View {
        let title = EpisodeExportCopy.rowTitle(for: row.section)
        switch row.phase {
        case .loading:
            HStack {
                Text(title)
                Spacer()
                EpisodeExportProgress()
            }
            .accessibilityElement(children: .combine)
        case .ready, .unavailable:
            // The detail sits inside the label, so VoiceOver reads name, detail and the switch's state as one row.
            Toggle(isOn: tickBinding(for: row)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let detail = row.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(!row.isEnabled)
            #if os(macOS)
            .toggleStyle(.checkbox)
            #endif
        }
    }

    private func tickBinding(for row: EpisodeExportRow) -> Binding<Bool> {
        Binding(
            get: { row.isTicked },
            set: { isOn in
                settings.episodeExportUncheckedSections = EpisodeExportSelection.updated(
                    unchecked: settings.episodeExportUncheckedSections, section: row.section, isTicked: isOn)
            })
    }

    private func transcriptPicker(_ gatherer: EpisodeNoteGatherer) -> some View {
        Picker(EpisodeExportCopy.transcriptPickerLabel, selection: Binding(
            get: { gatherer.transcriptChoice ?? gatherer.transcriptChoices.first },
            set: { gatherer.transcriptChoice = $0 })) {
            ForEach(gatherer.transcriptChoices, id: \.self) { source in
                Text(EpisodeExportCopy.sourceName(source, device: .current)).tag(Optional(source))
            }
        }
    }

    @ViewBuilder
    private func buttonRows(_ buttons: EpisodeExportButtons.State) -> some View {
        Button { export() } label: {
            Label(EpisodeExportCopy.exportButton, systemImage: "square.and.arrow.up")
                .frame(maxWidth: .infinity)
        }
        .disabled(!buttons.isEnabled)
        .accessibilityHint(String(localized: "export.a11y.export.hint", defaultValue: "Saves or shares the note as a Markdown file.",
                                  comment: "VoiceOver hint of the Export… button in the export sheet. It hands the Markdown file to the share sheet or a save panel."))

        switch buttons.folderAction {
        case .save:
            Button { saveToFolder() } label: {
                Label(EpisodeExportCopy.saveToFolderButton, systemImage: "folder")
                    .frame(maxWidth: .infinity)
            }
            .disabled(!buttons.isEnabled)
            .accessibilityHint(String(localized: "export.a11y.saveToFolder.hint",
                                      defaultValue: "Saves the note as a Markdown file in your export folder.",
                                      comment: "VoiceOver hint of the Save to Folder button in the export sheet."))
        case .chooseThenSave:
            Button { isChoosingFolder = true } label: {
                Label(EpisodeExportCopy.chooseFolderButton, systemImage: "folder.badge.plus")
                    .frame(maxWidth: .infinity)
            }
            .disabled(!buttons.isEnabled)
            .accessibilityHint(String(localized: "export.a11y.chooseFolder.hint",
                                      defaultValue: "Opens a folder picker. Choose your Obsidian vault to see saved episodes in Obsidian.",
                                      comment: "VoiceOver hint of the Choose Folder… button. Obsidian is a product name: keep it."))
        }

        if isWorking {
            EpisodeExportProgress()
        }
    }

    // MARK: - Loading

    private func startGathering() {
        guard gatherer == nil, !session.isClosed else {
            Self.log.debug("⟦EXPORT⟧ startGathering skipped: already loading, or the sheet closed")
            return
        }
        guard !episodeIsGone else {
            Self.log.info("⟦EXPORT⟧ the episode was deleted before the sheet loaded: closing")
            dismiss()
            return
        }
        let wording = EpisodeNoteWording.current()
        self.wording = wording
        let chapters = playingChapters ?? []
        let sources = LiveEpisodeNoteSources(annotations: podcastManager.annotationService, ultra: ultraStore,
                                             playingChapters: { _ in chapters }, presentation: transcriptPresentation,
                                             translations: podcastManager.translations,
                                             targetLanguage: { [settings] in settings.translateTargetLanguageRaw })
        let gatherer = EpisodeNoteGatherer(
            episode: episode, sources: sources, copy: EpisodeExportCopy.rowCopy(),
            translationsStartTicked: !settings.episodeExportUncheckedSections.contains(EpisodeNoteSection.translations.rawValue),
            languageName: wording.languageName)
        self.gatherer = gatherer
        gatherer.start()
    }

    private func announceFailures(from old: [EpisodeNoteSection: EpisodeNoteRowState],
                                  to new: [EpisodeNoteSection: EpisodeNoteRowState]) {
        for failure in EpisodeExportAnnouncements.newFailures(old: old, new: new) {
            AccessibilityNotification.Announcement(
                EpisodeExportAnnouncements.failureText(title: EpisodeExportCopy.rowTitle(for: failure.section),
                                                       reason: failure.reason)).post()
        }
    }

    // MARK: - Export…

    /// Builds the note off the main actor, writes it to a temporary file, and hands the file to the share
    /// sheet (iPhone, iPad) or a save panel (Mac).
    private func export() {
        guard !isWorking, let job = makeJob() else {
            Self.log.debug("⟦EXPORT⟧ export ignored: an export is under way, or nothing ticked is ready")
            return
        }
        isWorking = true
        failure = nil
        workTask = Task {
            defer { isWorking = false }
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try EpisodeExportDelivery.temporaryFile(markdown: job.markdown(), podcast: job.content.podcastTitle,
                                                            episode: job.content.episodeTitle)
                }.value
                // A file that finished after the sheet closed is removed here and never presented.
                guard session.track(url) else { return }
                exportURL = url
            } catch {
                Self.log.error("⟦EXPORT⟧ the temporary file failed: \(error.localizedDescription, privacy: .public)")
                guard !session.isClosed else { return }
                failure = EpisodeExportCopy.errorTitle
                AccessibilityNotification.Announcement(EpisodeExportCopy.errorTitle).post()
            }
        }
    }

    // MARK: - Save to Folder

    /// Builds the note and writes it under the export folder, off the main actor. On success it announces
    /// where the note went and closes; on any failure it asks the listener what to do.
    private func saveToFolder() {
        guard !isWorking, let job = makeJob() else {
            Self.log.debug("⟦EXPORT⟧ save to folder ignored: an export is under way, or nothing ticked is ready")
            return
        }
        let store = folderStore
        isWorking = true
        failure = nil
        workTask = Task {
            defer { isWorking = false }
            do {
                let written = try await Task.detached(priority: .userInitiated) {
                    try store.save(markdown: job.markdown(), podcast: job.content.podcastTitle,
                                   episode: job.content.episodeTitle)
                }.value
                guard !session.isClosed else { return }
                let location = EpisodeExportAnnouncements.savedLocation(folderName: store.displayName ?? "", writtenFile: written)
                AccessibilityNotification.Announcement(
                    EpisodeExportAnnouncements.highPriority(EpisodeExportCopy.saved(location: location))).post()
                Self.log.info("⟦EXPORT⟧ saved into the export folder")
                dismiss()
            } catch {
                Self.log.error("⟦EXPORT⟧ saving into the export folder failed: \(error.localizedDescription, privacy: .public)")
                guard !session.isClosed else { return }
                showFolderAlert = true
            }
        }
    }

    private func handleFolderPick(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            guard EpisodeExportFolderPick.isFailure(error) else {
                Self.log.debug("⟦EXPORT⟧ the folder picker was cancelled")
                return
            }
            Self.log.error("⟦EXPORT⟧ the folder picker failed: \(error.localizedDescription, privacy: .public)")
            showFolderAlert = true
        case .success(let urls):
            guard let picked = urls.first, !isWorking else {
                Self.log.debug("⟦EXPORT⟧ the folder pick was ignored: no folder returned, or an export is under way")
                return
            }
            let folderStore = self.folderStore
            isWorking = true
            failure = nil
            // The store's bookmarking is file-provider IPC: off the main actor, and back on it only for the UI.
            // The picker's URL keeps its access across the hop, and `save(pickedFolder:)` starts and stops its own.
            workTask = Task {
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try folderStore.save(pickedFolder: picked)
                    }.value
                } catch {
                    Self.log.error("⟦EXPORT⟧ the chosen folder could not be kept: \(error.localizedDescription, privacy: .public)")
                    isWorking = false
                    guard !session.isClosed else { return }
                    showFolderAlert = true
                    return
                }
                isWorking = false
                guard !session.isClosed else { return }
                saveToFolder()
            }
        }
    }

    // MARK: - Closing

    /// The sections ticked and ready, with everything the off-main build needs. Nil when there is nothing to build.
    private func makeJob() -> EpisodeExportJob? {
        guard let gatherer else { return nil }
        let sections = EpisodeExportSelection.sectionsToBuild(unchecked: settings.episodeExportUncheckedSections,
                                                              rows: gatherer.rows)
        guard !sections.isEmpty else { return nil }
        return EpisodeExportJob(content: gatherer.content, sections: sections, wording: wording)
    }

    private func closeIfTheEpisodeIsGone() {
        guard !session.isClosed, episodeIsGone else { return }
        Self.log.info("⟦EXPORT⟧ the episode was deleted while the sheet was open: closing")
        // A deletion ends the sheet for good, with a hand-off up or not, so the loads and files are given back now: the
        // `onDisappear` close would be skipped while a share sheet, save panel or folder picker is up.
        closeNow()
        dismiss()
    }

    /// A share sheet or save panel over this sheet can report this sheet as gone while it is up; closing then
    /// would delete the very file it is showing, so it does nothing while one is up. It is not retried: if the sheet really
    /// goes, `EpisodeExportSession`'s `deinit` gives the files back.
    private func closeUnlessHandingOff() {
        guard exportURL == nil, !isChoosingFolder else {
            Self.log.debug("⟦EXPORT⟧ close deferred: a share sheet, save panel or folder picker is up")
            return
        }
        closeNow()
    }

    /// Cancels the work in flight, then gives back the loads and the temporary files.
    private func closeNow() {
        workTask?.cancel()
        workTask = nil
        session.close { gatherer?.cancel() }
    }
}

/// The small spinner every loading state of the sheet shares, with the one label VoiceOver says for it.
private struct EpisodeExportProgress: View {
    var body: some View {
        ProgressView()
            .controlSize(.small)
            .accessibilityLabel(String(localized: "export.a11y.row.loading", defaultValue: "Loading",
                                       comment: "VoiceOver label of the progress indicator in the export sheet, beside a section that is still loading or while the note is being saved."))
    }
}

/// Everything the off-main build needs, as one `Sendable` value.
private struct EpisodeExportJob: Sendable {
    let content: EpisodeNoteContent
    let sections: Set<EpisodeNoteSection>
    let wording: EpisodeNoteWording

    func markdown() -> String {
        EpisodeNoteBuilder.build(content, sections: sections, wording: wording, linkBase: .app,
                                 exportedOn: Date(), timeZone: .current)
    }
}
