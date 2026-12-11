import Foundation
import os

/// The Ultra example the "Get started" card opens in the app.
/// Ultra results draw only on library episodes, so the example opens in the app only when the showcase podcast is followed; every
/// other listener (not followed, no showcase list this session, offline, no YourPods client) gets the web example instead.
enum GetStartedExample {
    /// The episode the card opens: among `candidates` whose guid is in `ready`, the one published last. A missing date sorts oldest,
    /// and a tie goes to the lexicographically smallest guid, so the same library always opens the same episode. Nil when none is ready.
    static func newestReadyGuid(_ candidates: [(guid: String, published: Date?)], ready: Set<String>) -> String? {
        candidates
            .filter { ready.contains($0.guid) }
            .min { lhs, rhs in
                let left = lhs.published ?? .distantPast
                let right = rhs.published ?? .distantPast
                return left != right ? left > right : lhs.guid < rhs.guid
            }?
            .guid
    }

    /// The followed podcast that is the showcase `example`, matched by feed key so any spelling of its address finds it; nil when
    /// there is no example or it is not followed. The card passes `UltraStore.showcaseExample`, which is nil without a YourPods client,
    /// so a Vault or own-server listener never gets the in-app route. The answer is the library's podcast, whose own `url` the card
    /// then uses for every lookup.
    static func followedShowcase(_ example: UltraShowcaseFeed?, in subscriptions: [Podcast]) -> Podcast? {
        guard let example, let key = UltraFeedKey.key(example.feedUrl) else { return nil }
        return subscriptions.first { !$0.isDeleted && UltraFeedKey.key($0.url) == key }
    }
}

/// One tap on the in-app Ultra example at a time. The tap reads the showcase podcast's Ultra states,
/// then asks the library once, off the main actor, for the podcast's newest episode among the ready ones; both await. While they do,
/// the button waits (`isOpening`). The answer is dropped when the card has left the screen or presented a sheet of its own
/// (`cancel()`, which also cancels the task so no retry runs) or when the podcast is no longer in the library (a sync can unfollow
/// it, and delete its rows, during the read).
///
/// The library read gives up when a save lands while it is suspended; it is retried through `NoteEpisodeLink.resolving`. Answered
/// with an episode: open it. Answered "none in the library", or interrupted on every attempt: open the podcast's page. The card owns
/// one in `@State` and performs the answer; this type touches no store and no navigation itself.
@MainActor @Observable
final class GetStartedExampleOpening {
    /// What the card does with a tap.
    enum Outcome: Equatable {
        /// Another tap is still reading: nothing to do.
        case busy
        /// The answer no longer applies; the reason is for the log.
        case dropped(String)
        /// Open the podcast's library page; the reason is for the log.
        case page(String)
        /// Open this library episode, the newest ready one.
        case episode(guid: String)
    }

    /// The reads a tap makes, as closures so a test can script them. Every one runs on the main actor.
    struct Steps {
        /// Reads the podcast's Ultra states (`UltraStore.loadFeed`).
        var loadFeed: @MainActor (String) async -> Void
        /// The guids the read says are ready.
        var readyGuids: @MainActor (String) -> Set<String>
        /// One attempt at the library's newest episode of the podcast among these guids
        /// (`PodcastManager.newestLibraryEpisode`); nil when the attempt was interrupted.
        var newest: @MainActor (Set<String>) async -> NewestLibraryEpisode?
        /// Whether the showcase podcast is still a live library podcast, asked after the reads.
        var podcastIsLive: @MainActor () -> Bool
    }

    /// A tap is reading: the button waits and says so.
    private(set) var isOpening = false
    /// Bumped by every tap and every `cancel()`; a tap's answer counts only while it is still the latest.
    @ObservationIgnored private var generation = 0
    /// The task `start` runs, cancelled by `cancel()`.
    @ObservationIgnored private var inFlight: Task<Void, Never>?

    private static let logger = Logger(subsystem: "com.yourpods", category: "getStarted")

    /// The card left the screen or presented a sheet of its own: whatever is in flight is dropped, its task cancelled, and the
    /// button is free.
    func cancel() {
        generation += 1
        inFlight?.cancel()
        inFlight = nil
        isOpening = false
    }

    /// Runs a tap in a task this type keeps, so `cancel()` can stop it, and hands the answer to `perform` unless it was cancelled.
    /// The tap is in flight from this call, before its task runs, so a second tap in the same pass is busy and `cancel()` reaches
    /// this task.
    @discardableResult
    func start(feedUrl: String, steps: Steps, perform: @escaping @MainActor (Outcome) -> Void) -> Task<Void, Never> {
        guard let mine = begin() else {
            perform(.busy)
            return Task {}
        }
        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await read(feedUrl: feedUrl, steps: steps, mine: mine)
            guard !Task.isCancelled else {
                Self.logger.notice("⟦GETSTARTED⟧ example answer dropped: its task was cancelled")
                return
            }
            perform(outcome)
        }
        inFlight = task
        return task
    }

    /// Reads, then answers the newest ready library episode, or the page when there is none or the library never answered.
    func open(feedUrl: String, steps: Steps) async -> Outcome {
        guard let mine = begin() else { return .busy }
        return await read(feedUrl: feedUrl, steps: steps, mine: mine)
    }

    /// Marks a tap in flight and names it; nil while another is.
    private func begin() -> Int? {
        guard !isOpening else { return nil }
        generation += 1
        isOpening = true
        return generation
    }

    private func read(feedUrl: String, steps: Steps, mine: Int) async -> Outcome {
        defer { if generation == mine { isOpening = false } }
        func gone() -> Bool { generation != mine || Task.isCancelled }

        await steps.loadFeed(feedUrl)
        guard !gone() else { return .dropped("the card left the screen during the Ultra read") }
        let ready = steps.readyGuids(feedUrl)
        guard !ready.isEmpty else { return .page("ready=0: no ready Ultra episode") }
        let answer = await NoteEpisodeLink.resolving(reducing: { await steps.newest(ready) })
        guard !gone() else { return .dropped("the card left the screen during the library read") }
        guard steps.podcastIsLive() else { return .dropped("the example podcast left the library during the read") }
        switch answer {
        case .episode(let guid)?:
            return .episode(guid: guid)
        case .noneInLibrary?:
            return .page("ready=\(ready.count): none of them is this podcast's alone in the library")
        case nil:
            return .page("ready=\(ready.count): the library read was interrupted on every attempt")
        }
    }
}
