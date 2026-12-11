import XCTest
@testable import YourPods

/// A restored `QueueItem` is a durable SNAPSHOT of feed metadata, and the
/// queue-sync / playback-adopt rebuild paths can persist one with
/// `episodeDescription` (and the chapter/transcript URLs) nil — that happens
/// whenever a server row arrives for an episode this device has no local
/// `Episode` twin for yet (`mergePreservingLocalFields`'s chain bottoms out at
/// `episode?.episodeDescription`, which is nil then). Nothing re-resolved those
/// fields afterwards, so the snapshot stayed empty forever even once the feed
/// was fetched and the `Episode` row DID exist.
///
/// The user-visible result is an asymmetry that looks like a chapters bug:
/// `EpisodeDetailSheet` reads the live SwiftData `Episode`, so it lists
/// chapters parsed from the description; `ChapterCoordinator` reads
/// `item.episodeDescription` straight off the queue item, so the PLAYER shows
/// no chapter title, no chapter button, and no chapter artwork — for the whole
/// episode, since `onPositionChanged` deliberately never re-runs `load(for:)`.
///
/// Reproduced on the Simulator against the real All-In feed on 2026-09-05:
/// with the description on the snapshot the coordinator logs
/// `⟦CHAPTERS⟧ source=feed count=7`; with only that one field stripped from
/// `savedCurrentItem` it logs `count=0` and the mini player loses both the
/// chapter title and the "Chapters (7)" button, while Episode Details is
/// unchanged.
@MainActor
final class FeedMetadataRehydrationTests: XCTestCase {

    /// This episode's real `content:encoded`, pulled from the live feed on
    /// 2026-09-05. Kept verbatim because its SHAPE is the point: every chapter
    /// line is its own `<p dir="ltr">` on ONE physical line, so the parser is
    /// exercised against real-world HTML rather than a hand-written newline
    /// list that would pass even if `</p>` handling regressed.
    static let allInDescription = ###"""
<p dir="ltr">(0:00) Bestie intros: Happy 50th Chamath!</p> <p dir="ltr">(1:17) OpenAI releases GPT-6 Astra: Have they reached AGI?</p> <p dir="ltr">(19:01) All-In Summit: Scholarships available!</p> <p dir="ltr">(19:56) Dwarkesh's Hugging Face hack article sparks a Bernie Sanders AI ban</p> <p dir="ltr">(37:03) EAs, AI-brained influencers, and the conflicts of interest</p> <p dir="ltr">(59:26) Mamdani bans AI in NYC schools K-8 </p> <p dir="ltr">(1:18:58) US-Venezuela oil deal</p> <p> </p> <p dir="ltr">The All-In Summit is only 1 week away! You won't want to miss it: <a href= "https://theallinsummit.com/">https://theallinsummit.com</a></p> <p> </p> <p dir="ltr">Follow the besties: </p> <p dir="ltr">https://x.com/chamath</p> <p dir="ltr">https://x.com/Jason</p> <p dir="ltr">https://x.com/DavidSacks</p> <p dir="ltr">https://x.com/friedberg</p> <p> </p> <p dir="ltr">Follow on X:</p> <p dir="ltr">https://x.com/theallinpod</p> <p> </p> <p dir="ltr">Follow on Instagram:</p> <p dir="ltr">https://www.instagram.com/theallinpod</p> <p> </p> <p dir="ltr">Follow on TikTok:</p> <p dir="ltr">https://www.tiktok.com/@allin</p> <p> </p> <p dir="ltr">Follow on LinkedIn: </p> <p dir="ltr">https://www.linkedin.com/company/allinpod</p> <p> </p> <p dir="ltr">Intro Music Credit:</p> <p dir="ltr">https://rb.gy/tppkzl</p> <p dir="ltr">https://x.com/yung_spielburg</p> <p> </p> <p dir="ltr">Intro Video Credit:</p> <p dir="ltr">https://x.com/TheZachEffect</p> <p> </p> <p dir="ltr">Referenced in the show:</p> <p dir="ltr">https://openai.com/index/gpt-6-astra</p> <p dir="ltr"> https://www.washingtonpost.com/technology/2026/09/03/openai-greg-brockman-says-its-new-model-astra-is-agi</p> <p dir="ltr"> https://www.axios.com/2026/09/03/axios-interview-sam-altmans-sobering-siren</p> <p dir="ltr"> https://polymarket.com/event/which-company-has-best-ai-model-end-of-2026</p> <p dir="ltr"> https://polymarket.com/event/us-enacts-ai-safety-bill-before-2027</p> <p dir="ltr">https://x.com/chamath/status/2095511879951192279</p> <p dir="ltr">https://x.com/Jason/status/2095521697411514626</p> <p dir="ltr"> https://scale.stanford.edu/research-in-action/understanding-evidence-base-ai-k12-education</p> <p dir="ltr"> https://www.politico.com/news/2026/09/02/trumps-seen-the-data-center-polling-and-he-still-supports-them-01061244</p> <p dir="ltr"> https://abc7ny.com/post/new-york-city-public-schools-banning-ai-use-middle-school-year/19778716</p> <p> </p>
"""###

    private func makeItem(id: String, description: String? = nil,
                          chaptersUrl: String? = nil, chaptersJSON: String? = nil,
                          transcriptUrl: String? = nil, transcriptType: String? = nil) -> QueueItem {
        QueueItem(id: id, title: "Ep \(id)", podcastTitle: "All-In",
                  audioUrl: "", artworkUrl: nil, durationSeconds: 5515,
                  podcastUrl: "https://allinchamathjason.libsyn.com/rss", pubDate: nil,
                  chaptersUrl: chaptersUrl, transcriptUrl: transcriptUrl,
                  transcriptType: transcriptType,
                  episodeDescription: description, chaptersJSON: chaptersJSON)
    }

    // MARK: - The rehydration itself

    func test_rehydrateFeedMetadata_fillsMissingFields_onCurrentItemAndQueue() async throws {
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        audio.currentItem = makeItem(id: "ep-current")
        audio.appendToQueue([makeItem(id: "ep-queued")])

        XCTAssertNil(audio.currentItem?.episodeDescription,
                     "Precondition: the restored snapshot carries no description")

        audio.rehydrateFeedMetadata { guid in
            FeedMetadataSnapshot(episodeDescription: "desc for \(guid)",
                                 chaptersUrl: "https://e.g/\(guid).json",
                                 chaptersJSON: nil,
                                 transcriptUrl: "https://e.g/\(guid).vtt",
                                 transcriptType: "text/vtt")
        }

        XCTAssertEqual(audio.currentItem?.episodeDescription, "desc for ep-current")
        XCTAssertEqual(audio.currentItem?.chaptersUrl, "https://e.g/ep-current.json")
        XCTAssertEqual(audio.currentItem?.transcriptUrl, "https://e.g/ep-current.vtt")
        XCTAssertEqual(audio.currentItem?.transcriptType, "text/vtt")
        XCTAssertEqual(audio.queue.first?.episodeDescription, "desc for ep-queued",
                       "the queue is restored from the same snapshot and has the same gap")
    }

    /// Fill-only-nils, matching `mergePreservingLocalFields`'s
    /// `merged.x ?? localTwin?.x ?? episode?.x` precedence: a value already on
    /// the item was resolved on THIS device when the episode was enqueued and
    /// is never second-guessed by the library row.
    func test_rehydrateFeedMetadata_neverOverwritesAValueTheItemAlreadyHas() {
        let audio = AudioManager()
        audio.currentItem = makeItem(id: "ep-1", description: "kept",
                                     chaptersUrl: "https://kept/chapters.json")

        audio.rehydrateFeedMetadata { _ in
            FeedMetadataSnapshot(episodeDescription: "clobbered",
                                 chaptersUrl: "https://clobbered/chapters.json",
                                 chaptersJSON: nil, transcriptUrl: nil, transcriptType: nil)
        }

        XCTAssertEqual(audio.currentItem?.episodeDescription, "kept")
        XCTAssertEqual(audio.currentItem?.chaptersUrl, "https://kept/chapters.json")
    }

    /// extra-4 (the gap4-6 pattern). Assigning `queue[i]` per element is a full queue write each time:
    /// persist, Watch and CarPlay refresh, and a membership notification that schedules a Pro queue push.
    /// k repaired items cost k of each, and the push for descriptions and chapter URLs, which are not
    /// membership. The repaired queue is written once through the silent seam; nothing to fill is no write.
    func test_rehydrateFeedMetadata_repairsTheQueueInOneWrite_withNoProPush() async throws {
        let suite = "FeedMetadataOneWrite.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(queueDefaults: defaults)
        try await audio.awaitQueueRestoration()
        audio.replaceQueue([makeItem(id: "ep-1"), makeItem(id: "ep-2"), makeItem(id: "ep-3"), makeItem(id: "ep-4")])
        var queueChanges = 0
        var membershipChanges = 0
        audio.onQueueChanged = { queueChanges += 1 }
        audio.onQueueMembershipChanged = { membershipChanges += 1 }

        audio.rehydrateFeedMetadata { guid in
            guid == "ep-4" ? nil : FeedMetadataSnapshot(episodeDescription: "desc \(guid)", chaptersUrl: nil,
                                                       chaptersJSON: nil, transcriptUrl: nil, transcriptType: nil)
        }

        XCTAssertEqual(audio.queue.map(\.episodeDescription), ["desc ep-1", "desc ep-2", "desc ep-3", nil],
                       "the repair itself must still fill every item the resolver knows")
        XCTAssertEqual(queueChanges, 1, "one persist and one Watch/CarPlay refresh for the whole repair")
        XCTAssertEqual(membershipChanges, 0, "feed metadata is not a membership change: no Pro queue push")

        queueChanges = 0
        audio.rehydrateFeedMetadata { _ in nil }
        XCTAssertEqual(queueChanges, 0, "nothing to fill is no write at all")
    }

    func test_rehydrateFeedMetadata_leavesItemsTheResolverCannotFind_untouched() {
        let audio = AudioManager()
        audio.currentItem = makeItem(id: "ep-unknown")

        audio.rehydrateFeedMetadata { _ in nil }

        XCTAssertNil(audio.currentItem?.episodeDescription)
    }

    // MARK: - The consequence this exists to fix

    /// The bug, end to end: a description-less snapshot resolves ZERO chapters
    /// through the real default-init chain, and the same item resolves all 7
    /// once rehydrated. `audioUrl: ""` makes `EmbeddedChapterExtractor` bail at
    /// its first guard, so this is the feed leg only — offline and hermetic.
    func test_coordinatorResolvesNoChapters_untilTheSnapshotIsRehydrated() async {
        let audio = AudioManager()
        audio.currentItem = makeItem(id: "allin-e288")

        let before = ChapterCoordinator()
        await before.load(for: audio.currentItem)
        XCTAssertEqual(before.visibleChapters.count, 0,
                       "reproduces the report: the player shows no chapters")

        audio.rehydrateFeedMetadata { _ in
            FeedMetadataSnapshot(episodeDescription: Self.allInDescription,
                                 chaptersUrl: nil, chaptersJSON: nil,
                                 transcriptUrl: nil, transcriptType: nil)
        }

        let after = ChapterCoordinator()
        await after.load(for: audio.currentItem)
        XCTAssertEqual(after.visibleChapters.map(\.startTime),
                       [0, 77, 1141, 1196, 2223, 3566, 4738],
                       "all 7 show-notes chapters, at their real offsets")
        XCTAssertEqual(after.visibleChapters.first?.title, "Bestie intros: Happy 50th Chamath!")
    }

    // MARK: - Wiring

    /// The repair is worthless unless the composition root actually runs it.
    /// `rehydrateFeedMetadata` is called exactly once, from `YourPodsApp.init`,
    /// and there is no runtime seam to assert that through — so this scans the
    /// source, the same way `AVAssetSyncAccessGuardTests` pins its rule.
    ///
    /// Deliberately also asserts the ORDER against `restoreQueue`'s sibling
    /// repair: `rehydrateFeedMetadata` must come after `rehydrateLocalFileUrls`,
    /// which is itself documented as needing to run after `restoreQueue()`.
    /// Hoisting this call above them would leave nothing in `queue` /
    /// `currentItem` to repair and the guard would go green on a no-op.
    func test_compositionRootRunsTheRehydration_afterTheQueueIsRestored() throws {
        var repoRoot = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/ThisFile.swift
        repoRoot.deleteLastPathComponent()               // …/YourPodsTests
        repoRoot.deleteLastPathComponent()               // repo root
        let appFile = repoRoot.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift")
        let source = try String(contentsOf: appFile, encoding: .utf8)

        let callSite = try XCTUnwrap(
            source.range(of: "audio.rehydrateFeedMetadata"),
            "YourPodsApp.init must call rehydrateFeedMetadata — without it a restored snapshot missing episodeDescription is never repaired and the player silently shows no chapters")
        let localFiles = try XCTUnwrap(source.range(of: "audio.rehydrateLocalFileUrls"))
        XCTAssertTrue(localFiles.lowerBound < callSite.lowerBound,
                      "rehydrateFeedMetadata must run after rehydrateLocalFileUrls, which itself runs after restoreQueue() — earlier than that and there is no restored item to repair")
    }
}
