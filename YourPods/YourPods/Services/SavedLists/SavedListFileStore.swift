import Foundation
import OSLog

/// Saved lists as JSON files, one per list (`<id>.json`), in a directory the caller names (production: the app's
/// own `Application Support/YourPods/Lists`, never SwiftData and never the app-group container). Nothing is created
/// until the first write, and a write is atomic.
///
/// The store keeps no cache: `SavedListLibrary` holds the lists in memory and is the only writer. A file this store
/// cannot read is logged and skipped, and is never deleted or rewritten by a read: it may be a list written by a
/// newer build.
actor SavedListFileStore {
    private static let log = Logger(subsystem: "com.yourpods", category: "lists")

    /// The characters a list id may have to become a file name. A lowercase UUID passes; anything that could name a
    /// path (`/`, `..`, U+0000) does not, because a server's ids are not trusted to be UUIDs.
    private static let idCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
    private static let maxIdLength = 128

    private let directory: URL
    private let readFile: @Sendable (URL) throws -> Data

    /// `readFile` is how a list file's bytes are read: the real read by default. Tests pass one that fails, to
    /// stand in for a file the system has sealed.
    init(directory: URL, readFile: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }) {
        self.directory = directory
        self.readFile = readFile
    }

    /// The production directory, `Application Support/YourPods/Lists` in the app's own container; nil when the system
    /// gives no Application Support directory.
    static func defaultDirectory() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("YourPods", isDirectory: true)
            .appendingPathComponent("Lists", isDirectory: true)
    }

    /// Every list on disk, in no particular order. A file that cannot be read or does not decode, or that is not
    /// filed under its own list's name, is logged and skipped (and kept), except for a data-protection error. A
    /// directory that does not exist yet is a successful, empty read.
    /// - Throws: the error from listing the directory when it exists but cannot be listed (a damaged directory, or
    ///   a parent that is not a directory), or the first data-protection error from reading a file
    ///   (`TranslationRecordStore.isProtectionError`: before first unlock the file is sealed, so it would read as an
    ///   absent list). Either is a failed read, not an empty store: the caller must not treat it as "no lists", and
    ///   can try again later.
    func loadAll() throws -> [SavedList] {
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            Self.log.debug("Saved lists: no lists directory yet")
            return []
        }
        var lists: [SavedList] = []
        for url in urls where url.pathExtension == "json" {
            let name = url.lastPathComponent
            let data: Data
            do {
                data = try readFile(url)
            } catch {
                if TranslationRecordStore.isProtectionError(error) {
                    Self.log.error("Saved lists: \(name, privacy: .public) is sealed, so the lists are not loaded yet: \(error.localizedDescription, privacy: .public)")
                    throw error
                }
                Self.log.error("Saved lists: \(name, privacy: .public) could not be read: skipped, kept. \(error.localizedDescription, privacy: .public)")
                continue
            }
            do {
                let list = try JSONDecoder().decode(SavedList.self, from: data)
                guard Self.fileName(for: list.id) == name else {
                    Self.log.error("Saved lists: \(name, privacy: .public) is not filed under its own list's name: skipped, kept")
                    continue
                }
                lists.append(list)
            } catch {
                Self.log.error("Saved lists: \(name, privacy: .public) is unreadable: skipped, kept. \(error.localizedDescription, privacy: .public)")
            }
        }
        return lists
    }

    /// Writes the list to `<id>.json`, atomically, creating the directory when it is not there yet. Throws when the
    /// id cannot be a file name or the write fails.
    func write(_ list: SavedList) throws {
        guard let name = Self.fileName(for: list.id) else {
            Self.log.error("Saved lists: a list id is not a safe file name: not written")
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(list)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent(name), options: .atomic)
    }

    /// Deletes the list's file if there is one. A failure is logged and not thrown: there is nothing a caller can do.
    func remove(id: String) {
        guard let name = Self.fileName(for: id) else {
            Self.log.error("Saved lists: a list id is not a safe file name: nothing removed")
            return
        }
        let url = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            Self.log.error("Saved lists: could not remove \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// `<id>.json`, or nil when the id is empty, too long or holds a character that is not safe in a file name.
    private static func fileName(for id: String) -> String? {
        guard !id.isEmpty, id.count <= maxIdLength,
              id.unicodeScalars.allSatisfy({ idCharacters.contains($0) }) else { return nil }
        return id + ".json"
    }
}
