import Foundation
import CryptoKit
import Darwin
import os

/// Persistent source context is independent of P3's network request URL and never contains headers.
struct DownloadTaskSourceContext: Codable, Equatable, Sendable {
    let guid: String
    let podcastURL: String?
    let originalAudioURL: String?
    var isUserRequestedReplacement: Bool = false
    var transferID: UUID?

    private enum CodingKeys: String, CodingKey {
        case guid, podcastURL, originalAudioURL, isUserRequestedReplacement, transferID
    }

    init(guid: String, podcastURL: String?, originalAudioURL: String?, isUserRequestedReplacement: Bool = false, transferID: UUID? = nil) {
        self.guid = guid
        self.podcastURL = podcastURL
        self.originalAudioURL = originalAudioURL
        self.isUserRequestedReplacement = isUserRequestedReplacement
        self.transferID = transferID
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guid = try values.decode(String.self, forKey: .guid)
        transferID = try values.decodeIfPresent(UUID.self, forKey: .transferID)
        podcastURL = try values.decodeIfPresent(String.self, forKey: .podcastURL)
        originalAudioURL = try values.decodeIfPresent(String.self, forKey: .originalAudioURL)
        isUserRequestedReplacement = try values.decodeIfPresent(Bool.self, forKey: .isUserRequestedReplacement) ?? false
        guard !guid.isEmpty else { throw DownloadSourceMetadataStore.MutationError.invalidContext }
    }

    func taskDescription() throws -> String { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) }
    static func decodeTaskDescription(_ description: String) throws -> Self {
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DownloadSourceMetadataStore.MutationError.invalidContext }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") || trimmed.hasPrefix("\"") {
            return try JSONDecoder().decode(Self.self, from: Data(trimmed.utf8))
        }
        return Self(guid: description, podcastURL: nil, originalAudioURL: nil)
    }
}

/// The Downloads directory holds re-downloadable audio and the maps that describe it, so it stays out of iCloud and
/// device backups: a heavy listener's downloads would fill the backup quota, fail the backup and be restored before
/// the app could be used. The flag is stored on the directory and covers everything inside it.
enum DownloadsDirectory {
    /// Creates `directory` if it is missing and keeps it, and what is in it, out of backups. Checked every time, so a
    /// directory an older build created picks the flag up too. Failing to set the flag is logged, never fatal: the
    /// downloads still work.
    static func createExcludedFromBackup(at directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A fresh URL: a `URL` caches resource values, and one that was read before the directory was removed and
        // created again would report the old directory's flag.
        var url = URL(fileURLWithPath: directory.path, isDirectory: true)
        do {
            if try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true { return }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        } catch {
            Logger(subsystem: "com.yourpods", category: "DownloadManager")
                .error("Could not exclude the Downloads directory from backup: \(error.localizedDescription)")
        }
    }
}

/// Shared off-main owner for provenance and app-owned audio mutations.
/// Lease order is source GUID, then maps. Reads inside a source lease never reacquire it.
actor DownloadSourceMetadataStore {
    enum MutationPhase: Sendable, CaseIterable, Equatable {
        case validated, backedUp, audioInstalled, sourcesWritten, manifestWritten
    }
    enum MutationError: Error {
        case invalidContext, invalidFile, alreadyDownloaded, sourceConflict, unsafePath, rejectedResponse
        /// The only rollback copy is retained for recovery. Never hide this behind the original error.
        case rollbackFailed(backup: URL?)
    }
    typealias MutationHook = @Sendable (MutationPhase) async throws -> Void

    private let directory: URL
    nonisolated let completedRecovery: CompletedDownloadRecovery
    private let fileAccess: any TranscriptFileAccess
    private let mutationHook: MutationHook?
    // Tests may park immediately before the atomic accepted-request owner write.
    let acceptanceWillCommit: (@Sendable (DownloadAcceptancePayload) async throws -> Void)?
    // Tests may park a captured terminal receipt while an explicit permission change commits.
    let settlementWillCommit: (@Sendable (DownloadRequestReceipt) async throws -> Void)?
    /// Names this process's own staging, backup and restore files. Launch repair sweeps those an earlier process
    /// left behind, and this token is how it tells them apart without any state shared with the delegate (which
    /// stages synchronously on the main actor, possibly before repair has run). It starts with a letter that no
    /// UUID prefix has, so it cannot match the un-tokened names older builds wrote.
    nonisolated let stagingToken = "p" + String(UUID().uuidString.prefix(8)).lowercased()
    private let sourceLeases = DownloadSourceLeaseQueue()
    private let mapLease = DownloadSourceLeaseQueue()
    private let logger = Logger(subsystem: "com.yourpods", category: "DownloadManager")
    private var manifestURL: URL { directory.appendingPathComponent("_manifest.json") }
    private var sourcesURL: URL { directory.appendingPathComponent("_transcript_sources.json") }
    private var recordsURL: URL { directory.appendingPathComponent("_download_records.json") }

    init(directory: URL, fileAccess: any TranscriptFileAccess = SystemTranscriptFileAccess(),
         mutationHook: MutationHook? = nil,
         acceptanceWillCommit: (@Sendable (DownloadAcceptancePayload) async throws -> Void)? = nil,
         recoveryHook: CompletedDownloadRecovery.Hook? = nil,
         settlementWillCommit: (@Sendable (DownloadRequestReceipt) async throws -> Void)? = nil) {
        self.directory = directory
        self.completedRecovery = CompletedDownloadRecovery(directory: directory, hook: recoveryHook)
        self.fileAccess = fileAccess
        self.mutationHook = mutationHook
        self.acceptanceWillCommit = acceptanceWillCommit
        self.settlementWillCommit = settlementWillCommit
    }

    /// This read does not claim a lease: the final compare-and-save caller already owns one.
    func verifiedIdentity(guid: String, fileURL: URL) async throws -> DownloadSourceIdentity? {
        try Task.checkCancellation()
        let sources = try await readSourcesForVerification()
        guard let row = sources[guid], !row.podcastURL.isEmpty, !row.originalAudioURL.isEmpty,
              let fingerprint = try? fingerprint(fileURL),
              row.fileSizeBytes == fingerprint.size,
              row.fileModificationTimeMilliseconds == fingerprint.milliseconds else { return nil }
        try Task.checkCancellation()
        return row
    }

    func withSourceLease<T: Sendable>(guid: String, operation: @Sendable () async throws -> T) async throws -> T {
        let token = try await sourceLeases.acquire(guid)
        do {
            try Task.checkCancellation()
            let result = try await operation()
            // The operation owns its commit boundary. Once it returns success, cancellation
            // during lease release cannot turn an irreversible commit into a reported failure.
            await sourceLeases.release(guid, token: token)
            return result
        } catch {
            await sourceLeases.release(guid, token: token)
            throw error
        }
    }

    private func withMaps<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        let token = try await mapLease.acquire("maps")
        do {
            try Task.checkCancellation()
            let result = try await operation()
            await mapLease.release("maps", token: token)
            return result
        } catch {
            await mapLease.release("maps", token: token)
            throw error
        }
    }

    func commitStagedDownload(context: DownloadTaskSourceContext, stagedURL: URL, destination: URL, responseStatus: Int? = nil) async throws -> URL {
        if let responseStatus, !(200..<300).contains(responseStatus) { throw MutationError.rejectedResponse }
        return try await withSourceLease(guid: context.guid) {
            try await self.withMaps {
                try await self.commitOwned(context: context, stagedURL: stagedURL, destination: destination)
            }
        }
    }

    // MARK: - Completed transfer recovery

    /// Startup submits at most 100 candidates per actor turn; all ownership reads stay off-main.
    func retiredTransferGuids(in guids: [String]) -> Set<String> {
        Set(guids.filter { completedRecovery.isRetired(guid: $0) })
    }

    func acceptsRestoredTransfer(_ context: DownloadTaskSourceContext) throws -> Bool {
        try completedRecovery.acceptsRestoredTransfer(context)
    }

    func acceptsRestoredLiveTransfer(_ context: DownloadTaskSourceContext) throws -> Bool {
        try Task.checkCancellation()
        return try completedRecovery.acceptsRestoredLiveTransfer(context)
    }

    func acceptTransfer(guid: String, id: UUID) throws -> UInt64 {
        try Task.checkCancellation()
        return try completedRecovery.accept(guid: guid, id: id)
    }

    func retainCompletedDownload(temporaryURL: URL, record: CompletedDownloadRecoveryRecord) throws -> URL {
        try completedRecovery.retainCompletedDownload(temporaryURL: temporaryURL, record: record)
    }

    func recoverableCompletedDownloads() throws -> [CompletedDownloadRecoveryRecord] {
        try completedRecovery.recoverableCompletedDownloads()
    }

    func retireCompletedDownload(id: UUID) throws {
        try completedRecovery.retireCompletedDownload(id: id)
    }

    func discardRetiredCompletedDownloads(guid: String) async throws {
        for record in try completedRecovery.allUnits() where record.context.guid == guid {
            guard completedRecovery.isProvenObsolete(record) else { continue }
            try await withSourceLease(guid: guid) {
                try await self.withMaps {
                    if let transaction = record.transaction {
                        try await self.reconcileCompletedOwned(record, transaction: transaction)
                    }
                    try self.completedRecovery.discardIfProvenObsolete(record)
                }
            }
        }
    }

    func exhaustAutomaticFinalization(_ record: CompletedDownloadRecoveryRecord) throws {
        // Re-read: commit may have persisted its journal since the manager captured this record.
        guard var current = try completedRecovery.recoverableCompletedDownloads().first(where: {
            $0.transferID == record.transferID
        }) else { return }
        current.automaticRetryExhausted = true
        try completedRecovery.update(current)
    }

    /// The retained payload is never consumed by installation. Its hard link has a transfer-specific name,
    /// while the previous playable file survives until BOTH maps and the commit receipt are durable.
    func commitCompletedDownload(_ record: CompletedDownloadRecoveryRecord) async throws -> URL {
        try await withSourceLease(guid: record.context.guid) {
            try await self.withMaps { try await self.commitCompletedOwned(record) }
        }
    }

    private func commitCompletedOwned(_ input: CompletedDownloadRecoveryRecord) async throws -> URL {
        guard var record = try completedRecovery.recoverableCompletedDownloads().first(where: {
            $0.transferID == input.transferID
        }) else { throw CancellationError() }
        let context = record.context
        let payload = completedRecovery.payloadURL(record)
        let destination = try audioURL(filename: record.destinationName)
        if record.transaction?.committed == true { return destination }
        try Task.checkCancellation()
        if let status = record.responseStatus, !(200..<300).contains(status) { throw MutationError.rejectedResponse }
        if context.isUserRequestedReplacement {
            guard let feed = context.podcastURL, !feed.isEmpty,
                  let original = context.originalAudioURL, !original.isEmpty else { throw MutationError.invalidContext }
        }
        let live = try fingerprint(payload)
        let oldManifestData = try await fileAccess.read(manifestURL)
        let oldSourcesData = try await fileAccess.read(sourcesURL)
        var manifest = try decodeManifest(oldManifestData)
        var sources = decodeSources(oldSourcesData)
        let oldURL = try manifest[context.guid].map { try audioURL(filename: $0) }
        let existing = oldURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        if let existing, let old = sources[context.guid], let oldLive = try? fingerprint(existing),
           oldLive.size == old.fileSizeBytes, oldLive.milliseconds == old.fileModificationTimeMilliseconds,
           !old.podcastURL.isEmpty, !old.originalAudioURL.isEmpty,
           let feed = context.podcastURL, old.podcastURL != feed { throw MutationError.sourceConflict }
        if existing != nil && !context.isUserRequestedReplacement { throw MutationError.alreadyDownloaded }
        try await checkpoint(.validated)
        let identity: DownloadSourceIdentity?
        if let feed = context.podcastURL, !feed.isEmpty, let audio = context.originalAudioURL, !audio.isEmpty {
            identity = DownloadSourceIdentity(podcastURL: feed, originalAudioURL: audio,
                fileSizeBytes: live.size, fileModificationTimeMilliseconds: live.milliseconds)
        } else { identity = nil }
        record.transaction = .init(oldFilename: manifest[context.guid], oldSource: sources[context.guid],
                                   installedSource: identity)
        try completedRecovery.update(record)
        var mapsTouched = false
        do {
            try await checkpoint(.backedUp)
            guard try completedRecovery.isCurrent(record) else { throw CancellationError() }
            if !FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.linkItem(at: payload, to: destination)
            }
            try await checkpoint(.audioInstalled)
            sources[context.guid] = identity
            manifest[context.guid] = record.destinationName
            mapsTouched = true
            try await fileAccess.writeAtomically(JSONEncoder().encode(sources), to: sourcesURL)
            try await checkpoint(.sourcesWritten)
            guard try completedRecovery.isCurrent(record) else { throw CancellationError() }
            try await fileAccess.writeAtomically(JSONEncoder().encode(manifest), to: manifestURL)
            try await checkpoint(.manifestWritten)
            record.transaction?.committed = true
            // This lock-protected receipt and synchronous retirement are ordered. No successful receipt
            // can be published after cancellation invalidated this transfer's authority.
            try completedRecovery.update(record)
        } catch {
            let failure = error
            let restoreMaps = mapsTouched
            do {
                try await Task.detached {
                    if restoreMaps {
                        try await self.restore(oldSourcesData, at: self.sourcesURL)
                        try await self.restore(oldManifestData, at: self.manifestURL)
                    }
                }.value
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
            } catch { throw MutationError.rollbackFailed(backup: existing) }
            throw failure
        }
        // A cleanup error cannot turn a durable successful commit into rollback or a redownload.
        if let existing, existing != destination { try? FileManager.default.removeItem(at: existing) }
        return destination
    }

    /// Reconcile interrupted map writes BEFORE ordinary repair can judge their source rows or sweep work.
    /// The journal names the exact transfer destination and previous rows; GUID/old-file presence is never
    /// evidence that the new transfer completed. Unowned payloads are retained but cannot be replayed.
    private func reconcileCompletedDownloads() async throws {
        for record in try completedRecovery.allUnits() {
            guard let transaction = record.transaction else { continue }
            try await withSourceLease(guid: record.context.guid) {
                try await self.withMaps { try await self.reconcileCompletedOwned(record, transaction: transaction) }
            }
        }
        // Reconciliation precedes deletion so interrupted map writes retain their rollback evidence.
        // A failed cleanup is retried on the next launch without preventing the library from opening.
        for record in try completedRecovery.allUnits() where completedRecovery.isProvenObsolete(record) {
            do {
                try await withSourceLease(guid: record.context.guid) {
                    try self.completedRecovery.discardIfProvenObsolete(record)
                }
            } catch {
                logger.error("Retired download cleanup will retry at launch: \(error.localizedDescription)")
            }
        }
    }

    private func reconcileCompletedOwned(_ record: CompletedDownloadRecoveryRecord,
                                         transaction: CompletedDownloadRecoveryRecord.Transaction) async throws {
        let (loaded, _) = try await readManifestForInitialization()
        var manifest = loaded
        var sources = try await readSources()
        let guid = record.context.guid
        if transaction.committed {
            if (try? completedRecovery.isCurrent(record)) == true {
                let destination = try audioURL(filename: record.destinationName)
                if !FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.linkItem(at: completedRecovery.payloadURL(record), to: destination)
                }
                guard !manifest.contains(where: { $0.key != guid && $0.value == record.destinationName }) else {
                    throw MutationError.sourceConflict
                }
                sources[guid] = transaction.installedSource
                manifest[guid] = record.destinationName
                try await fileAccess.writeAtomically(JSONEncoder().encode(sources), to: sourcesURL)
                try await fileAccess.writeAtomically(JSONEncoder().encode(manifest), to: manifestURL)
            }
            if manifest[guid] == record.destinationName, let old = transaction.oldFilename,
               old != record.destinationName, !manifest.values.contains(old), let url = try? audioURL(filename: old) {
                try? FileManager.default.removeItem(at: url)
            }
            return
        }
        let namesInstalled = manifest[guid] == record.destinationName
        let namesPrevious = manifest[guid] == transaction.oldFilename || manifest[guid] == nil
        let sourceOwned = sources[guid] == transaction.installedSource || sources[guid] == transaction.oldSource
        // A newer committed destination owns its rows; an older journal cannot restore over it.
        guard namesInstalled || (namesPrevious && sourceOwned) else { return }
        sources[guid] = transaction.oldSource
        manifest[guid] = transaction.oldFilename
        try await fileAccess.writeAtomically(JSONEncoder().encode(sources), to: sourcesURL)
        try await fileAccess.writeAtomically(JSONEncoder().encode(manifest), to: manifestURL)
        let installed = try audioURL(filename: record.destinationName)
        if !manifest.values.contains(record.destinationName) { try? FileManager.default.removeItem(at: installed) }
    }

    /// A fresh path for a file this process is about to stage in the downloads directory.
    nonisolated func newStagedURL() -> URL { workURL("stage") }

    private nonisolated func workURL(_ kind: String) -> URL {
        directory.appendingPathComponent(".download-\(kind)-\(stagingToken)-\(UUID().uuidString)")
    }

    /// The stage, backup and restore files an earlier process left behind: not carrying `ownToken`. A commit that
    /// the system killed between steps leaves a full-size hidden file that nothing lists, adopts or counts.
    /// `.download-corrupt-manifest-*` (evidence), `.download-recovery-*` (the only copy after a failed rollback)
    /// and `.download-resume` (partial data a Retry reads) are not work in progress and are never named here.
    static func abandonedWorkNames(in names: [String], ownToken: String) -> [String] {
        names.filter { name in
            ["stage", "backup", "restore"].contains { kind in
                let prefix = ".download-\(kind)-"
                return name.hasPrefix(prefix) && !name.hasPrefix(prefix + ownToken + "-")
            }
        }
    }

    private func sweepAbandonedWork() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in Self.abandonedWorkNames(in: names, ownToken: stagingToken) {
            do { try FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
            catch { logger.error("Could not remove abandoned download work \(name, privacy: .public): \(error.localizedDescription)") }
        }
    }

    /// URLSession's foreground response transfers temp-file ownership even when its HTTP status is refused.
    func discardUnretainedTemporaryDownload(_ temporary: URL) {
        try? FileManager.default.removeItem(at: temporary)
    }

    /// Foreground transfers hand off temporary ownership on the filesystem actor.
    func stageTemporaryDownload(_ temporary: URL) throws -> URL {
        let staged = newStagedURL()
        try FileManager.default.moveItem(at: temporary, to: staged)
        return staged
    }

    func discardStagedDownload(_ staged: URL) {
        guard staged.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
              staged.lastPathComponent.hasPrefix(".download-stage-") else { return }
        try? FileManager.default.removeItem(at: staged)
    }

    private func commitOwned(context: DownloadTaskSourceContext, stagedURL: URL, destination: URL) async throws -> URL {
        try Task.checkCancellation()
        guard !context.guid.isEmpty else { throw MutationError.invalidContext }
        guard destination.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
              Self.isAudioFilename(destination.lastPathComponent) else { throw MutationError.unsafePath }
        if context.isUserRequestedReplacement {
            guard let feed = context.podcastURL, !feed.isEmpty,
                  let original = context.originalAudioURL, !original.isEmpty else { throw MutationError.invalidContext }
        }
        _ = try fingerprint(stagedURL)
        try DownloadsDirectory.createExcludedFromBackup(at: directory)
        let oldManifestData = try await fileAccess.read(manifestURL)
        let oldSourcesData = try await fileAccess.read(sourcesURL)
        var manifest = try decodeManifest(oldManifestData)
        var sources = decodeSources(oldSourcesData)
        let oldURL = try manifest[context.guid].map { try audioURL(filename: $0) }
        let claimedFile = oldURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let destinationExists = FileManager.default.fileExists(atPath: destination.path)
        let existing = claimedFile ?? (destinationExists ? destination : nil)
        // A file at this episode's own destination that no row of its own claims is the episode's leftover: a 26.9
        // download whose manifest write failed, a commit killed between the install and the map writes, a manifest
        // that was reset. Launch adoption may even have claimed it under its own name, as a row keyed by the file's
        // stem. Refusing it as `alreadyDownloaded` would fail every download of the episode until the user found
        // Delete Unknown Files, so it is replaced. A row of another episode that claims the file still refuses.
        let adoptedRows = Set(manifest.filter {
            $0.key != context.guid && $0.value == destination.lastPathComponent
                && $0.key == destination.deletingPathExtension().lastPathComponent
        }.keys)
        let claimedByAnotherEpisode = manifest.contains {
            $0.key != context.guid && $0.value == destination.lastPathComponent && !adoptedRows.contains($0.key)
        }
        let replacesLeftover = claimedFile == nil && destinationExists && !claimedByAnotherEpisode
        if let existing, let old = sources[context.guid],
           !old.podcastURL.isEmpty, !old.originalAudioURL.isEmpty,
           let live = try? fingerprint(existing), live.size == old.fileSizeBytes,
           live.milliseconds == old.fileModificationTimeMilliseconds,
           let feed = context.podcastURL, old.podcastURL != feed { throw MutationError.sourceConflict }
        if existing != nil && !replacesLeftover && !context.isUserRequestedReplacement { throw MutationError.alreadyDownloaded }
        try await checkpoint(.validated)

        let backup = existing.map { _ in workURL("backup") }
        if let existing, let backup {
            // A copy that stops partway (a full disk) is a full-size file nothing else would ever delete.
            do { try FileManager.default.copyItem(at: existing, to: backup) }
            catch { try? FileManager.default.removeItem(at: backup); throw error }
        }
        var installed = false
        var mapsTouched = false
        do {
            try await checkpoint(.backedUp)
            try Task.checkCancellation()
            try rename(stagedURL, to: destination)
            installed = true
            try await checkpoint(.audioInstalled)
            let live = try fingerprint(destination)
            if let feed = context.podcastURL, !feed.isEmpty,
               let original = context.originalAudioURL, !original.isEmpty {
                sources[context.guid] = DownloadSourceIdentity(podcastURL: feed, originalAudioURL: original,
                    fileSizeBytes: live.size, fileModificationTimeMilliseconds: live.milliseconds)
            } else { sources.removeValue(forKey: context.guid) }
            if replacesLeftover {
                // Two rows must never name one file: deleting either would delete it for both.
                for key in adoptedRows { manifest.removeValue(forKey: key); sources.removeValue(forKey: key) }
            }
            manifest[context.guid] = destination.lastPathComponent
            // A writer may throw cancellation after its rename. Mark before the await.
            mapsTouched = true
            try await fileAccess.writeAtomically(JSONEncoder().encode(sources), to: sourcesURL)
            try await checkpoint(.sourcesWritten)
            try await fileAccess.writeAtomically(JSONEncoder().encode(manifest), to: manifestURL)
            try await checkpoint(.manifestWritten)
            try Task.checkCancellation()
            // No suspension after the final cancellation check: settle cleanup as one actor turn.
            if let existing, existing != destination { try FileManager.default.removeItem(at: existing) }
            if let backup { try FileManager.default.removeItem(at: backup) }
            return destination
        } catch {
            let originalError = error
            // Detached rollback deliberately does not inherit cancellation. Both locks remain owned
            // until it finishes, so restoring these snapshots cannot erase a different GUID's commit.
            let installedDestination = installed ? destination : nil
            let restoreMaps = mapsTouched
            do {
                try await Task.detached {
                    try await self.rollback(destination: installedDestination, oldURL: existing,
                        backup: backup, manifest: oldManifestData, sources: oldSourcesData, mapsTouched: restoreMaps,
                        keepInstalledAs: stagedURL)
                }.value
            } catch { throw MutationError.rollbackFailed(backup: backup.map(retainedForRecovery)) }
            throw originalError
        }
    }

    private func rollback(destination: URL?, oldURL: URL?, backup: URL?, manifest: Data?, sources: Data?, mapsTouched: Bool,
                          keepInstalledAs staged: URL) async throws {
        // A replaced file is restored from its backup, and the copy comes first: one that fails (a full disk) must leave
        // the installed file where it is, as it always did. The backup is kept until BOTH maps have been restored,
        // even if a rollback writer fails.
        var restoring: URL?
        if let backup, oldURL != nil {
            let copy = workURL("restore")
            try FileManager.default.copyItem(at: backup, to: copy)
            restoring = copy
        }
        // The installed bytes are a finished download. Hand them back to the staged name rather than deleting them,
        // so a failure that may pass (a full disk on the small map writes) costs a retry, not the whole transfer.
        // Whoever owns the staged file decides whether to retry or discard it. If they cannot be handed back they
        // are removed below, as they always were.
        var keptInstalled = false
        if let destination, FileManager.default.fileExists(atPath: destination.path),
           !FileManager.default.fileExists(atPath: staged.path) {
            do { try rename(destination, to: staged); keptInstalled = true }
            catch { logger.error("Could not hand the installed download back to its staged name: \(error.localizedDescription)") }
        }
        if let restoring, let oldURL {
            do { try rename(restoring, to: oldURL) }
            catch { try? FileManager.default.removeItem(at: restoring); throw error }
        }
        if let destination, destination != oldURL, !keptInstalled, FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        if mapsTouched {
            try await restore(sources, at: sourcesURL)
            try await restore(manifest, at: manifestURL)
        }
        if let backup { try FileManager.default.removeItem(at: backup) }
    }

    /// Moves the only remaining copy of a file out of the namespace launch repair sweeps.
    private func retainedForRecovery(_ backup: URL) -> URL {
        let kept = workURL("recovery")
        do { try FileManager.default.moveItem(at: backup, to: kept); return kept }
        catch {
            logger.error("Could not move the rollback recovery copy out of the swept namespace: \(error.localizedDescription)")
            return backup
        }
    }

    private func restore(_ data: Data?, at url: URL) async throws {
        if let data { try await fileAccess.writeAtomically(data, to: url) }
        else if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    // MARK: - Download records
    //
    // Display metadata for downloads, written with the same atomic writer as the other maps. A record-only write
    // takes the shared-map lease alone: it never touches audio or provenance, so it is not a source mutation and
    // never waits behind a GUID's install. Only a user delete (`deleteOwned`) removes a record, inside its own
    // transaction. Launch repair never reads or writes this file.

    /// Every record on disk. A missing file is empty, and so is one that won't decode (logged): lost display
    /// metadata must never remove playable audio, so corruption is not an error.
    func records() async throws -> [String: DownloadRecord] {
        try await withMaps { try await self.readRecords() }
    }

    /// Adds or replaces records by GUID, in one write.
    func upsertRecords(_ records: [DownloadRecord]) async throws {
        guard !records.isEmpty else { return }
        try await withMaps { try await self.upsertRecordsOwned(records) }
    }

    /// Removes the records for `guids`. A call that removes nothing writes nothing.
    func removeRecords(guids: Set<String>) async throws {
        guard !guids.isEmpty else { return }
        try await withMaps { try await self.removeRecordsOwned(guids) }
    }

    // One atomic file replace is its own transaction: nothing to roll back, and a cancellation after the rename
    // leaves display metadata that is correct either way.
    private func upsertRecordsOwned(_ incoming: [DownloadRecord]) async throws {
        try Task.checkCancellation()
        var merged = try await readRecords()
        for record in incoming { merged[record.guid] = record }
        try await fileAccess.writeAtomically(Self.encodeRecords(merged), to: recordsURL)
    }

    private func removeRecordsOwned(_ guids: Set<String>) async throws {
        try Task.checkCancellation()
        let current = try await readRecords()
        let remaining = current.filter { !guids.contains($0.key) }
        guard remaining.count != current.count else { return }
        try await fileAccess.writeAtomically(Self.encodeRecords(remaining), to: recordsURL)
    }

    func deleteDownload(guid: String, fileURL: URL? = nil) async throws {
        try await withSourceLease(guid: guid) {
            try await self.withMaps { try await self.deleteOwned(guid: guid, fallback: fileURL) }
        }
    }

    private func deleteOwned(guid: String, fallback: URL?, keepFile: Bool = false, keepRecord: Bool = false) async throws {
        try Task.checkCancellation()
        let oldManifest = try await fileAccess.read(manifestURL)
        let oldSources = try await fileAccess.read(sourcesURL)
        var manifest = try decodeManifest(oldManifest)
        var sources = decodeSources(oldSources)
        let mapped = manifest[guid].flatMap { try? audioURL(filename: $0) }
        let audio = mapped ?? fallback
        if let audio, audio.deletingLastPathComponent().standardizedFileURL != directory.standardizedFileURL {
            throw MutationError.unsafePath
        }
        // The record goes with the file it describes, in this transaction. Two cases leave it alone, and the
        // records file is not even read for them:
        //  - `keepRecord`: launch repair drops audio that failed a check, and the episode should then show as
        //    Failed with Retry, not vanish.
        //  - no file at all: a download still in flight has a record and no audio. Cancelling or removing it
        //    is `DownloadManager.cancelDownload` / `removeFailed`, through `removeRecords`.
        let oldRecords: Data?
        if keepRecord || audio == nil { oldRecords = nil } else { oldRecords = try await fileAccess.read(recordsURL) }
        var recordRows = decodeRecords(oldRecords)
        let removesRecord = recordRows.removeValue(forKey: guid) != nil
        manifest.removeValue(forKey: guid)
        sources.removeValue(forKey: guid)
        var recordsTouched = false
        do {
            if removesRecord {
                // A writer may throw cancellation after its rename. Mark before the await.
                recordsTouched = true
                try await fileAccess.writeAtomically(Self.encodeRecords(recordRows), to: recordsURL)
            }
            try await fileAccess.writeAtomically(JSONEncoder().encode(sources), to: sourcesURL)
            try await fileAccess.writeAtomically(JSONEncoder().encode(manifest), to: manifestURL)
            try Task.checkCancellation()
            if !keepFile, let audio, FileManager.default.fileExists(atPath: audio.path) {
                try FileManager.default.removeItem(at: audio)
            }
        } catch {
            let original = error
            let restoreRecords = recordsTouched
            do {
                try await Task.detached {
                    try await self.restore(oldSources, at: self.sourcesURL)
                    try await self.restore(oldManifest, at: self.manifestURL)
                    if restoreRecords { try await self.restore(oldRecords, at: self.recordsURL) }
                }.value
            } catch { throw MutationError.rollbackFailed(backup: nil) }
            throw original
        }
    }

    /// Repair each GUID under its source lease, acquiring at most one GUID at a time.
    /// The 8KB threshold is launch repair only; successful small transfer fixtures stay supported.
    ///
    /// The maps are read once and each download is judged from that snapshot, so a healthy library costs a
    /// constant number of reads however many downloads it holds. Only a GUID that needs recovery, repair or
    /// adoption re-reads them (inside its own transaction) and writes.
    func initializeAndRepair() async throws -> [String: URL] {
        try DownloadsDirectory.createExcludedFromBackup(at: directory)
        unrepairedGuids = []
        try await reconcileCompletedDownloads()
        sweepAbandonedWork()
        let (snapshot, _) = try await withMaps { try await self.readManifestForInitialization() }
        let sourceRows = try await readSources()
        // A previous repair may have failed after resetting or partially rebuilding the map.
        // Valid JSON does not mean every source row has regained its original GUID mapping.
        let needsMappingRecovery = sourceRows.keys.contains { snapshot[$0] == nil }
        // Enumerate recovery candidates once. A GUID is supplied by a source-row key;
        // size/mtime alone must never assign an arbitrary audio file to that GUID.
        let recoveryFiles: [URL]
        if needsMappingRecovery {
            recoveryFiles = try FileManager.default.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        } else { recoveryFiles = [] }
        let indexed = Dictionary(grouping: recoveryFiles.filter { Self.isAudioFilename($0.lastPathComponent) },
                                 by: { $0.deletingPathExtension().lastPathComponent })
        var mapsChanged = false
        for guid in Set(snapshot.keys).union(sourceRows.keys).sorted() {
            let hashedName = SHA256.hash(data: Data(guid.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
            let transferCandidates = recoveryFiles.filter {
                $0.lastPathComponent.hasPrefix("_transfer-\(hashedName)-")
            }
            let candidates = Array(Set((indexed[guid] ?? []) + (indexed[hashedName] ?? []) + transferCandidates))
            // The lease is taken for every GUID, so repair still waits for a source operation in flight. The maps
            // are read again only for a GUID the snapshot shows needs work.
            let changed = try await withSourceLease(guid: guid) { () -> Bool in
                guard await !self.isHealthyRow(filename: snapshot[guid]) else { return false }
                try await self.withMaps { try await self.repairBestEffort(guid: guid, candidates: candidates) }
                return true
            }
            if changed { mapsChanged = true }
        }
        var manifest = snapshot
        if mapsChanged { manifest = try await withMaps { try await self.readManifest() } }
        let files = try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles])
        var claimed = Set(manifest.values)
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = file.lastPathComponent
            guard Self.isAudioFilename(name), !name.hasPrefix("_transfer-"), !claimed.contains(name) else { continue }
            let guid = file.deletingPathExtension().lastPathComponent
            guard manifest[guid] == nil, let live = try? fingerprint(file), live.size >= Self.minimumAudioBytes else { continue }
            try await withSourceLease(guid: guid) {
                try await self.withMaps { try await self.adoptLegacyOwned(guid: guid, file: file) }
            }
            manifest[guid] = name
            claimed.insert(name)
            mapsChanged = true
        }
        let repaired = mapsChanged ? try await withMaps { try await self.readManifest() } : manifest
        // Best effort: a row whose repair failed, or that names no usable file, is left out of this launch's map
        // rather than failing it. The next launch tries again.
        return repaired.reduce(into: [String: URL]()) { published, row in
            guard !unrepairedGuids.contains(row.key), let url = try? audioURL(filename: row.value) else {
                logger.error("Leaving a download out of this launch's map: its repair failed or its filename is unsafe")
                return
            }
            published[row.key] = url
        }
    }

    /// GUIDs whose repair failed during the current `initializeAndRepair`; they are left out of its result.
    private var unrepairedGuids: Set<String> = []

    /// Recovery, then repair, of one download. Reading the maps is not this download's doing, so a read failure
    /// still fails the launch (the retry resumes the repair). A failure to write or remove for this download (a
    /// full disk, a file that will not delete) is logged and isolated: one bad download must not leave every
    /// download unpublished and the offline resolver uninstalled.
    private func repairBestEffort(guid: String, candidates: [URL]) async throws {
        var manifest = try await readManifest()
        let sources = try await readSources()
        do {
            try await recoverSourceMappingOwned(guid: guid, candidates: candidates, manifest: &manifest, sources: sources)
            try await repairOwned(guid: guid, manifest: manifest)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            unrepairedGuids.insert(guid)
            logger.error("Launch repair could not fix a download and is leaving it for the next launch: \(error.localizedDescription)")
        }
    }

    /// Whether a manifest row needs no recovery or repair: it names an audio file that exists and is plausibly
    /// audio. This is exactly the set of rows `repairOwned` leaves alone.
    private func isHealthyRow(filename: String?) -> Bool {
        guard let filename, Self.isAudioFilename(filename), let url = try? audioURL(filename: filename),
              let live = try? fingerprint(url), live.size >= Self.minimumAudioBytes else { return false }
        return true
    }

    /// Only readable JSON decoding failures enter recovery. Read/write errors still propagate.
    /// The content-addressed hidden copy bounds repeated attempts for the same corrupt input.
    private func readManifestForInitialization() async throws -> ([String: String], Bool) {
        let bytes = try await fileAccess.read(manifestURL)
        do { return (try decodeManifest(bytes), false) }
        catch is DecodingError {
            guard let bytes else { return ([:], false) }
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let evidence = directory.appendingPathComponent(".download-corrupt-manifest-\(digest).json")
            if try await fileAccess.read(evidence) == nil {
                try await fileAccess.writeAtomically(bytes, to: evidence)
            }
            // Preserve evidence before replacing the malformed map. Every adopted row below
            // is then written under its own source lease and the shared-map lease.
            try await fileAccess.writeAtomically(JSONEncoder().encode([String: String]()), to: manifestURL)
            return ([:], true)
        }
    }

    /// Maps a GUID that has a provenance row but no manifest row back to its file, when exactly one candidate
    /// matches the row's fingerprint. `manifest` gains the row once it is written.
    private func recoverSourceMappingOwned(guid: String, candidates: [URL], manifest: inout [String: String],
                                           sources: [String: DownloadSourceIdentity]) async throws {
        guard manifest[guid] == nil, let source = sources[guid],
              !source.podcastURL.isEmpty, !source.originalAudioURL.isEmpty else { return }
        let matching = candidates.filter { file in
            guard let live = try? fingerprint(file) else { return false }
            return live.size == source.fileSizeBytes && live.milliseconds == source.fileModificationTimeMilliseconds
        }
        // Multiple extensions with identical fingerprints are ambiguous. Preserve their bytes
        // for ordinary legacy scanning without asserting a provenance relationship.
        guard matching.count == 1, let file = matching.first else { return }
        var recovered = manifest
        recovered[guid] = file.lastPathComponent
        try await fileAccess.writeAtomically(JSONEncoder().encode(recovered), to: manifestURL)
        manifest = recovered
    }

    private func repairOwned(guid: String, manifest: [String: String]) async throws {
        guard let filename = manifest[guid] else {
            try await deleteOwned(guid: guid, fallback: nil, keepRecord: true)
            return
        }
        guard Self.isAudioFilename(filename), let url = try? audioURL(filename: filename) else {
            try await deleteOwned(guid: guid, fallback: nil, keepFile: true, keepRecord: true)
            return
        }
        guard let live = try? fingerprint(url), live.size >= Self.minimumAudioBytes else {
            try await deleteOwned(guid: guid, fallback: url, keepRecord: true)
            return
        }
    }

    /// Adopts an unclaimed audio file under its own name. A refused write is logged and leaves the file for the
    /// next launch; the manifest read still fails the launch.
    private func adoptLegacyOwned(guid: String, file: URL) async throws {
        var manifest = try await readManifest()
        guard !manifest.values.contains(file.lastPathComponent), manifest[guid] == nil,
              let live = try? fingerprint(file), live.size >= Self.minimumAudioBytes else { return }
        manifest[guid] = file.lastPathComponent
        do { try await fileAccess.writeAtomically(JSONEncoder().encode(manifest), to: manifestURL) }
        catch is CancellationError { throw CancellationError() }
        catch { logger.error("Launch repair could not adopt an audio file and is leaving it for the next launch: \(error.localizedDescription)") }
    }

    private func readManifest() async throws -> [String: String] {
        try decodeManifest(try await fileAccess.read(manifestURL))
    }
    private func decodeManifest(_ data: Data?) throws -> [String: String] {
        guard let data else { return [:] }
        return try JSONDecoder().decode([String: String].self, from: data)
    }
    /// What identifies one version of the provenance file on disk. Every writer replaces the file atomically, which
    /// gives it a new inode, and a rewrite in place changes its modification time or size.
    private struct SourcesFileStamp: Equatable {
        let inode: UInt64
        let size: Int64
        let modified: Date
    }
    private var verifiedSourcesCache: (stamp: SourcesFileStamp, rows: [String: DownloadSourceIdentity])?

    private func sourcesFileStamp() -> SourcesFileStamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: sourcesURL.path),
              let inode = attributes[.systemFileNumber] as? NSNumber, let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return SourcesFileStamp(inode: inode.uint64Value, size: size.int64Value, modified: modified)
    }

    /// The provenance rows, decoded once per version of the file. Verifying every download of a library read and
    /// decoded the whole map once per download, and Siri and passage playback wait for that. The stamp is taken
    /// before the read, so a file that changes meanwhile is read again next time rather than cached under a newer
    /// stamp.
    private func readSourcesForVerification() async throws -> [String: DownloadSourceIdentity] {
        guard let stamp = sourcesFileStamp() else {
            verifiedSourcesCache = nil
            return try await readSources()
        }
        if let cached = verifiedSourcesCache, cached.stamp == stamp { return cached.rows }
        let rows = try await readSources()
        verifiedSourcesCache = (stamp, rows)
        return rows
    }

    private func readSources() async throws -> [String: DownloadSourceIdentity] {
        decodeSources(try await fileAccess.read(sourcesURL))
    }
    private func decodeSources(_ data: Data?) -> [String: DownloadSourceIdentity] {
        guard let data else { return [:] }
        // Corruption is unverified provenance, not a reason to remove playable audio.
        return (try? JSONDecoder().decode([String: DownloadSourceIdentity].self, from: data)) ?? [:]
    }
    private func readRecords() async throws -> [String: DownloadRecord] {
        decodeRecords(try await fileAccess.read(recordsURL))
    }
    private func decodeRecords(_ data: Data?) -> [String: DownloadRecord] {
        guard let data else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do { return try decoder.decode([String: DownloadRecord].self, from: data) }
        catch {
            logger.error("Could not decode \(self.recordsURL.lastPathComponent, privacy: .public): \(error.localizedDescription) — starting with no download records")
            return [:]
        }
    }
    private static func encodeRecords(_ records: [String: DownloadRecord]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(records)
    }
    private func checkpoint(_ phase: MutationPhase) async throws {
        try Task.checkCancellation()
        try await mutationHook?(phase)
        try Task.checkCancellation()
    }
    private func fingerprint(_ url: URL) throws -> (size: Int64, milliseconds: Int64) {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.int64Value > 0,
              let date = attributes[.modificationDate] as? Date else { throw MutationError.invalidFile }
        return (size.int64Value, Int64(date.timeIntervalSince1970 * 1_000))
    }
    /// Launch repair drops, and does not adopt, audio smaller than this: a refused response body is a few hundred bytes.
    private static let minimumAudioBytes: Int64 = 8 * 1_024
    private static func isAudioFilename(_ name: String) -> Bool {
        !name.hasPrefix(".") && !(name.hasPrefix("_") && (name as NSString).pathExtension.lowercased() == "json")
            && !name.contains("/") && !name.isEmpty
    }
    private func audioURL(filename: String) throws -> URL {
        guard Self.isAudioFilename(filename) else { throw MutationError.unsafePath }
        return directory.appendingPathComponent(filename)
    }
    private func rename(_ source: URL, to destination: URL) throws {
        let result = source.path.withCString { from in destination.path.withCString { Darwin.rename(from, $0) } }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

/// FIFO ownership survives actor reentrancy. Cancellation can remove a queued waiter exactly once;
/// cancellation racing acquisition is caught by the caller before its operation starts.
private actor DownloadSourceLeaseQueue {
    private struct Waiter {
        let token: UUID
        let continuation: CheckedContinuation<UUID, any Error>
    }
    private var owners: [String: UUID] = [:]
    private var waiters: [String: [Waiter]] = [:]

    func acquire(_ key: String) async throws -> UUID {
        try Task.checkCancellation()
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                if owners[key] == nil {
                    owners[key] = token
                    continuation.resume(returning: token)
                } else { waiters[key, default: []].append(Waiter(token: token, continuation: continuation)) }
            }
        } onCancel: { Task { await self.cancel(key, token: token) } }
    }
    func release(_ key: String, token: UUID) {
        guard owners[key] == token else { return }
        if var queue = waiters[key], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[key] = queue.isEmpty ? nil : queue
            owners[key] = next.token
            next.continuation.resume(returning: next.token)
        } else { owners.removeValue(forKey: key) }
    }
    private func cancel(_ key: String, token: UUID) {
        guard var queue = waiters[key], let index = queue.firstIndex(where: { $0.token == token }) else { return }
        let waiter = queue.remove(at: index)
        waiters[key] = queue.isEmpty ? nil : queue
        waiter.continuation.resume(throwing: CancellationError())
    }
}
