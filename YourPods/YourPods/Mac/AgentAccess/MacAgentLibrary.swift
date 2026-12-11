import Foundation
import SwiftData
import YourPodsAgentKit

/// Only the app resolves handles. A new consent revision, profile or process gets a new namespace.
@MainActor
final class MacAgentLibrary {
    final class Namespace {
        let session: AgentSessionIdentity
        var references = AgentReferences()

        init(session: AgentSessionIdentity) { self.session = session }

        func handle(_ target: AgentReference) -> String { references.handle(for: target) }
        func resolve(_ handle: String) throws -> AgentReference { try references.resolve(handle) }
    }

    private let reader: MacAgentLibraryReader
    private let manager: PodcastManager
    private let audio: AudioManager
    private let settings: SettingsManager
    private var namespaces: [UUID: Namespace] = [:]

    init(podcast: PodcastManager, audio: AudioManager, settings: SettingsManager, container: ModelContainer) {
        reader = MacAgentLibraryReader(container: container)
        manager = podcast
        self.audio = audio
        self.settings = settings
    }

    static func isPublicEnclosure(_ address: String?) -> Bool { MacAgentVisibility.publicEnclosure(address) }

    private func namespace(_ context: MacAgentOperationContext) throws -> Namespace {
        guard context.allows(.readLibrary) else { throw AgentToolError.unavailable }
        if let current = namespaces[context.connectionID], current.session == context.session { return current }
        let current = Namespace(session: context.session)
        namespaces[context.connectionID] = current
        return current
    }

    private func publicSubscriptions(_ context: MacAgentOperationContext) async throws -> [Podcast] {
        guard case .podcasts(let snapshot, _) = await SiriIntentBridge.shared.perform(.getPodcasts) else {
            throw AgentToolError.notReady
        }
        guard context.allows(.readLibrary) else { throw AgentToolError.unavailable }
        let publicFeeds = Set(MacAgentVisibility.publicShows(snapshot).map(\.feedUrl))
        let subscriptions = manager.subscriptions
        let counts = Dictionary(grouping: subscriptions, by: \.url)
        return subscriptions.filter { publicFeeds.contains($0.url) && counts[$0.url]?.count == 1
            && !$0.requiresAuth && $0.feedUsername == nil }
    }

    private func show(for target: AgentReference, in shows: [Podcast]) throws -> Podcast {
        guard case .podcast(let feed) = target, let show = shows.first(where: { $0.url == feed })
        else { throw AgentToolError.unavailable }
        return show
    }

    private func projection(for handle: String, context: MacAgentOperationContext) async throws -> MacAgentLibraryReader.Projection {
        let space = try namespace(context)
        guard case let .episode(feed, guid) = try space.resolve(handle) else { throw AgentToolError.unavailable }
        _ = try show(for: .podcast(feed), in: await publicSubscriptions(context))
        let result = try await reader.episode(feed: feed, guid: guid)
        _ = try show(for: .podcast(feed), in: await publicSubscriptions(context))
        return result
    }

    func episode(for handle: String, context: MacAgentOperationContext) async throws -> QueueItem {
        try await projection(for: handle, context: context).item
    }

    func latest(for handle: String, context: MacAgentOperationContext) async throws -> QueueItem {
        let target = try namespace(context).resolve(handle)
        let show = try show(for: target, in: await publicSubscriptions(context))
        let result = try await reader.latest(feed: show.url)
        _ = try self.show(for: target, in: await publicSubscriptions(context))
        return result
    }

    func queueRow(for handle: String, context: MacAgentOperationContext) async throws -> QueueItem {
        guard case let .queueRow(feed, guid, source) = try namespace(context).resolve(handle)
        else { throw AgentToolError.unavailable }
        let episode = try await reader.episode(feed: feed, guid: guid)
        guard episode.item.audioUrl == source,
              try await publicSubscriptions(context).contains(where: { $0.url == feed }) else {
            throw AgentToolError.unavailable
        }
        let matches = audio.queue.filter { $0.id == guid }
        guard matches.count == 1, let row = matches.first, row.podcastUrl == feed, row.audioUrl == source,
              row.canPublishSystemFeedIdentity, Self.isPublicEnclosure(source) else { throw AgentToolError.unavailable }
        return row
    }

    func read(_ call: AgentToolCall, context: MacAgentOperationContext) async throws -> AgentJSONValue {
        let space = try namespace(context)
        switch call {
        case .getQueue, .getNowPlaying, .getNextEpisode:
            return try await playerRead(call, context: context, space: space)
        default: break
        }
        if case .getEpisode(let handle) = call {
            let item = try await projection(for: handle, context: context)
            return .object(["item": episodeRecord(item, space: space)])
        }
        let shows = try await publicSubscriptions(context)
        switch call {
        case .listPodcasts(let page):
            let rows = shows.map { show -> (String, AgentJSONValue) in
                let id = space.handle(.podcast(show.url))
                return (id, .object(["podcast_id": .string(id), "title": Self.title(show.title, ids: [show.url])]))
            }
            return try Self.page(rows, collection: "shows", page: page, space: space)
        case let .listEpisodes(handle, page):
            let show = try show(for: space.resolve(handle), in: shows)
            var after: String?
            var expected: Int?
            if let cursor = page.cursor {
                guard case let .cursor(collection, last, version) = try space.resolve(cursor), collection == handle,
                      case let .episode(feed, guid) = try space.resolve(last), feed == show.url else {
                    throw AgentToolError.unavailable
                }
                after = guid
                expected = version
            }
            let batch = try await reader.browse(feed: show.url, order: show.effectiveSettings.resolvedEpisodeSortOrder,
                hidePlayed: settings.hidePlayedEpisodes, hidden: manager.episodeActionSync.hiddenEpisodeGuids,
                showHidden: UserDefaults.standard.bool(forKey: "showHiddenEpisodes"), after: after, expected: expected,
                limit: page.limit, deadline: context.deadline)
            _ = try self.show(for: space.resolve(handle), in: await publicSubscriptions(context))
            var next = AgentJSONValue.null
            if let last = batch.items.last?.item, let revision = batch.nextRevision {
                let item = space.handle(.episode(feed: last.podcastUrl, guid: last.id))
                next = .string(space.handle(.cursor(collection: handle, after: item, revision: revision)))
            }
            return .object(["items": .array(batch.items.map { episodeRecord($0, space: space) }), "next_cursor": next])
        case let .searchEpisodes(query, descriptions, limit):
            let matches = try await reader.search(feeds: shows.map(\.url), query: query, descriptions: descriptions, limit: limit,
                                                  deadline: context.deadline)
            let visible = Set(try await publicSubscriptions(context).map(\.url))
            return .object(["items": .array(matches.filter { visible.contains($0.item.podcastUrl) }
                .map { episodeRecord($0, space: space) })])
        default: throw AgentToolError.invalidArguments
        }
    }

    private static func title(_ text: String, ids: [String]) -> AgentJSONValue {
        MacAgentVisibility.display(text, identifiers: ids).map(AgentJSONValue.string) ?? .null
    }

    private func episodeRecord(_ episode: MacAgentLibraryReader.Projection, space: Namespace) -> AgentJSONValue {
        let item = episode.item
        return record(feed: item.podcastUrl, guid: item.id, source: item.audioUrl, title: item.title,
                      showTitle: item.podcastTitle, date: item.pubDate, played: item.isPlayed,
                      duration: item.durationSeconds, position: episode.listened, space: space)
    }

    private func record(feed: String, guid: String, source: String, title: String, showTitle: String,
                        date: Date?, played: Bool, duration: Int?, position: Int, space: Namespace) -> AgentJSONValue {
        let ids = [feed, guid, source]
        return .object([
            "episode_id": .string(space.handle(.episode(feed: feed, guid: guid))),
            "podcast_id": .string(space.handle(.podcast(feed))), "title": Self.title(title, ids: ids),
            "podcast_title": Self.title(showTitle, ids: ids), "is_played": .bool(played),
            "date": date.map { .string($0.ISO8601Format()) } ?? .null,
            "duration_seconds": duration.flatMap { $0 > 0 ? .int($0) : nil } ?? .null,
            "position_seconds": position >= 0 ? .int(position) : .null
        ])
    }

    private func queueRecord(_ item: QueueItem, snapshot: EpisodeSnapshot, shows: [Podcast], eligible: Set<MacAgentVerifiedSource>, space: Namespace)
        -> AgentJSONValue? {
        guard let show = shows.first(where: { $0.url == item.podcastUrl }),
              item.id == snapshot.guid, item.audioUrl == snapshot.audioUrl, item.podcastUrl == snapshot.podcastUrl,
              Self.isPublicEnclosure(item.audioUrl) else { return nil }
        let source = item.episodeOfClip ?? item
        guard eligible.contains(Self.sourceIdentity(source)) else { return nil }
        if let source = item.episodeOfClip {
            guard source.canPublishSystemFeedIdentity else { return nil }
            return .object(["kind": .string("clip"), "title": Self.title(item.upNextTitle,
                ids: [source.id, item.id, item.audioUrl, item.podcastUrl])])
        }
        guard item.canPublishSystemFeedIdentity, snapshot.isPublishableToSystem,
              case .object(var values) = record(feed: show.url, guid: item.id, source: item.audioUrl,
                title: snapshot.title, showTitle: show.title, date: snapshot.pubDate, played: snapshot.isPlayed,
                duration: snapshot.durationSeconds, position: snapshot.positionSeconds, space: space)
        else { return nil }
        values["kind"] = .string("episode")
        return .object(values)
    }

    private func playerRead(_ call: AgentToolCall, context: MacAgentOperationContext, space: Namespace) async throws -> AgentJSONValue {
        do { try await audio.awaitQueueRestoration() } catch { throw AgentToolError.notReady }
        guard context.allows(.readLibrary) else { throw AgentToolError.unavailable }
        let command: SiriIntentCommand
        switch call {
        case .getQueue: command = .getQueue
        case .getNowPlaying: command = .getCurrentEpisode
        case .getNextEpisode: command = .whatsNext
        default: throw AgentToolError.invalidArguments
        }
        let outcome = await SiriIntentBridge.shared.perform(command)
        guard context.allows(.readLibrary) else { throw AgentToolError.unavailable }
        guard audio.queueRestorationState == .ready else { throw AgentToolError.notReady }
        let candidates = try playerItems(for: call)
        let eligible = try await reader.matchingSources(candidates, deadline: context.deadline)
        let shows = try await publicSubscriptions(context)
        guard audio.queueRestorationState == .ready else { throw AgentToolError.notReady }
        let currentItems = try playerItems(for: call)
        guard candidates.count == currentItems.count,
              zip(candidates, currentItems).allSatisfy({ Self.samePlayerSource($0.0, $0.1) })
        else { throw AgentToolError.notReady }
        if case let .getQueue(page) = call {
            guard case .episodes(let snapshots, _) = outcome, snapshots.count == currentItems.count
            else { throw AgentToolError.notReady }
            var rows: [(String, AgentJSONValue)] = []
            let counts = Dictionary(grouping: currentItems, by: \.id)
            for (item, snap) in zip(currentItems, snapshots) {
                guard counts[item.id]?.count == 1,
                      case .object(var fields) = queueRecord(item, snapshot: snap, shows: shows, eligible: eligible, space: space) else { continue }
                let row = space.handle(.queueRow(feed: item.podcastUrl, guid: item.id, audio: item.audioUrl))
                if !item.isClipRow { fields["queue_item_id"] = .string(row) }
                rows.append((row, .object(fields)))
            }
            return try Self.page(rows, collection: "queue", page: page, space: space)
        }
        guard let current = currentItems.first else { return .object(["item": .null]) }
        guard case .episode(let snap, _) = outcome else { throw AgentToolError.notReady }
        guard case .object(var fields) = queueRecord(current, snapshot: snap, shows: shows, eligible: eligible, space: space) else {
            return .object(["item": .null])
        }
        if call == .getNowPlaying { fields["is_playing"] = .bool(audio.isPlaying) }
        return .object(["item": .object(fields)])
    }

    private func playerItems(for call: AgentToolCall) throws -> [QueueItem] {
        switch call {
        case .getQueue: audio.queue
        case .getNowPlaying: [audio.currentItem].compactMap { $0 }
        case .getNextEpisode: [audio.episodeNextWillPlay].compactMap { $0 }
        default: throw AgentToolError.invalidArguments
        }
    }

    private static func sourceIdentity(_ item: QueueItem) -> MacAgentVerifiedSource {
        .init(feed: item.podcastUrl, guid: item.id, audioURL: item.audioUrl)
    }

    private static func samePlayerSource(_ lhs: QueueItem, _ rhs: QueueItem) -> Bool {
        lhs.matchesExactSource(rhs)
            && lhs.episodeOfClip.map(sourceIdentity) == rhs.episodeOfClip.map(sourceIdentity)
    }

    private static func page(_ rows: [(String, AgentJSONValue)], collection: String, page: AgentPage,
                             space: Namespace) throws -> AgentJSONValue {
        let ids = rows.map(\.0)
        let revision = ids.hashValue
        var offset = 0
        if let cursor = page.cursor {
            guard case let .cursor(key, after, version) = try space.resolve(cursor), key == collection,
                  version == revision, let last = ids.firstIndex(of: after) else { throw AgentToolError.unavailable }
            offset = last + 1
        }
        let batch = rows.dropFirst(offset).prefix(page.limit)
        let next = batch.last.flatMap { last in
            offset + batch.count < rows.count ? space.handle(.cursor(collection: collection, after: last.0, revision: revision)) : nil
        }
        return .object(["items": .array(batch.map(\.1)), "next_cursor": next.map(AgentJSONValue.string) ?? .null])
    }

}
