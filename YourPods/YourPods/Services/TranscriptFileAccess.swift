import Foundation
import Darwin
import OSLog

/// Asynchronous transcript storage boundary; implementations keep file I/O off the main thread.
protocol TranscriptFileAccess: Sendable {
    /// Read a record's bytes, returning nil only when the file is absent.
    func read(_ url: URL) async throws -> Data?
    /// Stage beside the destination and atomically replace it; precommit failure preserves old bytes.
    func writeAtomically(_ data: Data, to url: URL) async throws
    /// Enumerate JSON record files without creating a missing directory.
    func listJSONFiles(in directory: URL) async throws -> [URL]
}

/// Owns filesystem work on its actor executor, separate from the main actor.
actor SystemTranscriptFileAccess: TranscriptFileAccess {
    private let beforeCommit: (@Sendable () async throws -> Void)?

    /// Create an idle adapter, optionally injecting asynchronous precommit work.
    init(beforeCommit: (@Sendable () async throws -> Void)? = nil) {
        self.beforeCommit = beforeCommit
    }

    /// Resolve the app-owned permanent directory only when explicitly requested, without creating it.
    static func transcriptDirectory() async throws -> URL {
        try await SystemTranscriptFileAccess().resolveDirectory()
    }

    /// Read a record without blocking the main thread, returning nil for an absent file.
    func read(_ url: URL) async throws -> Data? {
        try Task.checkCancellation()
        do {
            let data = try Data(contentsOf: url)
            try Task.checkCancellation()
            return data
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            try Task.checkCancellation()
            return nil
        }
    }

    /// Commit through a same-directory POSIX rename, preserving old bytes on every precommit failure.
    func writeAtomically(_ data: Data, to url: URL) async throws {
        try Task.checkCancellation()
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(".transcript-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: staging) }
        try Task.checkCancellation()
        try data.write(to: staging, options: .withoutOverwriting)
        if let beforeCommit { try await beforeCommit() }
        try Task.checkCancellation()
        // rename replaces the destination atomically on this filesystem, with no delete gap.
        let result = staging.path.withCString { stagedPath in
            url.path.withCString { finalPath in Darwin.rename(stagedPath, finalPath) }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // A completed commit may remain after cancellation, but the caller must never see late success.
        try Task.checkCancellation()
    }

    /// List regular JSON files without creating an absent directory.
    func listJSONFiles(in directory: URL) async throws -> [URL] {
        try Task.checkCancellation()
        do {
            let files = try FileManager.default.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.isRegularFileKey])
            let records = try files.filter {
                guard $0.pathExtension == "json" else { return false }
                return try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            try Task.checkCancellation()
            return records
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            try Task.checkCancellation()
            return []
        }
    }

    private func resolveDirectory() throws -> URL {
        try Task.checkCancellation()
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: false).appendingPathComponent("YourPods/Transcripts", isDirectory: true)
    }
}

extension SystemTranscriptFileAccess {
    /// Removes regular files named `.transcript-*.tmp` in `directory`: what a write cut off by suspension leaves behind.
    /// Returns how many it removed. A missing directory is 0 and is not created. Never throws; a failure is logged.
    ///
    /// Run it before any write to the transcript directory (the launch services factory does). It deletes every
    /// `.transcript-*.tmp` staging file, so running it while a write is in flight would delete that write's staging file.
    func removeStagingFiles(in directory: URL) async -> Int {
        let logger = Logger(subsystem: "com.yourpods", category: "transcription")
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        } catch {
            let missing = (error as? CocoaError)?.code == .fileReadNoSuchFile
            if !missing { logger.error("Staging sweep could not list the transcript folder: \(error.localizedDescription)") }
            return 0
        }
        var removed = 0
        for entry in entries where entry.lastPathComponent.hasPrefix(".transcript-") && entry.pathExtension == "tmp" {
            guard !Task.isCancelled else { break }
            do {
                let values = try entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else {
                    logger.debug("Staging sweep skipped a non-regular entry")
                    continue
                }
                try FileManager.default.removeItem(at: entry)
                removed += 1
            } catch {
                logger.error("Staging sweep could not remove a stale file: \(error.localizedDescription)")
            }
        }
        return removed
    }
}
