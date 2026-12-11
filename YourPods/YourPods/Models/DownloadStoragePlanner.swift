import Foundation

/// One download as the storage limit sees it.
struct DownloadStorageItem: Equatable, Sendable {
    let guid: String
    let sizeBytes: Int64
    let playedDate: Date?
    let downloadDate: Date?
    let isQueued: Bool
    let isPlaying: Bool
    let policy: DownloadCleanupPolicy
}

/// What the storage limit deletes, and whether automatic downloads must pause.
struct DownloadStoragePlan: Equatable, Sendable {
    let delete: [String]
    let autoDownloadsPaused: Bool
}

/// What the limit needs to know about one download that `DownloadManager` can't see.
struct DownloadStorageFact: Sendable, Equatable {
    let policy: DownloadCleanupPolicy
    /// The library says the episode is played, whatever `DownloadManager` recorded.
    let libraryPlayed: Bool
    /// The library has the episode and says it is unplayed. A played date left over from before the user reopened
    /// the episode must not make its download evictable: this wins over `DownloadManager.playedDates`.
    let libraryUnplayed: Bool

    init(policy: DownloadCleanupPolicy, libraryPlayed: Bool, libraryUnplayed: Bool = false) {
        self.policy = policy
        self.libraryPlayed = libraryPlayed
        self.libraryUnplayed = libraryUnplayed
    }
}

/// The inputs `DownloadManager.enforceStorageLimit()` asks `YourPodsApp` for.
struct DownloadStorageContext: Sendable {
    let limitBytes: Int64
    let queuedGuids: Set<String>
    let playingGuid: String?
    private let readFacts: @MainActor () -> [String: DownloadStorageFact]

    /// `facts` is an autoclosure: reading the library costs a store scan, so it runs only when the manager has found
    /// the downloads over the limit and asks for it through `loadFacts()`.
    init(limitBytes: Int64, queuedGuids: Set<String>, playingGuid: String?,
         facts: @autoclosure @escaping @MainActor () -> [String: DownloadStorageFact]) {
        self.limitBytes = limitBytes
        self.queuedGuids = queuedGuids
        self.playingGuid = playingGuid
        self.readFacts = facts
    }

    /// What the library says about each download. Evaluated on every call.
    @MainActor func loadFacts() -> [String: DownloadStorageFact] { readFacts() }
}

/// The played-first storage limit.
enum DownloadStoragePlanner {
    /// What to delete, oldest played first, to get `items` under `limitBytes`, and whether the limit still can't be met.
    ///
    /// Only a played download that is neither queued nor playing, and whose policy isn't Never, is a candidate. A
    /// `limitBytes` of 0 is Off.
    static func plan(items: [DownloadStorageItem], limitBytes: Int64) -> DownloadStoragePlan {
        var total = items.reduce(Int64(0)) { $0 + $1.sizeBytes }
        guard limitBytes > 0, total > limitBytes else {
            return DownloadStoragePlan(delete: [], autoDownloadsPaused: false)
        }
        let candidates = items
            .filter { $0.playedDate != nil && !$0.isQueued && !$0.isPlaying && $0.policy != .never }
            .sorted { a, b in
                if let pa = a.playedDate, let pb = b.playedDate, pa != pb { return pa < pb }
                switch (a.downloadDate, b.downloadDate) {
                case let (l?, r?) where l != r: return l < r
                case (nil, _?): return false
                case (_?, nil): return true
                default: return a.guid < b.guid
                }
            }
        var delete: [String] = []
        for item in candidates where total > limitBytes {
            delete.append(item.guid)
            total -= item.sizeBytes
        }
        return DownloadStoragePlan(delete: delete, autoDownloadsPaused: total > limitBytes)
    }
}
