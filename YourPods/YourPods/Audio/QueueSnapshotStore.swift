import Foundation
import CryptoKit

/// One authoritative local playback snapshot. QueueItem retains its existing privacy coding.
struct QueueSnapshot: Codable, Sendable, Equatable {
    var version = 1
    let revision: UInt64
    var queue: [QueueItem]
    var currentItem: QueueItem?
    var position: TimeInterval
    var playbackEventTime: Date
    var heardSinceStart: TimeInterval
    var leftByNext: Set<String>
    var discoveryEvents: [String: UUID] = [:]
}

struct QueueDiscoveryEventReceipt: Sendable, Hashable {
    let feedURL: String
    let episodeGUID: String
    let audioURL: String
    let eventID: UUID

    var snapshotKey: String { Self.snapshotKey(feedURL: feedURL, episodeGUID: episodeGUID, audioURL: audioURL) }

    static func snapshotKey(feedURL: String, episodeGUID: String, audioURL: String) -> String {
        let identity = [feedURL, episodeGUID, audioURL]
            .map { "\($0.utf8.count):\($0)" }.joined()
        let digest = SHA256.hash(data: Data(identity.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return "yourpods-discovery-sha256-v1:\(digest)"
    }
}

struct QueuePersistenceReceipt: Sendable, Equatable {
    let revision: UInt64
    let includedDiscoveryEventIDs: Set<UUID>
    let includedDiscoveryEvents: Set<QueueDiscoveryEventReceipt>
}

/// Captured on main; decoding and migration run on the store executor.
struct QueueLegacyState: Sendable {
    var queueData: Data?
    var currentItemData: Data?
    var position: TimeInterval = 0
    var playbackEventTime: Date?
    var heardItemID: String?
    var heardSeconds: TimeInterval = 0
    var leftByNext: Set<String> = []
}

extension QueueLegacyState {
    @MainActor init(capturing defaults: UserDefaults) {
        let heard = defaults.dictionary(forKey: "savedHeardSinceStart")
        self.init(queueData: defaults.data(forKey: "savedQueue"),
                  currentItemData: defaults.data(forKey: "savedCurrentItem"),
                  position: defaults.double(forKey: "savedCurrentPosition"),
                  playbackEventTime: defaults.object(forKey: "savedPlaybackEventTime") as? Date,
                  heardItemID: heard?["id"] as? String,
                  heardSeconds: heard?["seconds"] as? Double ?? 0,
                  leftByNext: Set(defaults.stringArray(forKey: "savedLeftByNext") ?? []))
    }
}

enum QueueRestorationState: Sendable, Equatable { case loading, ready, failed }

enum QueuePersistenceError: Error {
    case unsupportedVersion(Int)
    case readOnly
    case invalidSnapshot
}

/// File I/O and encoding are actor-isolated. No suspension occurs between the final
/// revision/cancellation check and atomic replacement of the private-container file.
actor QueueSnapshotStore {
    nonisolated let readOnly: Bool
    private let fileURL: URL
    private let legacy: QueueLegacyState
    private let beforeLoad: (@Sendable () async throws -> Void)?
    private let beforeCommit: (@Sendable (QueueSnapshot) async throws -> Void)?
    private let writeStaged: @Sendable (Data, URL) throws -> Void
    private var loaded = false
    private var latest: QueueSnapshot?
    private var loadTask: Task<QueueSnapshot?, Error>?
    private var loadOwner: UUID?

    init(fileURL: URL, legacy: QueueLegacyState = QueueLegacyState(), readOnly: Bool = false,
         beforeLoad: (@Sendable () async throws -> Void)? = nil,
         beforeCommit: (@Sendable (QueueSnapshot) async throws -> Void)? = nil,
         writeStaged: @escaping @Sendable (Data, URL) throws -> Void = { data, url in try data.write(to: url) }) {
        self.fileURL = fileURL
        self.legacy = legacy
        self.readOnly = readOnly
        self.beforeLoad = beforeLoad
        self.beforeCommit = beforeCommit
        self.writeStaged = writeStaged
    }

    func load() async throws -> QueueSnapshot? {
        try Task.checkCancellation()
        if loaded { return latest }
        let task: Task<QueueSnapshot?, Error>
        let owner: UUID
        if let existing = loadTask, let existingOwner = loadOwner {
            task = existing
            owner = existingOwner
        } else {
            owner = UUID()
            task = Task { try await self.readOrMigrate() }
            loadTask = task
            loadOwner = owner
        }
        return try await withTaskCancellationHandler {
            do {
                let value = try await task.value
                try Task.checkCancellation()
                if !loaded { latest = value; loaded = true }
                if loadOwner == owner { loadTask = nil; loadOwner = nil }
                return latest
            } catch {
                if loadOwner == owner { loadTask = nil; loadOwner = nil }
                throw error
            }
        } onCancel: { task.cancel() }
    }

    func write(_ snapshot: QueueSnapshot) async throws -> QueuePersistenceReceipt {
        try Task.checkCancellation()
        guard !readOnly else { throw QueuePersistenceError.readOnly }
        try validate(snapshot)
        _ = try await load()
        if let latest, snapshot.revision <= latest.revision { return receipt(latest) }
        if let beforeCommit { try await beforeCommit(snapshot) }
        try Task.checkCancellation()
        // An injected await permits a newer actor request to commit first.
        if let latest, snapshot.revision <= latest.revision { return receipt(latest) }
        try commit(snapshot)
        latest = snapshot
        return receipt(snapshot)
    }

    private func readOrMigrate() async throws -> QueueSnapshot? {
        if let beforeLoad { try await beforeLoad() }
        try Task.checkCancellation()
        let manager = FileManager.default
        if manager.fileExists(atPath: fileURL.path) {
            // Any existing unreadable/corrupt/unsupported file remains authoritative evidence.
            let value = try JSONDecoder().decode(QueueSnapshot.self, from: Data(contentsOf: fileURL))
            try validate(value)
            return value
        }
        guard legacy.queueData != nil || legacy.currentItemData != nil else { return nil }
        let decoder = JSONDecoder()
        let queue = try legacy.queueData.map { try decoder.decode([QueueItem].self, from: $0) } ?? []
        let current = try legacy.currentItemData.map { try decoder.decode(QueueItem.self, from: $0) }
        let heard = legacy.heardItemID == current?.id ? legacy.heardSeconds : 0
        let value = QueueSnapshot(revision: 1, queue: queue, currentItem: current,
                                  position: legacy.position, playbackEventTime: legacy.playbackEventTime ?? .distantPast,
                                  heardSinceStart: heard, leftByNext: legacy.leftByNext)
        try validate(value)
        if !readOnly {
            if let beforeCommit { try await beforeCommit(value) }
            try Task.checkCancellation()
            try commit(value)
        }
        return value
    }

    func compatibilityMirror(for revision: UInt64) throws -> QueueLegacyState? {
        guard let latest, latest.revision == revision else { return nil }
        let encoder = JSONEncoder()
        return QueueLegacyState(queueData: try encoder.encode(latest.queue),
                                currentItemData: try latest.currentItem.map { try encoder.encode($0) },
                                position: latest.position, playbackEventTime: latest.playbackEventTime,
                                heardItemID: latest.currentItem?.id, heardSeconds: latest.heardSinceStart,
                                leftByNext: latest.leftByNext)
    }

    private func validate(_ value: QueueSnapshot) throws {
        guard value.version == 1 else { throw QueuePersistenceError.unsupportedVersion(value.version) }
        guard value.position.isFinite, value.heardSinceStart.isFinite,
              value.playbackEventTime.timeIntervalSince1970.isFinite else { throw QueuePersistenceError.invalidSnapshot }
    }

    private func receipt(_ value: QueueSnapshot) -> QueuePersistenceReceipt {
        var exact: Set<QueueDiscoveryEventReceipt> = []
        if value.discoveryEvents.keys.contains(where: { $0.hasPrefix("yourpods-discovery-sha256-v1:") }) {
            for item in value.queue + [value.currentItem].compactMap({ $0 }) {
                let key = QueueDiscoveryEventReceipt.snapshotKey(feedURL: item.podcastUrl,
                    episodeGUID: item.id, audioURL: item.audioUrl)
                guard let eventID = value.discoveryEvents[key] else { continue }
                exact.insert(QueueDiscoveryEventReceipt(feedURL: item.podcastUrl, episodeGUID: item.id,
                    audioURL: item.audioUrl, eventID: eventID))
            }
        }
        return QueuePersistenceReceipt(revision: value.revision,
            includedDiscoveryEventIDs: Set(value.discoveryEvents.values), includedDiscoveryEvents: exact)
    }

    private func commit(_ value: QueueSnapshot) throws {
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(value)
        let manager = FileManager.default
        let directory = fileURL.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(".queue-\(UUID().uuidString).tmp")
        defer { try? manager.removeItem(at: staged) }
        try writeStaged(data, staged)
        try Task.checkCancellation()
        // Detect an injected/partial writer that returned without throwing as well.
        guard try Data(contentsOf: staged) == data else { throw QueuePersistenceError.invalidSnapshot }
        if manager.fileExists(atPath: fileURL.path) {
            _ = try manager.replaceItemAt(fileURL, withItemAt: staged)
        } else {
            try manager.moveItem(at: staged, to: fileURL)
        }
    }
}

/// Cancellation ends a caller's wait without cancelling shared launch restoration.
/// The lock protects the result/continuation race between cancellation and task completion.
// Concurrency-safety: every access to result and continuation is protected by lock; continuations resume after unlocking.
private final class QueueTaskWaitState<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var continuation: CheckedContinuation<Value, Error>?

    func install(_ continuation: CheckedContinuation<Value, Error>) {
        lock.lock()
        let result = result
        if result == nil { self.continuation = continuation }
        lock.unlock()
        if let result { continuation.resume(with: result) }
    }

    func finish(_ result: Result<Value, Error>) {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return }
        self.result = result
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

enum QueueTaskWait {
    static func value<Value: Sendable>(of task: Task<Value, Error>) async throws -> Value {
        let state = QueueTaskWaitState<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.install(continuation)
                Task { state.finish(await task.result) }
            }
        } onCancel: {
            state.finish(.failure(CancellationError()))
        }
    }
}
