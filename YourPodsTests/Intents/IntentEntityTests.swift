import XCTest
@testable import YourPods

@MainActor
final class IntentEntityTests: XCTestCase {

    override func tearDown() async throws {
        SiriIntentBridge.shared.handler = nil
        try await super.tearDown()
    }

    private func stubPodcasts(_ snaps: [PodcastSnapshot]) {
        SiriIntentBridge.shared.handler = { command in
            command == .getPodcasts ? .podcasts(snaps, dialog: "") : .failure(message: "unexpected \(command)")
        }
    }

    private let pods = [
        PodcastSnapshot(feedUrl: "https://feed/atp", title: "Accidental Tech Podcast",
                        author: "ATP", artworkUrl: nil),
        PodcastSnapshot(feedUrl: "https://feed/talk", title: "The Talk Show",
                        author: nil, artworkUrl: nil),
    ]

    // MARK: - PodcastEntityQuery

    func test_suggestedEntities_returnsAllSubscriptions() async throws {
        stubPodcasts(pods)
        let result = try await PodcastEntityQuery().suggestedEntities()
        XCTAssertEqual(result.map(\.id), ["https://feed/atp", "https://feed/talk"])
    }

    func test_entitiesForIdentifiers_filtersById() async throws {
        stubPodcasts(pods)
        let result = try await PodcastEntityQuery().entities(for: ["https://feed/talk"])
        XCTAssertEqual(result.map(\.title), ["The Talk Show"])
    }

    func test_entitiesMatchingString_matchesTitleCaseInsensitive() async throws {
        stubPodcasts(pods)
        let result = try await PodcastEntityQuery().entities(matching: "tech")
        XCTAssertEqual(result.map(\.title), ["Accidental Tech Podcast"])
    }

    func test_suggestedEntities_returnsEmpty_whenBridgeFails() async throws {
        SiriIntentBridge.shared.handler = nil
        let result = try await PodcastEntityQuery().suggestedEntities()
        XCTAssertTrue(result.isEmpty)   // log-and-continue: never throw at Siri
    }

    // MARK: - EpisodeEntity

    func test_episodeEntity_compositeIdAndDerivedProperties() {
        let snap = EpisodeSnapshot(guid: "g1", podcastUrl: "https://feed/atp",
                                   title: "Ep", podcastTitle: "ATP",
                                   audioUrl: "https://a/1.mp3", artworkUrl: nil,
                                   durationSeconds: 600, positionSeconds: 90,
                                   isPlayed: false, pubDate: nil)
        let entity = EpisodeEntity(snapshot: snap)
        XCTAssertEqual(entity.id, "https://feed/atp|g1")
        XCTAssertEqual(entity.remainingSeconds, 510)
        XCTAssertTrue(entity.deepLink.hasPrefix("yourpods://episode?"))
        XCTAssertTrue(entity.deepLink.contains("guid=g1"))
    }

    func test_episodeEntityQuery_suggestedEntities_returnsQueue() async throws {
        let snap = EpisodeSnapshot(guid: "g1", podcastUrl: "f", title: "Ep",
                                   podcastTitle: "P", audioUrl: "a", artworkUrl: nil,
                                   durationSeconds: 0, positionSeconds: 0,
                                   isPlayed: false, pubDate: nil)
        SiriIntentBridge.shared.handler = { command in
            command == .getQueue ? .episodes([snap], dialog: "") : .failure(message: "unexpected")
        }
        let result = try await EpisodeEntityQuery().suggestedEntities()
        XCTAssertEqual(result.map(\.id), ["f|g1"])
    }

    @available(iOS 27, macOS 27, *)
    func test_audioSchemaEntities_preserveFeedAndEpisodeIdentityWithMappedFields() {
        let show = SchemaShow(snapshot: PodcastSnapshot(
            feedUrl: "https://example.test/feed", title: "The Show",
            author: "An author, not a description", artworkUrl: "https://example.test/art.png"))
        XCTAssertEqual(show.id, "https://example.test/feed")
        XCTAssertEqual(show.title, "The Show")
        XCTAssertNil(show.showDescription)

        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let cases: [(seconds: Int, expected: Double?)] = [(502, 502), (0, nil), (-1, nil)]
        for entry in cases {
            let episode = SchemaEpisode(snapshot: EpisodeSnapshot(
                guid: "guid|part", podcastUrl: "https://example.test/feed", title: "Exact episode",
                podcastTitle: "The Show", audioUrl: "https://example.test/private-token/audio.mp3",
                artworkUrl: "https://example.test/art.png", durationSeconds: entry.seconds,
                positionSeconds: 91, isPlayed: false, pubDate: date), show: show)
            XCTAssertEqual(episode.id, "https://example.test/feed|guid|part")
            XCTAssertEqual(episode.title, "Exact episode")
            XCTAssertEqual(episode.showName, "The Show")
            XCTAssertEqual(episode.show?.id, "https://example.test/feed")
            XCTAssertEqual(episode.releaseDate, date)
            XCTAssertEqual(episode.duration, entry.expected)
        }
    }

    @available(iOS 27, macOS 27, *)
    func test_audioSchemaQueries_resolveExactCompositeIdentityAndSearchTitles() async throws {
        let first = EpisodeSnapshot(guid: "shared", podcastUrl: "https://first.test/feed",
            title: "First episode", podcastTitle: "First show", audioUrl: "https://first.test/audio.mp3",
            artworkUrl: nil, durationSeconds: 60, positionSeconds: 0, isPlayed: false, pubDate: nil)
        let second = EpisodeSnapshot(guid: "shared", podcastUrl: "https://second.test/feed",
            title: "Second episode", podcastTitle: "Second show", audioUrl: "https://second.test/audio.mp3",
            artworkUrl: nil, durationSeconds: 90, positionSeconds: 0, isPlayed: false, pubDate: nil)
        SiriIntentBridge.shared.handler = { command in
            switch command {
            case .getPodcasts:
                return .podcasts([
                    PodcastSnapshot(feedUrl: "https://first.test/feed", title: "First show", author: nil, artworkUrl: nil),
                    PodcastSnapshot(feedUrl: "https://second.test/feed", title: "Second show", author: nil, artworkUrl: nil)
                ], dialog: "")
            case .getQueue: return .episodes([first], dialog: "")
            case .getCurrentEpisode: return .episode(second, dialog: "")
            default: return .failure(message: "Unexpected query")
            }
        }

        let shows = try await SchemaShowQuery().entities(matching: "SECOND")
        XCTAssertEqual(shows.map(\.id), ["https://second.test/feed"])
        let episodes = try await SchemaEpisodeQuery().entities(for: ["https://second.test/feed|shared"])
        XCTAssertEqual(episodes.map(\.title), ["Second episode"])
        XCTAssertEqual(episodes.first?.show?.id, "https://second.test/feed")
        let searched = try await SchemaEpisodeQuery().entities(matching: "first")
        XCTAssertEqual(searched.map(\.id), ["https://first.test/feed|shared"])
    }

    @available(iOS 27, macOS 27, *)
    func test_audioSchemaEpisodeQuery_omitsCompositeIDSharedByDistinctExactPairs() async throws {
        let first = EpisodeSnapshot(guid: "part|ep", podcastUrl: "https://example.test/feed",
            title: "Ambiguous first", podcastTitle: "First show", audioUrl: "https://example.test/first.mp3",
            artworkUrl: nil, durationSeconds: 60, positionSeconds: 0, isPlayed: false, pubDate: nil)
        let second = EpisodeSnapshot(guid: "ep", podcastUrl: "https://example.test/feed|part",
            title: "Ambiguous second", podcastTitle: "Second show", audioUrl: "https://example.test/second.mp3",
            artworkUrl: nil, durationSeconds: 90, positionSeconds: 0, isPlayed: false, pubDate: nil)
        let sharedID = "https://example.test/feed|part|ep"
        XCTAssertEqual(SchemaEpisode(snapshot: first, show: nil).id, sharedID)
        XCTAssertEqual(SchemaEpisode(snapshot: second, show: nil).id, sharedID)
        SiriIntentBridge.shared.handler = { command in
            switch command {
            case .getQueue: return .episodes([first], dialog: "")
            case .getCurrentEpisode: return .episode(second, dialog: "")
            default: return .failure(message: "Unexpected query")
            }
        }

        let query = SchemaEpisodeQuery()
        let resolved = try await query.entities(for: [sharedID])
        let searched = try await query.entities(matching: "Ambiguous")
        XCTAssertTrue(resolved.isEmpty, "A saved composite ID must not silently choose either exact pair")
        XCTAssertTrue(searched.isEmpty, "Search must not offer either colliding episode for playback")
    }

    // MARK: - Private feeds stay out of the OS 27 schema queries (intents-5)

    /// Feeds that are credentialed or carry their secret in the URL are withheld
    /// from every system surface, the schema queries included, so "play <private show>" stops finding them. The
    /// older Shortcuts pickers (`PodcastEntityQuery`, `EpisodeEntityQuery`) deliberately keep them.
    func test_snapshotPublishability_followsQueueItemVerdictAndFeedURL() {
        func queueItem(feed: String, resolved: Bool? = false, headers: [String: String]? = nil) -> QueueItem {
            var value = QueueItem(id: "g", title: "T", podcastTitle: "P", audioUrl: "https://a/e.mp3",
                                  artworkUrl: nil, durationSeconds: 60, podcastUrl: feed, pubDate: nil)
            value.isPrivateFeed = resolved
            value.authHeaders = headers
            return value
        }
        let rows: [(String, QueueItem, Bool)] = [
            ("public and resolved", queueItem(feed: "https://example.test/feed"), true),
            ("unresolved verdict", queueItem(feed: "https://example.test/feed", resolved: nil), false),
            ("credentialed", queueItem(feed: "https://example.test/feed", resolved: true), false),
            ("auth header", queueItem(feed: "https://example.test/feed", headers: ["Authorization": "x"]), false),
            ("path token", queueItem(feed: "https://example.test/private/AbCdEf123.rss"), false),
        ]
        for (label, value, publishable) in rows {
            XCTAssertEqual(EpisodeSnapshot(item: value).isPublishableToSystem, publishable, label)
        }
        // A podcast row: the model's own signal, or the URL on its own.
        XCTAssertTrue(PodcastSnapshot(feedUrl: "https://example.test/feed", title: "T", author: nil,
                                      artworkUrl: nil).isPublishableToSystem)
        XCTAssertFalse(PodcastSnapshot(feedUrl: "https://example.test/feed", title: "T", author: nil,
                                       artworkUrl: nil, withholdFromSystem: true).isPublishableToSystem)
        XCTAssertFalse(PodcastSnapshot(feedUrl: "https://example.test/private/AbCdEf123.rss", title: "T",
                                       author: nil, artworkUrl: nil).isPublishableToSystem,
                       "a snapshot built without the model signal is still judged by its URL")
    }

    @available(iOS 27, macOS 27, *)
    func test_audioSchemaQueries_neverReturnPrivateShowsOrEpisodes_evenByExactID() async throws {
        func episode(_ feed: String, withhold: Bool) -> EpisodeSnapshot {
            EpisodeSnapshot(guid: "g", podcastUrl: feed, title: "Episode of \(feed)", podcastTitle: "Show",
                            audioUrl: "https://a/e.mp3", artworkUrl: nil, durationSeconds: 60,
                            positionSeconds: 0, isPlayed: false, pubDate: nil, withholdFromSystem: withhold)
        }
        let publicFeed = "https://public.test/feed", credentialed = "https://cred.test/feed"
        let tokenFeed = "https://token.test/private/AbCdEf123.rss"
        SiriIntentBridge.shared.handler = { command in
            switch command {
            case .getPodcasts:
                return .podcasts([
                    PodcastSnapshot(feedUrl: publicFeed, title: "Show public", author: nil, artworkUrl: nil),
                    PodcastSnapshot(feedUrl: credentialed, title: "Show credentialed", author: nil, artworkUrl: nil,
                                    withholdFromSystem: true),
                    PodcastSnapshot(feedUrl: tokenFeed, title: "Show token", author: nil, artworkUrl: nil),
                ], dialog: "")
            case .getQueue: return .episodes([episode(publicFeed, withhold: false),
                                              episode(credentialed, withhold: true)], dialog: "")
            case .getCurrentEpisode: return .episode(episode(tokenFeed, withhold: false), dialog: "")
            default: return .failure(message: "Unexpected query")
            }
        }
        let shows = try await SchemaShowQuery().entities(matching: "Show")
        XCTAssertEqual(shows.map(\.id), [publicFeed])
        let showByID = try await SchemaShowQuery().entities(for: [credentialed, tokenFeed])
        XCTAssertTrue(showByID.isEmpty, "a saved private show id must not resolve")
        let episodes = try await SchemaEpisodeQuery().entities(matching: "Episode")
        XCTAssertEqual(episodes.map(\.id), ["\(publicFeed)|g"])
        let episodeByID = try await SchemaEpisodeQuery().entities(for: ["\(credentialed)|g", "\(tokenFeed)|g"])
        XCTAssertTrue(episodeByID.isEmpty, "a saved private episode id must not resolve")
        // The Shortcuts picker keeps them by design: unchanged behaviour.
        let picker = try await PodcastEntityQuery().suggestedEntities()
        XCTAssertEqual(picker.map(\.id), [publicFeed, credentialed, tokenFeed])
    }

    @available(iOS 27, macOS 27, *)
    func test_audioSchemaEpisodeQuery_collapsesCurrentAndQueueCopyOfSameExactPair() async throws {
        let queued = EpisodeSnapshot(guid: "part|ep", podcastUrl: "https://example.test/feed",
            title: "Repeated episode", podcastTitle: "The show", audioUrl: "https://example.test/audio.mp3",
            artworkUrl: nil, durationSeconds: 60, positionSeconds: 0, isPlayed: false, pubDate: nil)
        let current = EpisodeSnapshot(guid: queued.guid, podcastUrl: queued.podcastUrl,
            title: "Repeated episode", podcastTitle: "The show", audioUrl: queued.audioUrl,
            artworkUrl: nil, durationSeconds: 60, positionSeconds: 9, isPlayed: false, pubDate: nil)
        SiriIntentBridge.shared.handler = { command in
            switch command {
            case .getQueue: return .episodes([queued], dialog: "")
            case .getCurrentEpisode: return .episode(current, dialog: "")
            default: return .failure(message: "Unexpected query")
            }
        }

        let query = SchemaEpisodeQuery()
        let resolved = try await query.entities(for: ["https://example.test/feed|part|ep"])
        let searched = try await query.entities(matching: "Repeated")
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(searched.count, 1)
        XCTAssertEqual(resolved.first?.podcastUrl, "https://example.test/feed")
        XCTAssertEqual(resolved.first?.guid, "part|ep")
    }
}
