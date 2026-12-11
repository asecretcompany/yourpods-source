// YourPods/YourPods/Services/EpisodeExport/EpisodeExportFolderStore.swift
import Foundation
import os

/// Makes and resolves the bookmark behind the export folder. A seam, so the stale and unresolvable paths are testable.
protocol EpisodeExportBookmarking: Sendable {
    func makeBookmark(for folder: URL) throws -> Data
    func resolve(_ bookmark: Data) throws -> (url: URL, isStale: Bool)
}

/// The system's bookmarks. The Mac sandbox needs security-scoped bookmarks (and the
/// `com.apple.security.files.bookmarks.app-scope` entitlement); iOS keeps the folder reachable with default options.
struct SystemFolderBookmarks: EpisodeExportBookmarking {
    let creationOptions: URL.BookmarkCreationOptions
    let resolutionOptions: URL.BookmarkResolutionOptions

    #if os(macOS)
    static let platform = SystemFolderBookmarks(creationOptions: [.withSecurityScope], resolutionOptions: [.withSecurityScope, .withoutUI])
    #else
    static let platform = SystemFolderBookmarks(creationOptions: [], resolutionOptions: [.withoutUI])
    #endif

    func makeBookmark(for folder: URL) throws -> Data {
        try folder.bookmarkData(options: creationOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    func resolve(_ bookmark: Data) throws -> (url: URL, isStale: Bool) {
        var isStale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: resolutionOptions, relativeTo: nil, bookmarkDataIsStale: &isStale)
        return (url, isStale)
    }
}

/// The remembered "Save to Folder" destination: a bookmark and a display name in `SettingsManager`, local
/// only. Value-typed and `Sendable`, so its file work can run off the main actor.
struct EpisodeExportFolderStore: Sendable {
    private static let logger = Logger(subsystem: "com.yourpods", category: "export")

    let settings: SettingsManager
    let bookmarks: any EpisodeExportBookmarking
    /// Whether a resolved folder sits inside the user's Trash. A seam, so the Trash path is testable with the fake bookmarks;
    /// the default is the system check on macOS and "never" on iOS, where a deleted folder moves to Recently Deleted and
    /// iOS reports nothing about it.
    let isInTrash: @Sendable (URL) -> Bool

    init(settings: SettingsManager,
         bookmarks: any EpisodeExportBookmarking = SystemFolderBookmarks.platform,
         isInTrash: @escaping @Sendable (URL) -> Bool = EpisodeExportFolderStore.systemIsInTrash) {
        self.settings = settings
        self.bookmarks = bookmarks
        self.isInTrash = isInTrash
    }

    /// Whether `url` has a path component that is exactly `.Trash` (the user's Trash, `<home>/.Trash/…`) or `.Trashes` (another
    /// volume's, `/Volumes/X/.Trashes/<uid>/…`). A whole-component test, so `.Trash-notes` or `Trash` is not a hit. Pure, and
    /// the same on every platform, so it is table-tested on iOS.
    static func pathIsInTrash(_ url: URL) -> Bool {
        url.standardizedFileURL.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    #if os(macOS)
    /// The Trash test: a `.Trash` or `.Trashes` path component (`pathIsInTrash`), or the system's answer that the Trash
    /// directory of the user's domain contains the folder. The path test comes first because the sandboxed Mac app's
    /// `FileManager` resolves the user-domain Trash to the app container's own `.Trash`, so the relationship test alone never
    /// sees `~/.Trash` or `/Volumes/X/.Trashes/<uid>`. A failed system query counts as "not in the Trash", so an export is
    /// never refused for a reason the system could not state.
    static let systemIsInTrash: @Sendable (URL) -> Bool = { url in
        if pathIsInTrash(url) { return true }
        var relationship = FileManager.URLRelationship.other
        do {
            try FileManager.default.getRelationship(&relationship, of: .trashDirectory, in: .userDomainMask, toItemAt: url)
            return relationship == .contains
        } catch {
            return false
        }
    }
    #else
    static let systemIsInTrash: @Sendable (URL) -> Bool = { _ in false }
    #endif

    /// Whether a folder has been chosen (it may still fail to resolve later).
    var isSet: Bool { settings.episodeExportFolderBookmark != nil }

    /// The chosen folder's name, for Settings and the sheet.
    var displayName: String? { settings.episodeExportFolderName }

    /// Remembers the folder the picker returned. Call it with the `.fileImporter` URL while its access is still granted.
    ///
    /// - Throws: `EpisodeExportError.folderUnavailable` when the system refuses to bookmark the folder; nothing is stored then.
    func save(pickedFolder url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let bookmark: Data
        do {
            bookmark = try bookmarks.makeBookmark(for: url)
        } catch {
            Self.logger.error("⟦EXPORT⟧ could not bookmark the picked folder: \(error.localizedDescription, privacy: .public)")
            throw EpisodeExportError.folderUnavailable
        }
        settings.episodeExportFolderBookmark = bookmark
        settings.episodeExportFolderName = (try? url.resourceValues(forKeys: [.localizedNameKey]).localizedName) ?? url.lastPathComponent
    }

    /// Forgets the folder.
    func clear() {
        settings.episodeExportFolderBookmark = nil
        settings.episodeExportFolderName = nil
    }

    /// Resolves the bookmark, holds security-scoped access to the folder while `body` runs, and releases it afterwards.
    /// A stale bookmark that still resolves is re-created silently. The bookmark is kept when it does not resolve, so the
    /// sheet can say so and offer to choose again.
    ///
    /// The folder's name is read on every resolve and stored when it changed, because a rename usually, but not always,
    /// marks the bookmark stale. A folder that now sits in the Trash (macOS) is refused like a missing one, with the
    /// bookmark kept: a note saved there would be lost when the Trash is emptied.
    ///
    /// - Throws: `EpisodeExportError.folderUnavailable` when nothing is stored, it does not resolve or it is in the Trash; what `body` throws,
    ///   wrapped in `EpisodeExportError.writeFailed` unless it is already an `EpisodeExportError`.
    func withFolder<Output>(_ body: (URL) throws -> Output) throws -> Output {
        guard let bookmark = settings.episodeExportFolderBookmark else {
            Self.logger.debug("⟦EXPORT⟧ no export folder is set")
            throw EpisodeExportError.folderUnavailable
        }
        let resolved: (url: URL, isStale: Bool)
        do {
            resolved = try bookmarks.resolve(bookmark)
        } catch {
            Self.logger.error("⟦EXPORT⟧ the export folder no longer resolves: \(error.localizedDescription, privacy: .public)")
            throw EpisodeExportError.folderUnavailable
        }
        let scoped = resolved.url.startAccessingSecurityScopedResource()
        defer { if scoped { resolved.url.stopAccessingSecurityScopedResource() } }
        if isInTrash(resolved.url) {
            Self.logger.error("⟦EXPORT⟧ the export folder is in the Trash; choose it again")
            throw EpisodeExportError.folderUnavailable
        }
        followRename(of: resolved.url)
        if resolved.isStale { refresh(resolved.url) }
        do {
            return try body(resolved.url)
        } catch let error as EpisodeExportError {
            throw error
        } catch {
            throw EpisodeExportError.writeFailed(underlying: error)
        }
    }

    /// Saves `markdown` into the chosen folder and returns the written file. Blocking file work:
    /// call it from a detached task, never from the main actor.
    func save(markdown: String, podcast: String, episode: String) throws -> URL {
        try withFolder { folder in
            try EpisodeExportFolderWriter.write(markdown: markdown, podcast: podcast, episode: episode, into: folder)
        }
    }

    /// Stores the folder's current display name when it differs from the stored one.
    private func followRename(of folder: URL) {
        let name = (try? folder.resourceValues(forKeys: [.localizedNameKey]).localizedName) ?? folder.lastPathComponent
        if settings.episodeExportFolderName != name {
            settings.episodeExportFolderName = name
            Self.logger.info("⟦EXPORT⟧ the export folder was renamed; the stored name now follows it")
        }
    }

    private func refresh(_ folder: URL) {
        do {
            settings.episodeExportFolderBookmark = try bookmarks.makeBookmark(for: folder)
            Self.logger.info("⟦EXPORT⟧ refreshed a stale export-folder bookmark")
        } catch {
            // The old bookmark still resolved, so keep it and carry on; the next export tries again.
            Self.logger.error("⟦EXPORT⟧ could not refresh a stale bookmark: \(error.localizedDescription, privacy: .public)")
        }
    }
}
