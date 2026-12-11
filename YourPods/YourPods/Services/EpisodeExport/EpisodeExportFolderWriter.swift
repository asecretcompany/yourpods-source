// YourPods/YourPods/Services/EpisodeExport/EpisodeExportFolderWriter.swift
import Foundation
import os

/// The Save to Folder write: `YourPods/<Podcast>/<Episode>.md` under a folder the caller
/// already holds access to. Pure file work; run it off the main actor.
enum EpisodeExportFolderWriter {
    private static let logger = Logger(subsystem: "com.yourpods", category: "export")

    static let rootFolderName = "YourPods"

    /// Writes `markdown` to `YourPods/<Podcast>/<first free name>.md` under `folder` and returns the file's URL.
    ///
    /// Nothing is overwritten: the first free name is chosen from the folder's listing (case-insensitive on the NFC form),
    /// the bytes go to a hidden temporary sibling, and `FileManager.moveItem` puts them in place, which throws when the
    /// destination exists. All of it runs inside one `NSFileCoordinator` writing coordination on the podcast folder,
    /// because the folder may be iCloud Drive or another app's container. A failure leaves no partial file.
    ///
    /// - Throws: `EpisodeExportError.folderUnavailable` when `folder` is not an existing directory,
    ///   `EpisodeExportError.writeFailed` for anything else.
    static func write(markdown: String, podcast: String, episode: String, into folder: URL) throws -> URL {
        try write(markdown: markdown, podcast: podcast, episode: episode, into: folder) { source, destination in
            try FileManager.default.moveItem(at: source, to: destination)
        }
    }

    /// `write(markdown:podcast:episode:into:)` with the final move injected, so a test can fail it or race it.
    static func write(markdown: String, podcast: String, episode: String, into folder: URL,
                      move: (URL, URL) throws -> Void) throws -> URL {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            logger.error("⟦EXPORT⟧ the export folder is not an existing directory")
            throw EpisodeExportError.folderUnavailable
        }
        let podcastFolder = folder
            .appendingPathComponent(rootFolderName, isDirectory: true)
            .appendingPathComponent(EpisodeNoteText.sanitize(podcast, fallback: EpisodeNoteText.podcastFallback), isDirectory: true)
        let stem = EpisodeNoteText.sanitize(episode, fallback: EpisodeNoteText.episodeFallback)

        var outcome: Result<URL, any Error>?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: podcastFolder, options: [], error: &coordinationError) { coordinated in
            outcome = Result { try place(markdown, stem: stem, in: coordinated, move: move) }
        }
        if let coordinationError {
            logger.error("⟦EXPORT⟧ file coordination on the podcast folder failed: \(coordinationError.localizedDescription, privacy: .public)")
            throw EpisodeExportError.writeFailed(underlying: coordinationError)
        }
        switch outcome {
        case .success(let url)?:
            return url
        case .failure(let error)?:
            throw error as? EpisodeExportError ?? EpisodeExportError.writeFailed(underlying: error)
        case nil:
            logger.error("⟦EXPORT⟧ file coordination never ran the write")
            throw EpisodeExportError.writeFailed(underlying: CocoaError(.fileWriteUnknown))
        }
    }

    private static func place(_ markdown: String, stem: String, in directory: URL, move: (URL, URL) throws -> Void) throws -> URL {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let listing = try fileManager.contentsOfDirectory(atPath: directory.path)
        var existing = Set(listing)
        // An evicted iCloud file is listed as `.<name>.icloud` (matching `^\.(.+)\.icloud$`), and the name it stands for is taken: a
        // fresh file of that name would reach the sync as a second version of it, an iCloud conflict copy. Our own temporaries
        // (`.<UUID>.yourpods-export`) also start with a dot but do not end in `.icloud`, so they are not mapped.
        for entry in listing where entry.hasPrefix(".") && entry.hasSuffix(".icloud") && entry.count > ".icloud".count + 1 {
            existing.insert(String(entry.dropFirst().dropLast(".icloud".count)))
        }
        let destination = directory.appendingPathComponent(EpisodeNoteText.firstFreeName(base: stem, existing: existing), isDirectory: false)
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).yourpods-export", isDirectory: false)
        do {
            try Data(markdown.utf8).write(to: temporary)
            try move(temporary, destination)
        } catch {
            do {
                try fileManager.removeItem(at: temporary)
            } catch CocoaError.fileNoSuchFile {
                // The move had already consumed it.
            } catch {
                logger.error("⟦EXPORT⟧ could not remove a temporary file: \(error.localizedDescription, privacy: .public)")
            }
            throw error
        }
        return destination
    }
}
