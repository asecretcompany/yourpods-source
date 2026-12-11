// YourPodsTests/ImportTestDoubles.swift
import XCTest
@testable import YourPods

/// The library side of an import, in memory.
@MainActor
final class FakeImportLibrary: ImportLibrary {
    var activeProfileId: String? = "profile-1"
    var hasSyncClient = false
    var feedURLs: [String] = []
    var guids: Set<String> = []
    var pending: Set<String> = []
    /// Whether a sync clears the pending adds, as a confirmed push does.
    var syncClearsPending = true
    /// `wasCancelled` is the cancellation state the add finished under. The real add stores a show whatever its task
    /// does, but applies the show's settings, folder and auto-hide only while the task is not cancelled
    /// (`PodcastManager.addImportedPodcast`), so a cancelled add is a half-added show.
    private(set) var added: [(url: String, folder: String?, credentials: FeedCredentials?, sortOrder: Int,
                              settings: PodcastSettings?, wasCancelled: Bool)] = []
    private(set) var syncCount = 0
    /// The URLs stored when each sync ran: what that sync could send.
    private(set) var addedAtSync: [[String]] = []
    /// URLs whose add waits for `releaseAdd(_:)`. Unlike the fetcher's gate it ignores cancellation: the real add is
    /// mid-persist and runs to its end whatever its task does.
    var gatedAdds: Set<String> = []
    /// URLs whose add is refused (the real add answers `false` when the store won't take the show), after any gate.
    var failingAdds: Set<String> = []
    private var releasedAdds: Set<String> = []
    private var waitingAdds: [String: CheckedContinuation<Void, Never>] = [:]

    var addedURLs: [String] { added.map { $0.url } }

    func subscribedFeedURLs() -> Set<String> { Set(feedURLs) }
    func subscribedPodcastGuids() -> Set<String> { guids }

    func addImportedPodcast(_ payload: NewPodcastPayload, credentials: FeedCredentials?,
                            settings: PodcastSettings?, groupName: String?) async -> Bool {
        if gatedAdds.contains(payload.url), !releasedAdds.contains(payload.url) {
            await withCheckedContinuation { waitingAdds[payload.url] = $0 }
        }
        if failingAdds.contains(payload.url) { return false }
        pending.insert(payload.url)
        feedURLs.append(payload.url)
        if let guid = payload.parsed.podcastGuid { guids.insert(guid) }
        added.append((payload.url, groupName, credentials, payload.sortOrder, settings, Task.isCancelled))
        return true
    }

    func isAddWaiting(_ url: String) -> Bool { waitingAdds[url] != nil }

    func releaseAdd(_ url: String) {
        releasedAdds.insert(url)
        waitingAdds.removeValue(forKey: url)?.resume()
    }

    func pendingSubscriptionAdds() -> Set<String> { pending }

    func syncAfterImport() async {
        syncCount += 1
        addedAtSync.append(addedURLs)
        if syncClearsPending { pending.removeAll() }
    }
}

/// Answers feeds by URL. A gated URL waits until `release(_:)` or until its task is cancelled.
actor GatedImportFetcher: ImportFeedFetching {
    enum Answer: Sendable {
        case feed(ParsedPodcast, [ParsedEpisode])
        case failure(any Error)
    }

    private var answers: [String: Answer]
    private var gated: Set<String>
    private var released: Set<String> = []
    private var waiting: [String: CheckedContinuation<Void, Never>] = [:]
    private(set) var fetched: [String] = []

    init(answers: [String: Answer], gated: Set<String> = []) {
        self.answers = answers
        self.gated = gated
    }

    func setAnswer(_ answer: Answer, for url: String) { answers[url] = answer }
    func isWaiting(_ url: String) -> Bool { waiting[url] != nil }
    func fetchCount(_ url: String) -> Int { fetched.filter { $0 == url }.count }

    func release(_ url: String) {
        released.insert(url)
        waiting.removeValue(forKey: url)?.resume()
    }

    /// Closes the gate again on a URL that was already released, so its next fetch waits (a re-fetch at a queue turn).
    func regate(_ url: String) {
        gated.insert(url)
        released.remove(url)
    }

    func invalidateValidators(for urls: [String]) async {}

    func fetchFeed(url feedUrl: String, authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        fetched.append(feedUrl)
        if gated.contains(feedUrl) {
            await withTaskCancellationHandler {
                await waitForRelease(feedUrl)
            } onCancel: {
                Task { await self.release(feedUrl) }
            }
        }
        switch answers[feedUrl] ?? .failure(RSSError.httpError(404)) {
        case .feed(let podcast, let episodes): return (podcast, episodes)
        case .failure(let error): throw error
        }
    }

    func fetchPage(url: String) async throws -> Data { throw RSSError.httpError(404) }

    private func waitForRelease(_ url: String) async {
        guard !released.contains(url) else { return }
        await withCheckedContinuation { waiting[url] = $0 }
    }
}

struct FakeAppleResolver: AppleShowResolving {
    let answers: [Int: AppleShowResolution]
    func resolve(_ ids: [Int]) async -> [Int: AppleShowResolution] {
        Dictionary(uniqueKeysWithValues: ids.map { ($0, answers[$0] ?? .notFound(nil)) })
    }
}

/// One playable episode, so a feed counts as a podcast.
func importEpisode(_ url: String) -> ParsedEpisode {
    ParsedEpisode(guid: url + "#1", title: "Episode", audioUrl: url + "/1.mp3")
}

func importFeed(_ title: String, url: String, guid: String? = nil, newFeedUrl: String? = nil,
                author: String? = nil) -> GatedImportFetcher.Answer {
    .feed(ParsedPodcast(title: title, author: author, newFeedUrl: newFeedUrl, podcastGuid: guid), [importEpisode(url)])
}

/// Polls with `Task.yield()` against a 10-second deadline; never sleeps.
@MainActor
func importWaitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                     _ condition: () async -> Bool) async {
    let deadline = Date().addingTimeInterval(10)
    while !(await condition()) {
        if Date() > deadline { XCTFail("timed out waiting for \(what)", file: file, line: line); return }
        await Task.yield()
    }
}
