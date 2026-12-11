// YourPods/YourPods/Services/OPMLTransfer.swift
import Foundation
import os

/// OPML export for Settings → Data and the Mac's File menu, and the file test the Mac window's drop uses.
/// Import is `PodcastImporter`'s.
@MainActor
enum OPMLTransfer {
    private static let logger = Logger(subsystem: "com.yourpods", category: "opml")

    /// Whether a URL is a local file that looks like OPML, by its extension. A drop accepts nothing
    /// else: a web link to an .xml feed is not a file, and reading one would block the main thread
    /// on the network.
    nonisolated static func isOPMLFile(_ url: URL) -> Bool {
        url.isFileURL && ["opml", "xml"].contains(url.pathExtension.lowercased())
    }

    /// Groups after an import: the existing groups first, then each imported group whose name is new.
    nonisolated static func mergedGroups(existing: [PodcastGroup], imported: [PodcastGroup]) -> [PodcastGroup] {
        var merged = existing
        for group in imported where !merged.contains(where: { $0.name == group.name }) {
            merged.append(group)
        }
        return merged
    }

    /// Writes the active profile's subscriptions and groups to a temporary `.opml` file, for a
    /// save panel or share sheet. Nil if the file can't be written.
    static func writeExportFile(podcastManager: PodcastManager, settings: SettingsManager) -> URL? {
        let profileId = settings.activeProfileId ?? "global"
        let xml = OPMLService.export(
            podcasts: podcastManager.subscriptions,
            groups: PodcastGroup.loadGroups(forProfileId: profileId),
            profileName: settings.activeProfile?.name
        )
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("yourpods_subscriptions.opml")
        do {
            try xml.write(to: fileURL, atomically: true, encoding: .utf8)
            return fileURL
        } catch {
            logger.error("OPML export: the file could not be written: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }
}
