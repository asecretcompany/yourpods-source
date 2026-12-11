import Foundation
import SwiftData

/// The one-time "has this listener ever listened?" check behind the "Get started" card's "Play an episode" step, for a
/// library older than the played latch (`SettingsManager.recordPlaybackStarted`). Run once at launch while the latch has no
/// answer; it reads the store and never writes it.
enum GetStartedListeningCheck {
    /// Any Episode with listenedSeconds > 0 or isPlayed. fetchCount, fetchLimit 1, its own ModelContext.
    ///
    /// Off the main actor (no synchronous SwiftData on main). Reads only: nothing here inserts, changes or saves.
    @concurrent nonisolated static func hasListening(in container: ModelContainer) async throws -> Bool {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.listenedSeconds > 0 || $0.isPlayed })
        descriptor.fetchLimit = 1
        return try context.fetchCount(descriptor) > 0
    }
}

extension GetStartedIsolationNote {
    /// Whether any of the followed podcasts `podcastIDs` has its feed address on a host of ours (`isOurHost`), for the isolation
    /// note on the "Get started" card. Off the main actor on its own `ModelContext`, reading the podcasts' addresses only; podcasts in
    /// the store that are not among `podcastIDs` don't count. Nil when a followed podcast isn't found (not saved yet, or gone): its
    /// feed is unknown, and unknown hides the note. Reads only: nothing here inserts, changes or saves.
    @concurrent nonisolated static func followsFeedOnOurHost(_ podcastIDs: [PersistentIdentifier],
                                                            in container: ModelContainer) async throws -> Bool? {
        let followed = Set(podcastIDs)
        guard !followed.isEmpty else { return false }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<Podcast>()
        descriptor.propertiesToFetch = [\.url]
        let found = try context.fetch(descriptor).filter { followed.contains($0.persistentModelID) }
        guard found.count == followed.count else { return nil }
        return found.contains { isOurHost($0.url) }
    }
}
