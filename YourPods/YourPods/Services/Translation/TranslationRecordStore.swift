import Foundation
import OSLog

/// One translation record as this device keeps it, with what the sync step needs to know about it.
struct StoredTranslation: Codable, Sendable, Equatable {
    var schemaVersion = 1
    var record: TranslationRecord
    /// `ServerProfile.id` of the Pro profile this record belongs to. Nil = made with none: it shows under every profile.
    var binding: String?
    /// True until the server has taken this exact `record.updatedAt`.
    var dirty: Bool
    /// The server's drop code from the last push that dropped this record. It is not re-sent until the record changes.
    var dropCode: String? = nil

    /// The key this record is filed under, or nil when it has no feed key or no episode identity.
    var key: TranslationStoreKey? { TranslationStoreKey(binding: binding, record: record) }
}

/// What a stored record is filed under: the binding (or `local`), the feed key, the episode identity, the kind and the language.
struct TranslationStoreKey: Hashable, Sendable {
    private static let log = Logger(subsystem: "com.yourpods", category: "translation")

    /// `[binding ?? "local", feedKey, episodeKey, kind, lang]` joined by newlines.
    let raw: String

    /// Nil when the record names no feed key or no episode: such a record never reaches the disk.
    init?(binding: String?, record: TranslationRecord) {
        // Each nil says which guard fired. Only the guard is logged, never a URL.
        guard let feedKey = UltraFeedKey.key(record.feedUrl) else {
            Self.log.debug("Translation store key skipped: the record's feed URL has no Ultra feed key")
            return nil
        }
        guard let episodeKey = TranslationEpisodeRef.episodeKey(guid: record.guid, enclosureUrl: record.enclosureUrl) else {
            Self.log.debug("Translation store key skipped: the record has neither a GUID nor an enclosure URL")
            return nil
        }
        self.init(binding: binding, feedKey: feedKey, episodeKey: episodeKey, kind: record.kind, lang: record.lang)
    }

    init(binding: String?, feedKey: String, episodeKey: String, kind: TranslationKind, lang: String) {
        raw = [binding ?? "local", feedKey, episodeKey, kind.rawValue, lang].joined(separator: "\n")
    }

    /// The record's file: the hash of `raw`, so no URL or language ever becomes a path.
    var fileName: String { TranslationHashes.sha256Hex(raw) + ".json" }
}

/// Translation records as JSON files, one per key, in the app's own Application Support (never SwiftData, never the app-group
/// container). Nothing is read until the first call, and a write is atomic.
actor TranslationRecordStore {
    private static let log = Logger(subsystem: "com.yourpods", category: "translation")

    private let directory: URL
    private let retryInterval: TimeInterval
    private let maxReadAttempts: Int
    private var index: [String: StoredTranslation] = [:]
    /// True once the directory has been listed (or was found not to exist) and no sealed file is waiting to be read again. Until
    /// then the index may miss records that are on disk, so nothing is compared against it.
    private var isLoaded = false
    /// True once the directory has been listed. The files that could not be read then wait in `unreadable`, with the reads made.
    private var hasListed = false
    private var unreadable: [URL: Int] = [:]
    private var lastReadAttempt = Date.distantPast

    /// `retryInterval` is the least time between two re-reads of files that could not be read, and `maxReadAttempts` the number
    /// of reads after which such a file is given up on (see `loadIfNeeded`).
    init(directory: URL, retryInterval: TimeInterval = 30, maxReadAttempts: Int = 5) {
        self.directory = directory
        self.retryInterval = retryInterval
        self.maxReadAttempts = maxReadAttempts
    }

    /// `Application Support/YourPods/Translations`, not created here. Nil only when Application Support cannot be located.
    static func defaultDirectory() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("YourPods", isDirectory: true)
            .appendingPathComponent("Translations", isDirectory: true)
    }

    /// Every record on disk.
    func all() -> [StoredTranslation] {
        loadIfNeeded()
        return Array(index.values)
    }

    func get(_ key: TranslationStoreKey) -> StoredTranslation? {
        loadIfNeeded()
        return index[key.raw]
    }

    /// Writes the record under its key, whatever is there. A record with no key is logged and not written.
    func put(_ stored: StoredTranslation) throws {
        loadIfNeeded()
        try write(stored)
    }

    /// Compare-and-set: writes `new` only if the record filed under its key is still `old` (`nil` = no record), and says whether
    /// it did. A caller reads a record, decides, then writes in a second step, and another writer can land in between; this
    /// makes the decision and the write one step inside the actor, so the newer record is kept. Nothing is compared while the
    /// directory could not be listed: absent would be a guess.
    func put(_ new: StoredTranslation, ifUnchangedFrom old: StoredTranslation?) throws -> Bool {
        loadIfNeeded()
        guard let key = new.key, isLoaded, index[key.raw] == old else {
            Self.log.debug("Translation store: a record changed since it was read (or could not be compared) — not written")
            return false
        }
        try write(new)
        return true
    }

    /// Deletes the record's file if there is one, whatever the record is.
    func remove(_ key: TranslationStoreKey) throws {
        loadIfNeeded()
        try delete(key)
    }

    /// Compare-and-set for a removal: deletes the record only if it is still `old` (`nil` = no record), and says whether the
    /// store now holds what the caller decided on (so removing what is not there, expecting nothing, is true).
    func remove(_ key: TranslationStoreKey, ifUnchangedFrom old: StoredTranslation?) throws -> Bool {
        loadIfNeeded()
        guard isLoaded, index[key.raw] == old else {
            Self.log.debug("Translation store: a record changed since it was read (or could not be compared) — not removed")
            return false
        }
        try delete(key)
        return true
    }

    private func write(_ stored: StoredTranslation) throws {
        guard let key = stored.key else {
            Self.log.error("Translation store: a record names no feed key or episode — not written")
            return
        }
        let data = try JSONEncoder().encode(stored)
        // Application Support may not exist yet on a fresh install, and an atomic write doesn't create a missing parent.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent(key.fileName), options: .atomic)
        index[key.raw] = stored
    }

    private func delete(_ key: TranslationStoreKey) throws {
        let url = directory.appendingPathComponent(key.fileName)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        index[key.raw] = nil
    }

    /// Builds the index once, from every `*.json` that decodes, has schema version 1 and is filed under its own name. A
    /// listing that fails for any reason but a missing directory leaves the index unloaded, so the next call tries again: a
    /// failure cached for the life of the process would hide records that are on disk.
    ///
    /// A file that cannot be READ is different by the reason. A data-protection error (`isProtectionError`: before first unlock
    /// the file is sealed) leaves the index unloaded, because the file may hold a record that would read as absent. Only the
    /// files that failed are read again, and not before `retryInterval` has passed since the last try, so a burst of calls
    /// costs one read, not one reload each. After `maxReadAttempts` reads a file that is still sealed is given up on, like any
    /// other read error at once: it is skipped for good, as a decode failure is, and the index loads. A later write from
    /// "absent" then replaces the file, which is how a bad one heals.
    private func loadIfNeeded() {
        guard !isLoaded else { return }
        if hasListed {
            guard Date().timeIntervalSince(lastReadAttempt) >= retryInterval else { return }
            for (url, attempts) in unreadable { read(url, attempt: attempts + 1) }
        } else {
            let urls: [URL]
            do {
                urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                Self.log.debug("Translation store: no records directory yet")
                isLoaded = true
                return
            } catch {
                Self.log.error("Translation store: could not list the records directory — will try again: \(error.localizedDescription, privacy: .public)")
                return
            }
            hasListed = true
            for url in urls where url.pathExtension == "json" { read(url, attempt: 1) }
        }
        lastReadAttempt = Date()
        isLoaded = unreadable.isEmpty
    }

    /// Reads one record file into the index. A sealed file with attempts left goes (or stays) in `unreadable`; every other
    /// outcome takes it out.
    private func read(_ url: URL, attempt: Int) {
        let name = url.lastPathComponent
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if Self.isProtectionError(error), attempt < maxReadAttempts {
                unreadable[url] = attempt
                Self.log.error("Translation store: \(name, privacy: .public) is sealed (read \(attempt) of \(self.maxReadAttempts)) — will try again")
            } else {
                unreadable[url] = nil
                Self.log.fault("Translation store: \(name, privacy: .public) could not be read — skipped: \(error.localizedDescription, privacy: .public)")
            }
            return
        }
        unreadable[url] = nil
        guard let stored = try? JSONDecoder().decode(StoredTranslation.self, from: data) else {
            Self.log.error("Translation store: \(name, privacy: .public) is unreadable — skipped")
            return
        }
        guard stored.schemaVersion == 1 else {
            Self.log.error("Translation store: \(name, privacy: .public) has an unknown schema version — skipped")
            return
        }
        guard let key = stored.key, key.fileName == name else {
            Self.log.error("Translation store: \(name, privacy: .public) is not filed under its own name — skipped")
            return
        }
        index[key.raw] = stored
    }

    /// The error a sealed file gives: Cocoa `fileReadNoPermission`, or POSIX `EPERM` / `EACCES` (directly or as the underlying
    /// error). That is the narrowest check that covers data protection before first unlock; a missing file, a directory, an I/O
    /// error or a corrupt volume is not one, and is not worth waiting for.
    static func isProtectionError(_ error: Error) -> Bool {
        let error = error as NSError
        func isPermissionPOSIX(_ error: NSError) -> Bool {
            error.domain == NSPOSIXErrorDomain && (error.code == Int(EPERM) || error.code == Int(EACCES))
        }
        if error.domain == NSCocoaErrorDomain, error.code == CocoaError.fileReadNoPermission.rawValue { return true }
        if isPermissionPOSIX(error) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isPermissionPOSIX(underlying) }
        return false
    }
}
