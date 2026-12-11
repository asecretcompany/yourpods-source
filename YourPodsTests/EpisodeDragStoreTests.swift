import XCTest
import SwiftData
@testable import YourPods

@MainActor
final class EpisodeDragStoreTests: XCTestCase {
    // Reversing a supplied batch must reverse source order without rebuilding either source.
    func test_consume_preservesSuppliedOrderAndSourceIdentity() throws {
        let container = try ModelContainer(
            for: Schema([Podcast.self, Episode.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        context.autosaveEnabled = false
        let episode = Episode(guid: "library", title: "Library episode", audioUrl: "https://example.com/audio")
        context.insert(episode)
        var preview = QueueItem(id: "preview", title: "Preview", podcastTitle: "Podcast",
                                audioUrl: "https://example.com/preview", artworkUrl: nil,
                                durationSeconds: 300, podcastUrl: "https://example.com/feed", pubDate: nil)
        preview.authHeaders = ["Authorization": "private fixture"]
        let store = EpisodeDragStore()
        let libraryToken = store.register(.episode(episode), profileID: "profile")
        let previewToken = store.register(.preview(preview), profileID: "profile")
        XCTAssertNotEqual(libraryToken.id, previewToken.id)

        let sources = try XCTUnwrap(store.consume([previewToken, libraryToken], profileID: "profile"))
        XCTAssertEqual(sources.count, 2)
        guard sources.count == 2 else { return }
        guard case .preview(let resolvedPreview) = sources[0], case .episode(let resolvedEpisode) = sources[1]
        else { return XCTFail("Sources must follow the reversed token order") }
        XCTAssertEqual(resolvedPreview, preview)
        XCTAssertEqual(resolvedPreview.authHeaders, ["Authorization": "private fixture"])
        XCTAssertTrue(resolvedEpisode === episode)
    }

    // Leaving consumed records alive would permit the same gesture to replay.
    func test_consume_isOneShotAcrossAllSourceKinds() throws {
        let store = EpisodeDragStore()
        let token = store.register(.favorite(guid: "favorite"), profileID: nil)
        let source = try XCTUnwrap(store.consume([token], profileID: nil)?.first)
        guard case .favorite(let guid) = source else { return XCTFail("Favorite source changed kind") }
        XCTAssertEqual(guid, "favorite")
        XCTAssertNil(store.consume([token], profileID: nil))
    }

    // A rejected batch must destroy every known requested record, with no partial acceptance.
    func test_invalidBatches_rejectAtomicallyAndCannotReplayKnownTokens() throws {
        enum InvalidBatch { case missing, repeated, wrongProfile, mixedMissing, mixedProfiles }
        let cases: [(String, InvalidBatch)] = [
            ("missing", .missing), ("repeated", .repeated), ("wrong profile", .wrongProfile),
            ("valid plus missing", .mixedMissing), ("mixed profiles", .mixedProfiles)
        ]
        for (name, variant) in cases {
            let store = EpisodeDragStore()
            let known = store.register(.favorite(guid: "known"), profileID: "A")
            let second = store.register(.favorite(guid: "second"), profileID: "B")
            let missing = EpisodeDragToken(id: UUID())
            let tokens: [EpisodeDragToken]
            let profile: String?
            switch variant {
            case .missing: tokens = [missing]; profile = "A"
            case .repeated: tokens = [known, known]; profile = "A"
            case .wrongProfile: tokens = [known]; profile = "B"
            case .mixedMissing: tokens = [known, missing]; profile = "A"
            case .mixedProfiles: tokens = [known, second]; profile = "A"
            }
            XCTAssertNil(store.consume(tokens, profileID: profile), name)
            if tokens.contains(where: { $0.id == known.id }) {
                XCTAssertNil(store.consume([known], profileID: "A"), "\(name) left a rejected token replayable")
            } else {
                XCTAssertNotNil(store.consume([known], profileID: "A"), "An unrelated token must survive")
            }
            if tokens.contains(where: { $0.id == second.id }) {
                XCTAssertNil(store.consume([second], profileID: "B"), name)
            } else {
                XCTAssertNotNil(store.consume([second], profileID: "B"), "An unrelated token must survive")
            }
        }
    }

    // Nil represents Vault, not a wildcard that accepts another profile's record.
    func test_profileIdentity_comparesNilAndNamedProfilesExactly() {
        let cases: [(registered: String?, consumed: String?, accepted: Bool)] = [
            (nil, nil, true), ("A", "A", true), (nil, "A", false), ("A", nil, false)
        ]
        for row in cases {
            let store = EpisodeDragStore()
            let token = store.register(.favorite(guid: "g"), profileID: row.registered)
            XCTAssertEqual(store.consume([token], profileID: row.consumed) != nil, row.accepted)
        }
    }

    // EDGE: the precise 600-second deadline expires; just before it still accepts.
    func test_EDGE_lifetimeUsesInjectedMonotonicUptime() {
        for (elapsed, accepted) in [(599.0, true), (600.0, false), (601.0, false)] {
            var uptime = 50.0
            let store = EpisodeDragStore(now: { uptime })
            let token = store.register(.favorite(guid: "g"), profileID: nil)
            uptime += elapsed
            XCTAssertEqual(store.consume([token], profileID: nil) != nil, accepted, "elapsed=\(elapsed)")
        }
    }

    // EDGE: an equal-time 33rd registration evicts the oldest registration, not a random UUID.
    func test_EDGE_capacityEvictsOldestAndKeepsRemaining32() {
        let store = EpisodeDragStore(now: { 100 })
        let tokens = (0..<33).map { store.register(.favorite(guid: "g\($0)"), profileID: nil) }
        XCTAssertNil(store.consume([tokens[0]], profileID: nil))
        for token in tokens.dropFirst() {
            XCTAssertNotNil(store.consume([token], profileID: nil))
        }
    }

    func test_invalidate_rejectsPriorTokensAndAllowsNewSessions() {
        let store = EpisodeDragStore()
        let prior = store.register(.favorite(guid: "old"), profileID: nil)
        store.invalidate()
        XCTAssertNil(store.consume([prior], profileID: nil))
        let fresh = store.register(.favorite(guid: "new"), profileID: nil)
        XCTAssertNotNil(store.consume([fresh], profileID: nil))
    }

    // Retained SwiftData objects must be released on invalidation and registration-time expiry.
    func test_sourcesAreRetainedOnlyUntilInvalidationOrExpiryReaping() {
        for expires in [false, true] {
            var uptime = 10.0
            let store = EpisodeDragStore(now: { uptime })
            weak var retained: Episode?
            do {
                let episode = Episode(guid: "g", title: "Episode", audioUrl: nil)
                retained = episode
                _ = store.register(.episode(episode), profileID: nil)
            }
            XCTAssertNotNil(retained, "The drag must retain its source")
            if expires {
                uptime = 610
                _ = store.register(.favorite(guid: "fresh"), profileID: nil)
            } else {
                store.invalidate()
            }
            XCTAssertNil(retained, "The finished or expired session must release its source")
        }
    }
}
