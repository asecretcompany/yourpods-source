import Foundation
import OSLog

/// Sources stay on the main actor and never enter the transferable payload.
@MainActor
enum EpisodeDragSource {
    case episode(Episode)
    case preview(QueueItem)
    case favorite(guid: String)
}

/// Owns the short-lived sources behind private episode drag tokens.
@MainActor
final class EpisodeDragStore {
    private struct Record {
        let id: UUID
        let source: EpisodeDragSource
        let profileID: String?
        let registeredAt: TimeInterval
    }

    private let now: () -> TimeInterval
    private var records: [Record] = []
    private let logger = Logger(subsystem: "com.yourpods", category: "queue")

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    /// Retains a source for a drag in the supplied active profile.
    func register(_ source: EpisodeDragSource, profileID: String?) -> EpisodeDragToken {
        let uptime = now()
        records.removeAll { uptime - $0.registeredAt >= 600 }
        if records.count == 32 { records.removeFirst() }
        let token = EpisodeDragToken(id: UUID())
        records.append(Record(id: token.id, source: source, profileID: profileID, registeredAt: uptime))
        return token
    }

    /// Resolves a complete drag batch once, preserving its supplied order.
    /// Rejected batches also discard their known tokens so a failed gesture cannot replay.
    func consume(_ tokens: [EpisodeDragToken], profileID: String?) -> [EpisodeDragSource]? {
        let requestedIDs = Set(tokens.map(\.id))
        defer { records.removeAll { requestedIDs.contains($0.id) } }
        let uptime = now()
        let requested = tokens.compactMap { token in records.first { $0.id == token.id } }
        guard requestedIDs.count == tokens.count,
              requested.count == tokens.count,
              requested.allSatisfy({ $0.profileID == profileID && uptime - $0.registeredAt < 600 })
        else {
            logger.debug("Rejected invalid episode drag session")
            return nil
        }
        return requested.map(\.source)
    }

    /// Releases all outstanding drag sources.
    func invalidate() {
        records.removeAll()
    }
}
