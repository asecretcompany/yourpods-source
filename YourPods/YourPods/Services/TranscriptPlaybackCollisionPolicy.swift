import Foundation

enum TranscriptPlaybackCollisionPolicy {
    static func permits(_ item: QueueItem, current: QueueItem?, queue: [QueueItem]) -> Bool {
        guard !item.id.isEmpty, !item.podcastUrl.isEmpty else { return false }
        func collides(_ candidate: QueueItem) -> Bool {
            candidate.id == item.id && candidate.podcastUrl != item.podcastUrl
        }
        return (current.map { !collides($0) } ?? true)
            && !queue.contains(where: collides)
    }
}
