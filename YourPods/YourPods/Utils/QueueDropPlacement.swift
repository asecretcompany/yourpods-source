import Foundation

/// Computes one atomic change to the upcoming queue without loading playback.
enum QueueDropPlacement {
    static func result(
        in queue: [QueueItem],
        incoming: [QueueItem],
        before destinationID: String?,
        currentID: String?
    ) -> [QueueItem]? {
        let sourceIDs = Set(incoming.map(\.id))
        guard !incoming.isEmpty,
              sourceIDs.count == incoming.count,
              Set(queue.map(\.id)).count == queue.count,
              !incoming.contains(where: { $0.isPlaylistSegment || $0.id == currentID }),
              destinationID.map({ !sourceIDs.contains($0) }) != false
        else { return nil }

        let queuedByID = Dictionary(uniqueKeysWithValues: queue.map { ($0.id, $0) })
        guard incoming.allSatisfy({ candidate in
            queuedByID[candidate.id].map { $0.podcastUrl == candidate.podcastUrl } ?? true
        }) else { return nil }

        let resolved = incoming.map { queuedByID[$0.id] ?? $0 }
        var result = queue.filter { !sourceIDs.contains($0.id) }
        let insertionIndex: Int
        if let destinationID {
            guard let index = result.firstIndex(where: { $0.id == destinationID }) else { return nil }
            insertionIndex = index
        } else {
            insertionIndex = result.endIndex
        }
        result.insert(contentsOf: resolved, at: insertionIndex)
        return result == queue ? nil : result
    }
}
