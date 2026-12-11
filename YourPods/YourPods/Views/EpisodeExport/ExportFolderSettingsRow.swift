// YourPods/YourPods/Views/EpisodeExport/ExportFolderSettingsRow.swift
import SwiftUI
import UniformTypeIdentifiers
import os

/// Settings › Sync & Account › Notes: the folder "Save to Folder" writes into. It shows the
/// folder's name or "Not set", with Choose Folder… (which also changes it) and Remove.
///
/// The picker is attached to the Choose Folder… button, not to the Settings form, which already carries the
/// OPML importer: SwiftUI shows one file panel per view. The bookmark itself is made and kept by
/// `EpisodeExportFolderStore`; this row never touches a security-scoped URL. The name shown is read from
/// `SettingsManager` on every render, never copied into this row's state, so a refreshed bookmark's name shows.
struct ExportFolderSettingsRow: View {
    private static let log = Logger(subsystem: "com.yourpods", category: "export")

    @Environment(SettingsManager.self) private var settings
    @State private var isChoosing = false
    @State private var isSaving = false
    @State private var pickFailed = false

    // MARK: - Words

    static var title: String {
        String(localized: "export.settings.folder", defaultValue: "Export Folder",
               comment: "Settings row naming the folder where exported episode notes are saved, for example an Obsidian vault.")
    }

    /// The value shown beside the title: the folder's name, or "Not set" when there is none.
    static func displayName(_ folderName: String?) -> String {
        let name = folderName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else {
            return String(localized: "export.settings.notSet", defaultValue: "Not set",
                          comment: "Value of the Export Folder settings row before a folder has been chosen.")
        }
        return name
    }

    static var footer: String {
        String(localized: "export.settings.footer",
               defaultValue: "Saved episodes go into a YourPods folder inside this one. Choose your Obsidian vault to see them in Obsidian.",
               comment: "Footer under the Notes settings. 'Obsidian' is a product name: keep it untranslated. 'YourPods' is the name of the folder the app creates, also untranslated.")
    }

    /// Shown under the row when the store refused the chosen folder, so nothing was kept.
    private static var pickFailedText: String {
        String(localized: "export.settings.pickFailed", defaultValue: "Couldn’t use that folder. Choose another one.",
               comment: "Shown under the Export Folder row when the chosen folder could not be kept.")
    }

    // MARK: - Body

    var body: some View {
        let store = EpisodeExportFolderStore(settings: settings)

        // LabeledContent speaks as one element: "Export Folder, <name or Not set>".
        LabeledContent(Self.title) {
            Text(Self.displayName(store.displayName))
        }

        Button(EpisodeExportCopy.chooseFolderButton) { isChoosing = true }
            .disabled(isSaving)
            .accessibilityHint(String(localized: "export.a11y.chooseFolder.hint",
                                      defaultValue: "Opens a folder picker. Choose your Obsidian vault to see saved episodes in Obsidian.",
                                      comment: "VoiceOver hint of the Choose Folder… button. Obsidian is a product name: keep it."))
            .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                handlePick(result, store: store)
            }

        if store.isSet {
            Button("Remove") {
                pickFailed = false
                store.clear()
            }
            .disabled(isSaving)
            .accessibilityLabel(String(localized: "export.a11y.removeFolder", defaultValue: "Remove export folder",
                                       comment: "VoiceOver label of the Remove button in the Export Folder settings row. It stops saving to the folder."))
        }

        if pickFailed {
            Text(Self.pickFailedText)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func handlePick(_ result: Result<[URL], Error>, store: EpisodeExportFolderStore) {
        switch result {
        case .failure(let error):
            guard EpisodeExportFolderPick.isFailure(error) else {
                Self.log.debug("⟦EXPORT⟧ the folder picker was cancelled")
                return
            }
            Self.log.error("⟦EXPORT⟧ the folder picker failed: \(error.localizedDescription, privacy: .public)")
            reportPickFailed()
        case .success(let urls):
            guard let picked = urls.first, !isSaving else {
                Self.log.debug("⟦EXPORT⟧ the folder pick was ignored: no folder returned, or one is being kept")
                return
            }
            isSaving = true
            pickFailed = false
            // The store's bookmarking is file-provider IPC: off the main actor, and back on it only for the UI.
            // The picker's URL keeps its access across the hop, and `save(pickedFolder:)` starts and stops its own.
            Task {
                defer { isSaving = false }
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try store.save(pickedFolder: picked)
                    }.value
                } catch {
                    Self.log.error("⟦EXPORT⟧ the chosen folder could not be kept: \(error.localizedDescription, privacy: .public)")
                    reportPickFailed()
                }
            }
        }
    }

    private func reportPickFailed() {
        pickFailed = true
        AccessibilityNotification.Announcement(Self.pickFailedText).post()
    }
}
