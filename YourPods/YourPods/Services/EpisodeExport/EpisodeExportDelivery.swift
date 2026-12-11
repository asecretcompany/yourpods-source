// YourPods/YourPods/Services/EpisodeExport/EpisodeExportDelivery.swift
import Foundation
import os

/// Why an export could not be delivered. The sheet shows one alert for both; the services never
/// localize.
enum EpisodeExportError: Error {
    /// No folder is set, its bookmark no longer resolves, or access to it was denied.
    case folderUnavailable
    /// The folder was reachable but the file could not be written or moved into place.
    case writeFailed(underlying: any Error)
}

/// The Export… route: the note as a temporary file for the shared file export (the share sheet on iOS, the save
/// panel on the Mac). The file name is `EpisodeNoteText.exportFileName`, the shared rule.
enum EpisodeExportDelivery {
    private static let logger = Logger(subsystem: "com.yourpods", category: "export")

    /// Every export's temporary directory starts with this, so cleanup can refuse to touch anything else.
    static let temporaryDirectoryPrefix = "EpisodeExport-"

    // MARK: Temporary file

    /// Writes `markdown` (UTF-8, no BOM) to `<temporaryDirectory>/EpisodeExport-<UUID>/<Podcast> - <Episode>.md`. A directory per
    /// export keeps two exports of the same episode from sharing a name. Pair every call with `removeTemporaryFile(_:)`.
    static func temporaryFile(markdown: String, podcast: String, episode: String) throws -> URL {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent(temporaryDirectoryPrefix + UUID().uuidString, isDirectory: true)
        let url = directory.appendingPathComponent(EpisodeNoteText.exportFileName(podcast: podcast, episode: episode), isDirectory: false)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(markdown.utf8).write(to: url)
        } catch {
            logger.error("⟦EXPORT⟧ could not write the temporary export: \(error.localizedDescription, privacy: .public)")
            try? fileManager.removeItem(at: directory)
            throw EpisodeExportError.writeFailed(underlying: error)
        }
        return url
    }

    /// Removes the export temporaries earlier runs left in `directory`: the direct children whose names start with
    /// `temporaryDirectoryPrefix`, and nothing else. Run once at launch, off the main actor. It is the backstop for a kill, or a
    /// late removal, that left a file behind (the session removes the files it knows about; this removes the rest). It logs and
    /// continues on any failure and returns how many it removed.
    @discardableResult
    static func sweepLeftovers(in directory: URL = FileManager.default.temporaryDirectory) -> Int {
        let fileManager = FileManager.default
        let children: [URL]
        do {
            children = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch {
            logger.error("⟦EXPORT⟧ could not list the temporary directory to sweep export leftovers: \(error.localizedDescription, privacy: .public)")
            return 0
        }
        var removed = 0
        for child in children where child.lastPathComponent.hasPrefix(temporaryDirectoryPrefix) {
            do {
                try fileManager.removeItem(at: child)
                removed += 1
            } catch CocoaError.fileNoSuchFile {
                // Removed meanwhile.
            } catch {
                logger.error("⟦EXPORT⟧ could not remove a leftover export temporary: \(error.localizedDescription, privacy: .public)")
            }
        }
        logger.info("⟦EXPORT⟧ swept \(removed, privacy: .public) leftover export temporary item(s)")
        return removed
    }

    /// Removes a file made by `temporaryFile` and its directory. Safe to call twice, and a no-op for any other URL.
    static func removeTemporaryFile(_ url: URL) {
        let fileManager = FileManager.default
        let directory = url.deletingLastPathComponent()
        let temporary = fileManager.temporaryDirectory.resolvingSymlinksInPath().path
        guard directory.lastPathComponent.hasPrefix(temporaryDirectoryPrefix),
              directory.deletingLastPathComponent().resolvingSymlinksInPath().path == temporary else {
            logger.error("⟦EXPORT⟧ refused to remove a file that is not an export temporary")
            return
        }
        do {
            try fileManager.removeItem(at: directory)
        } catch CocoaError.fileNoSuchFile {
            // Already removed.
        } catch {
            logger.error("⟦EXPORT⟧ could not remove the temporary export: \(error.localizedDescription, privacy: .public)")
        }
    }
}
