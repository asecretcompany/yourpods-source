import XCTest
@testable import YourPods

/// WatchQueueMerger extracts WatchSessionManager.handleQueueUpdate's
/// hand-rolled parse+merge into a pure, testable unit that decodes via
/// WatchWireFormat.decodeQueueItem (the single source of truth for the wire
/// format) instead of duplicating field-by-field parsing. These tests exercise the
/// merge/preservation rules directly, plus the decode-asymmetry regression the
/// extraction closes: WatchWireFormat.encodeQueueItem's output must round-trip
/// through the merger unchanged.
final class WatchQueueMergerTests: XCTestCase {

    // MARK: - Helpers

    private func rawItem(
        id: String = "ep-1", title: String = "Title", album: String = "Album",
        artist: String = "Artist", duration: Int = 100, position: Int = 0,
        url: String? = "https://example.com/ep.mp3", artUri: String? = "https://example.com/art.jpg",
        autoDownload: Bool = false, isAvailableOnPhone: Bool = false,
        chapters: [[String: Any]]? = nil, podcastUrl: String? = nil
    ) -> [String: Any] {
        var dict: [String: Any] = [
            "id": id, "title": title, "album": album, "artist": artist,
            "duration": duration, "position": position,
            "isAvailableOnPhone": isAvailableOnPhone, "autoDownload": autoDownload,
        ]
        if let url { dict["url"] = url }
        if let artUri { dict["artUri"] = artUri }
        if let chapters { dict["chapters"] = chapters }
        if let podcastUrl { dict["podcastUrl"] = podcastUrl }
        return dict
    }

    private func episode(
        id: String, localPath: String? = nil, position: Int = 0,
        artUri: String? = nil, chapters: [WatchChapter]? = nil, feedUrl: String? = nil
    ) -> WatchEpisode {
        WatchEpisode(id: id, title: "T", album: "A", artist: "Ar", duration: 100,
                     localPath: localPath, streamUrl: nil, artUri: artUri,
                     isAvailableOnPhone: false, chapters: chapters, position: position, feedUrl: feedUrl)
    }

    // MARK: - Required coverage

    func test_idBasedMerge_preservesExistingLocalPath() {
        let existing = [episode(id: "ep-1", localPath: "ep1.mp3")]

        let merged = WatchQueueMerger.merge(rawQueue: [rawItem(id: "ep-1")], existing: existing)

        XCTAssertEqual(merged.first?.localPath, "ep1.mp3",
                       "localPath must be preserved from the existing list for a known id")
    }

    func test_firstQueueAppearanceUsesTheCompletedDownloadForTheExactEpisodeID() {
        let incoming = [
            rawItem(id: "known"),
            rawItem(id: "new/item", url: nil),
            rawItem(id: "new_item"),
        ]
        let existing = [episode(id: "known", localPath: "original.mp3")]
        let manifest = ["known": "replacement.mp3", "new/item": "library-download.mp3"]
        var lookedUpIDs: [String] = []

        let merged = WatchQueueMerger.merge(rawQueue: incoming, existing: existing) { episodeId in
            lookedUpIDs.append(episodeId)
            return manifest[episodeId]
        }

        XCTAssertEqual(merged.map(\.localPath), ["original.mp3", "library-download.mp3", nil])
        XCTAssertEqual(lookedUpIDs, ["new/item", "new_item"])
        XCTAssertNil(merged[1].streamUrl, "the downloaded episode needs no stream")
        XCTAssertNotNil(merged[2].streamUrl, "the unrelated episode still has its stream")
    }

    func test_newItemsAppendedInPayloadOrder() {
        let raw = [rawItem(id: "ep-2"), rawItem(id: "ep-1"), rawItem(id: "ep-3")]

        let merged = WatchQueueMerger.merge(rawQueue: raw, existing: [])

        XCTAssertEqual(merged.map(\.id), ["ep-2", "ep-1", "ep-3"],
                       "merge must preserve payload order, not sort or reorder")
    }

    func test_itemMissingId_droppedWithoutCrashing() {
        var noId = rawItem(id: "ep-1")
        noId.removeValue(forKey: "id")

        let merged = WatchQueueMerger.merge(rawQueue: [noId, rawItem(id: "ep-2")], existing: [])

        XCTAssertEqual(merged.map(\.id), ["ep-2"],
                       "an item with no id must be dropped, not crash the merge")
    }

    func test_emptyRawQueue_returnsEmptyResult() {
        let merged = WatchQueueMerger.merge(rawQueue: [], existing: [episode(id: "ep-1")])

        XCTAssertTrue(merged.isEmpty)
    }

    /// The decode-asymmetry regression: WatchWireFormat.encodeQueueItem's output
    /// (the actual producer shape used by WatchService.buildQueuePayload) must
    /// survive WatchQueueMerger's decode path unchanged. Before this extraction,
    /// WatchSessionManager hand-parsed the raw dict instead of using
    /// WatchWireFormat.decodeQueueItem — producer and parser could drift.
    func test_roundTrip_withWireFormatEncoder_decodesSymmetrically() {
        let payload = WatchWireFormat.QueueItemPayload(
            id: "ep-1", title: "Round Trip", album: "Album", artist: "Artist",
            duration: 1800, position: 42, url: "https://example.com/rt.mp3",
            artUri: "https://example.com/rt.jpg", autoDownload: true,
            isAvailableOnPhone: true, chapters: nil)
        let encoded = WatchWireFormat.encodeQueueItem(payload)

        let merged = WatchQueueMerger.merge(rawQueue: [encoded], existing: [])

        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.id, "ep-1")
        XCTAssertEqual(merged.first?.title, "Round Trip")
        XCTAssertEqual(merged.first?.album, "Album")
        XCTAssertEqual(merged.first?.artist, "Artist")
        XCTAssertEqual(merged.first?.duration, 1800)
        XCTAssertEqual(merged.first?.position, 42)
        XCTAssertEqual(merged.first?.streamUrl, "https://example.com/rt.mp3")
        XCTAssertEqual(merged.first?.artUri, "https://example.com/rt.jpg")
        XCTAssertEqual(merged.first?.isAvailableOnPhone, true)
    }

    // MARK: - Additional parity coverage (position rule + chapters + artUri fallback)

    func test_serverPosition_winsWhenAheadOfLocal() {
        let existing = [episode(id: "ep-1", position: 10)]

        let merged = WatchQueueMerger.merge(rawQueue: [rawItem(id: "ep-1", position: 50)], existing: existing)

        XCTAssertEqual(merged.first?.position, 50)
    }

    func test_localPosition_winsWhenAheadOfServer() {
        // e.g. the watch was actively playing this episode past the last synced position.
        let existing = [episode(id: "ep-1", position: 90)]

        let merged = WatchQueueMerger.merge(rawQueue: [rawItem(id: "ep-1", position: 50)], existing: existing)

        XCTAssertEqual(merged.first?.position, 90)
    }

    func test_chapters_parsedFromRawDicts() {
        let chapters: [[String: Any]] = [
            ["startTime": 0.0, "title": "Intro"],
            ["startTime": 120.0, "title": "Segment 1", "img": "https://example.com/c.jpg", "url": "https://example.com/c"],
        ]

        let merged = WatchQueueMerger.merge(rawQueue: [rawItem(id: "ep-1", chapters: chapters)], existing: [])

        XCTAssertEqual(merged.first?.chapters?.count, 2)
        XCTAssertEqual(merged.first?.chapters?.first?.title, "Intro")
        XCTAssertEqual(merged.first?.chapters?.last?.title, "Segment 1")
        XCTAssertEqual(merged.first?.chapters?.last?.img, "https://example.com/c.jpg")
    }

    func test_chapters_entryMissingRequiredFields_isFiltered_emptyResultBecomesNil() {
        let chapters: [[String: Any]] = [["title": "Missing startTime"]]

        let merged = WatchQueueMerger.merge(rawQueue: [rawItem(id: "ep-1", chapters: chapters)], existing: [])

        XCTAssertNil(merged.first?.chapters,
                    "an all-invalid chapters array must collapse to nil, not an empty array")
    }

    func test_missingChapters_preservesExistingChapters() {
        let existingChapters = [WatchChapter(startTime: 0, title: "Old", img: nil, url: nil)]
        let existing = [episode(id: "ep-1", chapters: existingChapters)]

        let merged = WatchQueueMerger.merge(rawQueue: [rawItem(id: "ep-1", chapters: nil)], existing: existing)

        XCTAssertEqual(merged.first?.chapters?.first?.title, "Old")
    }

    func test_artUri_fallsBackToExisting_whenMissingFromPayload() {
        let existing = [episode(id: "ep-1", artUri: "https://example.com/old.jpg")]

        let merged = WatchQueueMerger.merge(rawQueue: [rawItem(id: "ep-1", artUri: nil)], existing: existing)

        XCTAssertEqual(merged.first?.artUri, "https://example.com/old.jpg")
    }

    /// The real producer never omits `artUri` — it writes `""` — so the
    /// missing-key test above never exercised what the phone actually sends.
    func test_artUri_fallsBackToExisting_whenProducerSendsNoArtwork() {
        let existing = [episode(id: "ep-1", artUri: "https://example.com/old.jpg")]
        let raw = WatchWireFormat.encodeQueueItem(.init(
            id: "ep-1", title: "T", album: "A", artist: "A", duration: 100, position: 0,
            url: "https://example.com/ep.mp3", artUri: nil, autoDownload: false,
            isAvailableOnPhone: true, chapters: nil))

        let merged = WatchQueueMerger.merge(rawQueue: [raw], existing: existing)

        XCTAssertEqual(merged.first?.artUri, "https://example.com/old.jpg")
    }

    func test_podcastArtUri_takenFromPayload_elsePreservedFromExisting() {
        let existing = [WatchEpisode(
            id: "ep-1", title: "T", album: "A", artist: "A", duration: 100,
            localPath: nil, streamUrl: nil, artUri: nil, isAvailableOnPhone: true,
            chapters: nil, position: 0, podcastArtUri: "https://example.com/old-logo.jpg")]

        let cases: [(sent: String?, expected: String?)] = [
            ("https://example.com/logo.jpg", "https://example.com/logo.jpg"),
            (nil, "https://example.com/old-logo.jpg"),
        ]
        for c in cases {
            let raw = WatchWireFormat.encodeQueueItem(.init(
                id: "ep-1", title: "T", album: "A", artist: "A", duration: 100, position: 0,
                url: nil, artUri: nil, autoDownload: false, isAvailableOnPhone: true,
                chapters: nil, podcastArtUri: c.sent))

            let merged = WatchQueueMerger.merge(rawQueue: [raw], existing: existing)

            XCTAssertEqual(merged.first?.podcastArtUri, c.expected, "sent \(c.sent ?? "nil")")
        }
    }

    // MARK: - Feed URL (protected feeds)

    func test_merge_carriesPodcastUrl_andKeepsAnEarlierOneWhenAbsent() {
        let old = "https://old.example.com/feed.xml"
        let new = "https://new.example.com/feed.xml"
        let rows: [(name: String, existingFeed: String?, sentFeed: String?, expected: String?)] = [
            ("sent, nothing before", nil, new, new),
            ("sent beats an earlier one", old, new, new),
            ("absent keeps the earlier one", old, nil, old),
            ("absent and nothing before", nil, nil, nil),
        ]
        for row in rows {
            let merged = WatchQueueMerger.merge(
                rawQueue: [rawItem(id: "ep-1", podcastUrl: row.sentFeed)],
                existing: [episode(id: "ep-1", feedUrl: row.existingFeed)])
            XCTAssertEqual(merged.first?.feedUrl, row.expected, row.name)
        }
    }

    func test_watchEpisode_decodesSavedListsWithoutFeedUrl() throws {
        func blob(feedUrlField: String) -> Data {
            Data("""
            {"id":"ep-1","title":"T","album":"A","artist":"Ar","duration":100,"isAvailableOnPhone":false,
             "position":5\(feedUrlField)}
            """.utf8)
        }
        // A list saved by a Watch build from before the key must still decode, with no feed.
        XCTAssertNil(try JSONDecoder().decode(WatchEpisode.self, from: blob(feedUrlField: "")).feedUrl)
        XCTAssertEqual(
            try JSONDecoder().decode(WatchEpisode.self, from: blob(feedUrlField: ",\"feedUrl\":\"https://example.com/feed\"")).feedUrl,
            "https://example.com/feed")
        // And a saved list keeps it: the Watch writes its lists with this same Codable conformance.
        let saved = try JSONEncoder().encode(episode(id: "ep-1", feedUrl: "https://example.com/feed"))
        XCTAssertEqual(try JSONDecoder().decode(WatchEpisode.self, from: saved).feedUrl, "https://example.com/feed")
    }

    func test_with_localPath_preservesFeedUrl() {
        let copy = episode(id: "ep-1", localPath: nil, feedUrl: "https://example.com/feed").with(localPath: "ep1.mp3")
        XCTAssertEqual(copy.localPath, "ep1.mp3")
        XCTAssertEqual(copy.feedUrl, "https://example.com/feed")
    }

    // MARK: - Artwork candidates

    func test_artworkURLs_ordersDedupesAndDropsBlanks() {
        let ep = "https://example.com/ep.jpg", logo = "https://example.com/logo.jpg"
        let cases: [(art: String?, podcastArt: String?, preferPodcast: Bool, expected: [String])] = [
            (ep, logo, false, [ep, logo]),
            (ep, logo, true, [logo, ep]),
            (nil, logo, false, [logo]),
            ("", logo, false, [logo]),
            (logo, logo, false, [logo]),
            (nil, nil, false, []),
        ]
        for c in cases {
            let episode = WatchEpisode(
                id: "e", title: "T", album: "A", artist: "A", duration: 1,
                localPath: nil, streamUrl: nil, artUri: c.art, isAvailableOnPhone: true,
                chapters: nil, position: 0, podcastArtUri: c.podcastArt)

            XCTAssertEqual(episode.artworkURLs(preferPodcastArt: c.preferPodcast).map(\.absoluteString),
                           c.expected,
                           "art \(c.art ?? "nil"), podcast \(c.podcastArt ?? "nil"), prefer \(c.preferPodcast)")
        }
    }

    func test_newEpisode_notInExisting_hasNilLocalPath() {
        let merged = WatchQueueMerger.merge(rawQueue: [rawItem(id: "brand-new")], existing: [])

        XCTAssertNil(merged.first?.localPath)
    }

    // MARK: - gap1-5: the saved list never overwrites a fresher queue from the iPhone

    /// Cold foreground launch with a pending context: `loadPersistedData` decodes on a utility queue while the
    /// iPhone's context is handled on main. The decode's completion used to assign the older saved list over the
    /// queue that had just arrived, and nothing re-applied it.
    func test_queueThatArrivesBeforeTheSavedList_isHeldAndReplayedOverIt() throws {
        var gate = WatchQueueLoadGate()
        let fresh = [rawItem(id: "new-1"), rawItem(id: "ep-1")]

        XCTAssertFalse(gate.queueArrived(fresh), "the saved list isn't applied yet: show it, but don't persist or auto-download over it")
        XCTAssertFalse(gate.persistedLoaded)

        let replay = try XCTUnwrap(gate.persistedApplied(), "the fresher queue must be replayed once the saved list is in")
        XCTAssertTrue(gate.persistedLoaded)
        XCTAssertEqual(replay.compactMap { $0["id"] as? String }, ["new-1", "ep-1"])
    }

    func test_queueAfterTheSavedList_isAppliedAtOnce_andNothingIsReplayed() {
        var gate = WatchQueueLoadGate()
        XCTAssertNil(gate.persistedApplied(), "no queue arrived first: the saved list stands")
        XCTAssertTrue(gate.persistedLoaded)

        XCTAssertTrue(gate.queueArrived([rawItem(id: "ep-1")]))
        XCTAssertNil(gate.persistedApplied(), "a queue applied after the load is not held for a second replay")
    }

    func test_ofSeveralQueuesBeforeTheSavedList_theNewestIsReplayed() throws {
        var gate = WatchQueueLoadGate()
        _ = gate.queueArrived([rawItem(id: "old")])
        _ = gate.queueArrived([rawItem(id: "newest")])

        let replay = try XCTUnwrap(gate.persistedApplied())
        XCTAssertEqual(replay.compactMap { $0["id"] as? String }, ["newest"])
        XCTAssertNil(gate.persistedApplied(), "the held queue is handed out once")
    }

    /// Scenario: the replay merges the fresher queue over the saved list, so the live queue's membership and
    /// order win and the watch-local state in the saved list (downloads, a further-along position) survives.
    func test_scenario_replayKeepsTheFreshQueue_andTheSavedWatchLocalState() throws {
        let saved = [episode(id: "ep-1", localPath: "ep-1.mp3", position: 400), episode(id: "gone", localPath: "gone.mp3")]
        var gate = WatchQueueLoadGate()
        XCTAssertFalse(gate.queueArrived([rawItem(id: "new-1"), rawItem(id: "ep-1", position: 100)]))

        let replay = try XCTUnwrap(gate.persistedApplied())
        let result = WatchQueueMerger.merge(rawQueue: replay, existing: saved)

        XCTAssertEqual(result.map(\.id), ["new-1", "ep-1"], "the saved list's order and membership must not come back")
        XCTAssertEqual(result.map(\.localPath), [nil, "ep-1.mp3"])
        XCTAssertEqual(result.last?.position, 400)
    }

    /// The watch has no test target, so this pins the wiring (a source scan, not behavior): the load applies the
    /// saved lists first and then replays what the gate held through `handleQueueUpdate`.
    func test_watchSessionManager_replaysTheHeldQueueAfterTheLoad() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPodsWatch/WatchSessionManager.swift"), encoding: .utf8)

        let handle = try XCTUnwrap(source.range(of: "private func handleQueueUpdate("))
        let handleBody = String(source[handle.upperBound...].prefix(3_500))
        XCTAssertTrue(handleBody.contains("if queueLoadGate.queueArrived(queueData)"), "persisting and auto-downloads wait on the gate")

        let load = try XCTUnwrap(source.range(of: "func loadPersistedData()"))
        let loadBody = String(source[load.upperBound...].prefix(3_500))
        let applied = try XCTUnwrap(loadBody.range(of: "queueLoadGate.persistedApplied()"))
        let replay = try XCTUnwrap(loadBody.range(of: "handleQueueUpdate(heldQueue"))
        XCTAssertLessThan(applied.lowerBound, replay.lowerBound)
        XCTAssertLessThan(try XCTUnwrap(loadBody.range(of: "self.episodes = linked.episodes")).lowerBound, replay.lowerBound,
                          "the saved list is applied before the fresher queue is replayed over it")
    }

    // MARK: - Chapter start as whole seconds

    /// A chapter start is a feed's number relayed by the phone, and the Watch's `Int` is 32 bits: an unusable one is nil, never a trap.
    func test_watchChapter_wholeStartSeconds_isNilForAnUnusableStart() {
        let rows: [(Double, Int?)] = [(754.9, 754), (0, 0), (-3, -3), (Double(Int32.max), Int(Int32.max)),
                                      (1e10, nil), (1e300, nil), (.infinity, nil), (.nan, nil)]
        for (start, expected) in rows {
            XCTAssertEqual(WatchChapter(startTime: start, title: "c", img: nil, url: nil).wholeStartSeconds, expected, "start \(start)")
        }
    }
}
