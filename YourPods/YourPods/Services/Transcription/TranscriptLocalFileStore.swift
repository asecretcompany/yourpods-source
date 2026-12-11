import Foundation
import CryptoKit

struct TranscriptRecordCollection: Sendable {
    let records: [TranscriptRecord]
    let unreadableRecordCount: Int
}

/// Permanent, local-only transcripts with an injected directory and storage boundary.
actor TranscriptLocalFileStore {
    private let directory: URL
    private let fileAccess: any TranscriptFileAccess
    private enum RecordError: Error { case invalidRecord }
    private(set) var revision: UInt64 = 0

    /// Construct an idle store without resolving or creating a production directory.
    init(directory: URL, fileAccess: any TranscriptFileAccess) {
        self.directory = directory
        self.fileAccess = fileAccess
    }

    /// Read one validated record matching both its composite identity and source.
    func record(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async throws -> TranscriptRecord? {
        try Task.checkCancellation()
        let url = recordURL(for: id, source: source)
        guard let data = try await fileAccess.read(url) else {
            try Task.checkCancellation()
            return nil
        }
        try Task.checkCancellation()
        let record = try decode(data, at: url)
        guard record.episode.id == id, record.source == source else { throw RecordError.invalidRecord }
        return record
    }

    /// Return valid records and a recoverable count while preserving unreadable files.
    func records() async throws -> TranscriptRecordCollection {
        try Task.checkCancellation()
        let urls = try await fileAccess.listJSONFiles(in: directory)
        try Task.checkCancellation()
        var records: [TranscriptRecord] = []
        var unreadableRecordCount = 0
        for url in urls {
            try Task.checkCancellation()
            do {
                guard let data = try await fileAccess.read(url) else {
                    try Task.checkCancellation()
                    unreadableRecordCount += 1
                    continue
                }
                try Task.checkCancellation()
                records.append(try decode(data, at: url))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                unreadableRecordCount += 1
            }
        }
        return TranscriptRecordCollection(records: records, unreadableRecordCount: unreadableRecordCount)
    }

    /// Encode and atomically persist a record; cancellation must never report late success.
    func save(_ record: TranscriptRecord) async throws {
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(record)
        try Task.checkCancellation()
        do {
            try await fileAccess.writeAtomically(data, to: recordURL(for: record.episode.id, source: record.source))
        } catch is CancellationError {
            // writeAtomically checks cancellation after its rename(2), so this may be a durable commit.
            // A reader that listed the directory first must be told to read again.
            revision &+= 1
            throw CancellationError()
        }
        // Advance before the cancellation check: the record is on disk whether or not the caller still wants it.
        revision &+= 1
        try Task.checkCancellation()
    }

    private func decode(_ data: Data, at url: URL) throws -> TranscriptRecord {
        let record = try JSONDecoder().decode(TranscriptRecord.self, from: data)
        guard record.schemaVersion == 1,
              url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
              url.lastPathComponent == recordURL(for: record.episode.id, source: record.source).lastPathComponent else {
            throw RecordError.invalidRecord
        }
        return record
    }

    private func recordURL(for id: TranscriptEpisodeID, source: TranscriptRecordSource) -> URL {
        let identity = Data("\(source.rawValue)|\(id.entityIdentifier)".utf8)
        let hash = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hash + ".json")
    }
}
