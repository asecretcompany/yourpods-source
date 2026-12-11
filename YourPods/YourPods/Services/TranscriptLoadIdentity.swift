import Foundation

struct TranscriptLoadIdentity: Hashable, Sendable {
    let episodeID: TranscriptEpisodeID
    let source: TranscriptReaderSource
    let preferenceRevision: UInt64
    let requestToken: UInt64
}

/// Each caller retains its own owner and cancels tasks when replacing requests.
struct TranscriptLoadOwnership: Sendable {
    private(set) var currentIdentity: TranscriptLoadIdentity?
    private var nextToken: UInt64 = 0

    /// Capture ownership before awaiting metadata or transcript content.
    mutating func begin(episodeID: TranscriptEpisodeID, source: TranscriptReaderSource = .publisher,
                        preferenceRevision: UInt64 = 0) -> TranscriptLoadIdentity {
        nextToken += 1
        let identity = TranscriptLoadIdentity(episodeID: episodeID, source: source,
                                              preferenceRevision: preferenceRevision, requestToken: nextToken)
        currentIdentity = identity
        return identity
    }

    /// Check captured ownership immediately before publishing a load result.
    func owns(_ identity: TranscriptLoadIdentity) -> Bool { currentIdentity == identity }

    /// Revoke pending publication when the caller dismisses or changes selection.
    mutating func invalidate() { currentIdentity = nil }
}
