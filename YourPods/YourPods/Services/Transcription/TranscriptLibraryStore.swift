import Foundation

struct TranscriptLibrarySnapshot: Sendable {
    let records: [TranscriptRecord]
    let unreadableRecordCount: Int
    let revision: UInt64

    init(records: [TranscriptRecord], unreadableRecordCount: Int = 0, revision: UInt64 = 0, preferGenerated: Bool = false) {
        let preferred: TranscriptRecordSource = preferGenerated ? .generatedOnThisMac : .publisher
        var selected: [TranscriptEpisodeID: TranscriptRecord] = [:]
        for record in records.sorted(by: { $0.createdAt > $1.createdAt }) {
            if let current = selected[record.episode.id] {
                if current.source != preferred && record.source == preferred { selected[record.episode.id] = record }
            } else {
                selected[record.episode.id] = record
            }
        }
        self.records = selected.values.sorted { $0.episode.id.entityIdentifier < $1.episode.id.entityIdentifier }
        self.unreadableRecordCount = unreadableRecordCount
        self.revision = revision
    }
}

@MainActor
final class TranscriptLibraryStore {
    /// Directory reads before a snapshot is returned even though the store moved during them.
    static let maximumSnapshotAttempts = 3

    let localFiles: TranscriptLocalFileStore
    private let preferGenerated: @MainActor () -> Bool
    private let preferenceRevision: @MainActor () -> UInt64

    init(localFiles: TranscriptLocalFileStore,
         preferGenerated: @escaping @MainActor () -> Bool = { false },
         preferenceRevision: @escaping @MainActor () -> UInt64 = { 0 }) {
        self.localFiles = localFiles
        self.preferGenerated = preferGenerated
        self.preferenceRevision = preferenceRevision
    }

    /// Load saved files only; no source-manifest discovery or network recovery belongs here.
    ///
    /// A read that a save overtook is repeated, but only `maximumSnapshotAttempts` times: during a burst of
    /// saves an unbounded loop kept re-reading and re-decoding the whole library without ever finishing. The last
    /// read is returned then. Every save also moves a revision the window keys on, so it loads again afterwards.
    func loadSnapshot() async throws -> TranscriptLibrarySnapshot {
        var attempts = 0
        while true {
            attempts += 1
            try Task.checkCancellation()
            let selectedPreference = preferGenerated()
            let preferenceGeneration = preferenceRevision()
            let before = await localFiles.revision
            try Task.checkCancellation()
            let collection = try await localFiles.records()
            try Task.checkCancellation()
            let worker = Task.detached { () throws -> TranscriptLibrarySnapshot in
                try Task.checkCancellation()
                let snapshot = TranscriptLibrarySnapshot(records: collection.records,
                    unreadableRecordCount: collection.unreadableRecordCount, revision: before,
                    preferGenerated: selectedPreference)
                try Task.checkCancellation()
                return snapshot
            }
            let snapshot = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            try Task.checkCancellation()
            let after = await localFiles.revision
            try Task.checkCancellation()
            guard selectedPreference == preferGenerated(), preferenceGeneration == preferenceRevision() else { continue }
            guard before == after || attempts >= Self.maximumSnapshotAttempts else { continue }
            return snapshot
        }
    }
}
