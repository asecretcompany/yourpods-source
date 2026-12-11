import SwiftUI
import OSLog

/// Full notes browser. Navigable from Library's toolbar.
///
/// Lists all annotations grouped by episode, sorted newest-first.
/// Supports tag filtering, swipe-to-delete, export (Markdown, Obsidian),
/// and tap-to-edit.
struct NotesView: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(SettingsManager.self) private var settings
    /// Read only to hand on to the note editor, whose episode link opens the episode page
    /// in its own macOS sheet window.
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    #if os(iOS)
    @State private var shareAnchor = SharePresentationAnchor()
    #endif
    @State private var selectedTag: String? = nil
    @State private var editingAnnotation: Annotation? = nil
    @State private var exportURL: URL? = nil
    @State private var isSyncingNextcloud = false
    @State private var nextcloudSyncMessage: String? = nil

    private var annotationService: AnnotationService {
        podcastManager.annotationService
    }

    /// The notes in view, read when an export is chosen. The screen itself reads once per render. Sync to Nextcloud
    /// never uses it: a tag filter must not decide what a sync overwrites on the server.
    private var annotations: [Annotation] {
        annotationService.getAllAnnotations(filterTag: selectedTag)
    }

    var body: some View {
        // One read of the notes per render (views-other-12): tags, filter, groups and the toolbar all come from it.
        let snapshot = NotesViewSnapshot.make(selectedTag: selectedTag) { annotationService.getAllAnnotations() }
        // The episodes whose notes this account's server refused for its episode limit. They stay on this device.
        let limitParkedEpisodes = annotationService.limitParking.parkedEpisodeUrls(profileId: podcastManager.activeProfileId ?? "global")
        VStack(spacing: 0) {
            // Tag filter bar
            if !snapshot.tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        tagPill(label: "All", tag: nil)
                        ForEach(snapshot.tags, id: \.self) { tag in
                            tagPill(label: "#\(tag)", tag: tag)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }
            }

            if snapshot.annotations.isEmpty {
                ContentUnavailableView(
                    selectedTag != nil ? "No Notes with #\(selectedTag!)" : "No Notes Yet",
                    systemImage: "note.text",
                    description: Text(selectedTag != nil
                        ? "Try removing the tag filter."
                        : "Add a note while listening to an episode.")
                )
            } else {
                List {
                    ForEach(snapshot.groups, id: \.episodeUrl) { group in
                        Section {
                            ForEach(group.annotations, id: \.annotationId) { annotation in
                                noteRow(annotation, isLimitParked: limitParkedEpisodes.contains(annotation.episodeUrl))
                            }
                            .onDelete { indexSet in
                                for idx in indexSet {
                                    deleteNote(group.annotations[idx])
                                }
                            }
                        } header: {
                            HStack(spacing: 8) {
                                if let artUrl = group.artUrl {
                                    CachedAsyncImage(url: URL(string: artUrl)) { image in
                                        image.resizable().aspectRatio(contentMode: .fill)
                                    } placeholder: {
                                        RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                                    }
                                    .frame(width: 24, height: 24)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                }

                                VStack(alignment: .leading, spacing: 0) {
                                    Text(group.episodeTitle)
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    Text(group.podcastTitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                    if !limitParkedEpisodes.isEmpty {
                        limitNotice
                    }
                }
                .listStyle(.plain)
                .miniPlayerScrollInset()
            }
        }
        #if os(iOS)
        .background(SharePresentationAnchorView(anchor: shareAnchor).allowsHitTesting(false))
        #endif
        .navigationTitle("Notes")
        #if os(iOS)
        .inlineNavigationBarTitle()
        #endif
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Menu {
                    Button {
                        exportMarkdown()
                    } label: {
                        Label("Export Markdown", systemImage: "doc.text")
                    }
                    .disabled(snapshot.annotations.isEmpty)

                    if NotesExportService.canOpenObsidian() || settings.obsidianExportMode == .shareSheet {
                        Button {
                            openInObsidian()
                        } label: {
                            switch settings.obsidianExportMode {
                            case .perEpisode:
                                Label("Export to Obsidian", systemImage: "link")
                            case .dailyNote:
                                Label("Append to Daily Note", systemImage: "calendar")
                            case .shareSheet:
                                Label("Export .md Files", systemImage: "doc.on.doc")
                            }
                        }
                        .disabled(snapshot.annotations.isEmpty)
                    }

                    if isNextcloudProfile {
                        Divider()

                        Button {
                            Task { await syncToNextcloud() }
                        } label: {
                            Label(
                                isSyncingNextcloud ? "Syncing…" : "Sync to Nextcloud",
                                systemImage: "cloud.fill"
                            )
                        }
                        .disabled(snapshot.annotations.isEmpty || isSyncingNextcloud)
                    }
                } label: {
                    if isSyncingNextcloud {
                        ProgressView()
                    } else {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                .accessibilityLabel(String(localized: "a11y.notes.export",
                                           defaultValue: "Export Notes",
                                           comment: "VoiceOver name for the Notes toolbar menu holding Export Markdown, Export to Obsidian and Sync to Nextcloud."))
                .macTooltip(String(localized: "a11y.notes.export", defaultValue: "Export Notes"))
                .disabled(snapshot.annotations.isEmpty && !isSyncingNextcloud)
            }
        }
        .overlay(alignment: .bottom) {
            if let message = nextcloudSyncMessage {
                Text(message)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 16)
                    .motionTransition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityLabel(message)
                    .accessibilityAddTraits(.isStaticText)
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                            withAnimation { nextcloudSyncMessage = nil }
                        }
                    }
            }
        }
        .sheet(item: $editingAnnotation) { annotation in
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
            .environment(podcastManager)
            .environment(playerManager)
            .environment(downloadManager)
            .environment(settings)
            .environment(navigationState)
            .presentationDetents([.medium, .large])
        }
        .fileExport(url: $exportURL)
    }

    // MARK: - Notes limit notice

    /// Says that some notes are not syncing because the account has reached its limit of episodes with synced notes. The
    /// notes stay on this device; deleting every note on an episode makes room for another.
    private var limitNotice: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Label {
                    Text(String(localized: "notes.limit.title",
                                defaultValue: "Some notes aren’t syncing",
                                comment: "Heading of the notice at the end of the Notes list. Shown when the sync account has reached its limit of episodes with synced notes, so some notes are kept only on this device. The paragraph under it is notes.limit.body."))
                } icon: {
                    Image(systemName: "exclamationmark.icloud")
                        .accessibilityHidden(true)
                }
                .font(.footnote.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                Text(String(localized: "notes.limit.body",
                            defaultValue: "Your account has reached its limit of episodes with synced notes, so notes on some episodes are saved only on this device. Deleting all the notes on an episode makes room for another.",
                            comment: "Paragraph under the 'Some notes aren’t syncing' heading in Notes. An 'episode with synced notes' is an episode that has at least one note on the sync server; the account can hold notes on only so many (100). Deleting every note on one episode frees its place for another episode. Plain, calm tone; no technical terms."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Nothing to undo: a skipped write still marks the note deleted in this context, so the row
    /// stays hidden and the pending change commits on the next successful save. The service logs the skip.
    private func deleteNote(_ annotation: Annotation) {
        _ = annotationService.deleteAnnotation(id: annotation.annotationId)
    }

    // MARK: - Note Row

    @ViewBuilder
    private func noteRow(_ annotation: Annotation, isLimitParked: Bool) -> some View {
        Button {
            editingAnnotation = annotation
        } label: {
            HStack(alignment: .top, spacing: 10) {
                // Color dot
                if let colorName = annotation.color {
                    Circle()
                        .fill(colorForName(colorName))
                        .frame(width: 8, height: 8)
                        .padding(.top, 5)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(annotation.noteText)
                        .font(.subheadline)
                        .lineLimit(3)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 8) {
                        Text(formatTime(annotation.timestampSec))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)

                        if differentiateWithoutColor, !colorName(of: annotation).isEmpty {
                            Text(colorName(of: annotation))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        if !annotation.tags.isEmpty {
                            Text(annotation.tags.map { "#\($0)" }.joined(separator: " "))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }

                        if annotation.isDirty {
                            unsyncedIcon(isLimitParked: isLimitParked)
                        }
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Note at \(formatTime(annotation.timestampSec)): \(annotation.noteText)")
        .accessibilityValue(NotesRowAccessibility.value(colorName: spokenColorName(of: annotation), isDirty: annotation.isDirty, isLimitParked: isLimitParked))
        .contextMenu {
            Button { share(annotation) } label: { Label("Share Note", systemImage: "square.and.arrow.up") }
            #if os(macOS)
            // Swipe-to-delete is the only other way, and a Mac has no swipe on a list row: right-click,
            // or touch and hold on a touch display, opens this.
            Button(role: .destructive) {
                deleteNote(annotation)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            #endif
        }
        .accessibilityAction(named: Text("Share Note")) { share(annotation) }
        #if os(macOS)
        .accessibilityAction(named: "Delete") {
            deleteNote(annotation)
        }
        #endif
    }

    /// Opens the share sheet for a note: its text and quote, with a link that opens the episode at the note's moment. The
    /// request is built here, on the main actor, because it reads the note.
    private func share(_ annotation: Annotation) {
        let request = NoteShareRequest(annotation: annotation)
        Task { @MainActor in
            let outcome = await ShareLinkBuilder.shared.makeNoteItems(for: request)
            #if os(iOS)
            SharePresenter.present(outcome, from: shareAnchor)
            #else
            SharePresenter.present(outcome)
            #endif
        }
    }

    /// The icon on a note that has not reached the server. A note the server refused for the account's episode limit is
    /// not waiting for the next sync: it stays on this device until a delete makes room, and its icon says so. The icon is
    /// hidden from VoiceOver because the row's `Button` carries its own label, which replaces what its children say: the row's
    /// accessibility value (`NotesRowAccessibility`) says the same thing aloud.
    @ViewBuilder
    private func unsyncedIcon(isLimitParked: Bool) -> some View {
        if isLimitParked {
            Image(systemName: "exclamationmark.icloud")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
    }

    // MARK: - Tag Pill

    private func tagPill(label: String, tag: String?) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                selectedTag = tag
            }
        } label: {
            Text(label)
                .font(.subheadline.weight(selectedTag == tag ? .bold : .regular))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    selectedTag == tag
                        ? Color.accentColor.opacity(0.15)
                        : Color.gray.opacity(0.1)
                )
                .foregroundColor(selectedTag == tag ? ContrastPreference.chipText(.accentColor, contrast: contrast) : .primary)
                .clipShape(Capsule())
        }
        .accessibilityLabel(tag == nil ? "All notes" : "Filter by tag \(label)")
        .accessibilityAddTraits(selectedTag == tag ? .isSelected : [])
    }

    // MARK: - Export

    private func exportMarkdown() {
        let markdown = NotesExportService.exportAsMarkdown(annotations: annotations)
        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent("yourpods_notes.md")
        do {
            try markdown.write(to: fileURL, atomically: true, encoding: .utf8)
            exportURL = fileURL
        } catch {
            // Silently fail
        }
    }

    private func openInObsidian() {
        let vaultName = settings.obsidianVaultName.isEmpty ? "YourPods" : settings.obsidianVaultName

        switch NotesObsidianExport.action(for: annotations, mode: settings.obsidianExportMode, vaultName: vaultName) {
        case .open(let url):
            #if os(iOS)
            UIApplication.shared.open(url)
            #else
            NSWorkspace.shared.open(url)
            #endif

        case .shareFiles(let files):
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("YourPodsNotes", isDirectory: true)
            do {
                exportURL = try NotesFileBundle.shareableURL(for: files, in: directory)
            } catch {
                Logger(subsystem: "com.yourpods", category: "notes")
                    .error("Notes export could not be prepared: \(error.localizedDescription, privacy: .public)")
            }

        case .nothing:
            break
        }
    }

    // MARK: - Nextcloud Sync

    /// Whether the active profile is a Nextcloud/gPodder type (not gpodder.net, not YourPods Pro).
    private var isNextcloudProfile: Bool {
        settings.activeProfile?.profileType == .gpodder
    }

    private func syncToNextcloud() async {
        guard let profile = settings.activeProfile,
              profile.profileType == .gpodder,
              let baseUrl = profile.baseUrl,
              let username = profile.username,
              let password = KeychainHelper.shared.password(forProfileId: profile.id) else {
            withAnimation { nextcloudSyncMessage = "❌ Nextcloud credentials not found" }
            return
        }

        isSyncingNextcloud = true
        // Every note, whatever tag pill is selected: each service rebuilds an episode's whole remote copy from what it is
        // given, so the filtered list would drop every untagged note from the server.
        let everyNote = annotationService.getAllAnnotations()

        switch settings.nextcloudNotesMode {
        case .webdav:
            let folder = settings.nextcloudNotesFolder
            // `ledgerProfileId` defaults to nil, and nil means "no ledger": upload
            // everything, record nothing. Without it this button re-uploaded every note
            // the user has ever written and left the digest map untouched, so the next
            // background cycle had no record either and uploaded them all over again.
            let result = await NextcloudNotesService.syncToNextcloud(
                annotations: everyNote,
                baseUrl: baseUrl,
                username: username,
                password: password,
                folder: folder,
                ledgerProfileId: profile.id
            )
            isSyncingNextcloud = false

            // Skipped notes are in sync, not un-synced — counting only `uploaded` would
            // report "✅ Synced 0 episodes" on the common case where nothing changed.
            let synced = result.uploaded + result.skipped
            withAnimation {
                if result.failed == 0 {
                    nextcloudSyncMessage = String(localized: "notes.sync.nextcloud.success",
                                                  defaultValue: "✅ Synced \(synced) episodes to Nextcloud",
                                                  comment: "Confirmation after exporting notes to Nextcloud. Plural variations live in the catalog.")
                } else {
                    nextcloudSyncMessage = String(localized: "notes.sync.partialFailure",
                                                  defaultValue: "⚠️ \(synced) synced, \(result.failed) failed",
                                                  comment: "Result when some note exports failed. First argument is the success count, second the failure count.")
                }
            }

        case .notesApi:
            let result = await NextcloudNotesAPIService.syncToNextcloud(
                annotations: everyNote,
                baseUrl: baseUrl,
                username: username,
                password: password,
                ledgerProfileId: profile.id
            )
            isSyncingNextcloud = false

            withAnimation {
                let total = result.created + result.updated + result.skipped
                if result.failed == 0 {
                    nextcloudSyncMessage = String(localized: "notes.sync.notesApi.success",
                                                  defaultValue: "✅ Synced \(total) episodes to Nextcloud Notes",
                                                  comment: "Confirmation after syncing notes through the Nextcloud Notes API. Plural variations live in the catalog.")
                } else {
                    nextcloudSyncMessage = String(localized: "notes.sync.partialFailure",
                                                  defaultValue: "⚠️ \(total) synced, \(result.failed) failed",
                                                  comment: "Result when some note exports failed. First argument is the success count, second the failure count.")
                }
            }
        }
    }

    // MARK: - Helpers

    /// The spoken name of a note's colour, or "" for a note with none.
    private func colorName(of annotation: Annotation) -> String {
        annotation.color.map { AddEditNoteSheet.colorLabel(for: $0) } ?? ""
    }

    /// The note's colour as VoiceOver says it after the row's label: its name, which is also drawn as text for people who
    /// differentiate without colour.
    private func spokenColorName(of annotation: Annotation) -> String {
        return colorName(of: annotation)
    }

    private func colorForName(_ name: String) -> Color {
        switch name {
        case "blue": return .blue
        case "green": return .green
        case "purple": return .purple
        case "yellow": return .yellow
        case "red": return .red
        default: return .gray
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        DurationFormatting.timestamp(seconds)
    }
}

// MARK: - One read of the notes per render

/// Everything the Notes screen shows, from one read of the notes.
///
/// The body used to ask the service for the notes about eight times per render (the tag bar twice, the empty
/// check, the groups, four toolbar items), each a sorted fetch that materialised every note on the main
/// context. The tags come from the whole set and the visible notes are that set filtered, so one read serves all.
struct NotesViewSnapshot {
    typealias Group = (episodeUrl: String, episodeTitle: String, podcastTitle: String, artUrl: String?, annotations: [Annotation])
    /// The notes in view: every note, or those carrying the selected tag.
    let annotations: [Annotation]
    let tags: [String]
    /// By episode, the one edited most recently first; each episode's notes in playback order.
    let groups: [Group]

    static func make(selectedTag: String?, fetchAll: () -> [Annotation]) -> NotesViewSnapshot {
        let all = fetchAll()
        let visible = selectedTag.map { tag in all.filter { $0.tags.contains(tag) } } ?? all
        let grouped = Dictionary(grouping: visible) { $0.episodeUrl }
        let groups = grouped.map { url, notes -> (group: Group, latest: Date) in
            let sorted = notes.sorted { $0.timestampSec < $1.timestampSec }
            let first = sorted.first
            let group: Group = (episodeUrl: url, episodeTitle: first?.episodeTitle ?? url, podcastTitle: first?.podcastTitle ?? "",
                                artUrl: first?.artUrl, annotations: sorted)
            return (group, notes.map(\.updatedAt).max() ?? .distantPast)
        }
        .sorted { $0.latest > $1.latest }
        .map(\.group)
        return NotesViewSnapshot(annotations: visible, tags: Set(all.flatMap(\.tags)).sorted(), groups: groups)
    }
}

// MARK: - What VoiceOver reads after a note row's label

/// The accessibility value of a note row: its colour, then whether the note has reached the server.
///
/// The row is a `Button` with its own accessibility label, and a label set on a button replaces what its children say, so an
/// icon inside it is never spoken. The sync state is the button's value instead. A note on an episode the server refused for
/// the account's episode limit says so, since "not synced" would suggest the next sync will take it.
enum NotesRowAccessibility {
    /// - Parameters:
    ///   - colorName: the note's colour as spoken, or "" for none.
    ///   - isDirty: the note has a change the server does not have.
    ///   - isLimitParked: the note's episode is parked for the episode limit. Read only for a note that is dirty.
    static func value(colorName: String, isDirty: Bool, isLimitParked: Bool) -> String {
        var spoken: [String] = []
        if !colorName.isEmpty { spoken.append(colorName) }
        if isDirty {
            spoken.append(isLimitParked
                ? String(localized: "a11y.notes.limitParked",
                         defaultValue: "Not synced: notes limit reached",
                         comment: "VoiceOver label for the small cloud icon on a note row, meaning that note was not uploaded because the account has reached its limit of episodes with synced notes, so it exists only on this device. Heard, not read.")
                : String(localized: "Not synced",
                         comment: "VoiceOver value of a note row with local changes not yet uploaded to the sync server. Heard, not read."))
        }
        return spoken.joined(separator: ", ")
    }
}

// MARK: - Annotation Identifiable Conformance (for sheet(item:))

extension Annotation: Identifiable {
    public var id: String { annotationId }
}

// MARK: - What the export menu does with the notes in view

/// What the Obsidian / file items of the export menu do with the notes in view.
enum NotesExportAction {
    case open(URL)
    case shareFiles([NotesExportService.ExportedNoteFile])
    case nothing
}

enum NotesObsidianExport {
    /// `obsidian://new` and the daily-note append each carry ONE episode's note, and the per-episode URI sets
    /// `overwrite=true`. Handed the notes of several episodes, the builders took the path from the newest note and
    /// the heading from the earliest and listed everyone's notes under it, over the listener's correct earlier
    /// export. So with more than one episode in view every mode exports one file per episode instead.
    static func action(for annotations: [Annotation], mode: ObsidianExportMode, vaultName: String) -> NotesExportAction {
        let live = annotations.filter { !$0.isSoftDeleted }
        guard !live.isEmpty else { return .nothing }
        let singleEpisode = Set(live.map(\.episodeUrl)).count == 1
        switch mode {
        case .perEpisode where singleEpisode:
            return NotesExportService.obsidianPerEpisodeURI(notes: live, vaultName: vaultName).map(NotesExportAction.open) ?? .nothing
        case .dailyNote where singleEpisode:
            return NotesExportService.obsidianDailyNoteURI(notes: live, vaultName: vaultName).map(NotesExportAction.open) ?? .nothing
        case .perEpisode, .dailyNote, .shareSheet:
            let files = NotesExportService.exportPerEpisodeFiles(annotations: live)
            return files.isEmpty ? .nothing : .shareFiles(files)
        }
    }
}

enum NotesFileBundle {
    /// One URL for the share sheet or the save panel: the file itself for one episode, an archive of every file for
    /// several. "Export .md Files" wrote and shared only the first episode's file, so a backup of ten episodes held one.
    /// Two episodes with the same title keep separate files (`Name.md`, `Name 2.md`).
    static func shareableURL(for files: [NotesExportService.ExportedNoteFile], in directory: URL) throws -> URL? {
        guard !files.isEmpty else { return nil }
        let fileManager = FileManager.default
        let session = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = session.appendingPathComponent("YourPods Notes", isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        var taken: Set<String> = []
        var written: [URL] = []
        for file in files {
            let url = folder.appendingPathComponent(uniqueName(file.filename, taken: &taken))
            try file.content.write(to: url, atomically: true, encoding: .utf8)
            written.append(url)
        }
        if written.count == 1 { return written[0] }
        let archive = session.appendingPathComponent("YourPods Notes.zip")
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordinationError) { zipped in
            do { try fileManager.copyItem(at: zipped, to: archive) } catch { copyError = error }
        }
        if let error = coordinationError ?? copyError { throw error }
        return archive
    }

    private static func uniqueName(_ name: String, taken: inout Set<String>) -> String {
        var candidate = name
        var number = 2
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        while taken.contains(candidate.lowercased()) {
            candidate = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
            number += 1
        }
        taken.insert(candidate.lowercased())
        return candidate
    }
}
