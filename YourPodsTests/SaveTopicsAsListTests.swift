import XCTest
@testable import YourPods

/// Save as Playlist on an Ultra episode's topics: what `saveTopicsAsSavedList` makes from the topics of one episode, when the topics
/// section offers the button, the words it speaks, and, read from source, that the view saves from the full topics and never from the
/// `limit`-trimmed slice. A playlist is a saved list in code (`SavedList…`), never `Playlist…`.
@MainActor
final class SaveTopicsAsListTests: XCTestCase {

    private var directory: URL!
    private var libraries: [SavedListLibrary] = []
    private var tick = 0

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("save-topics-as-list-\(UUID().uuidString)", isDirectory: true)
        libraries = []
        tick = 0
    }

    override func tearDown() async throws {
        for library in libraries { await library.flushPendingWrites() }
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        libraries = []
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// A clock that moves one second on every read, so no two lists share a `createdAt`.
    private func nextDate() -> Date {
        tick += 1
        return Date(timeIntervalSinceReferenceDate: 800_000_000 + Double(tick))
    }

    private func makeLibrary() -> SavedListLibrary {
        let library = SavedListLibrary(store: SavedListFileStore(directory: directory), now: { [unowned self] in self.nextDate() })
        libraries.append(library)
        return library
    }

    private func source(title: String = "The Episode") -> UltraRunSource {
        UltraRunSource(episodeGuid: "ep-1", podcastUrl: "https://feed.example.com/rss", audioUrl: "https://cdn.example.com/ep-1.mp3",
                       episodeTitle: title, podcastTitle: "Show", artworkUrl: nil, durationSeconds: 3600)
    }

    private func topicId(_ n: Int) -> String { "ultra-topic:00000000-0000-4000-8000-00000000000\(n)" }

    /// A topic that builds a run: two parts, in order.
    private func topic(_ n: Int) -> UltraTopic {
        UltraTopic(id: topicId(n), title: "Topic \(n)", summary: nil,
                   parts: [UltraPart(startSec: n * 100, endSec: n * 100 + 60), UltraPart(startSec: n * 100 + 80, endSec: n * 100 + 120)],
                   totalSec: nil, played: false)
    }

    /// A topic whose parts break the topic rules (`UltraTopic.partsAreValid`), so `UltraRun(topic:)` is nil.
    private func brokenTopic(_ n: Int, parts: [UltraPart]) -> UltraTopic {
        UltraTopic(id: topicId(n), title: "Topic \(n)", summary: nil, parts: parts, totalSec: nil, played: false)
    }

    private func save(_ topics: [UltraTopic], title: String = "The Episode", in library: SavedListLibrary) -> Result<SavedList, SavedListError> {
        saveTopicsAsSavedList(topics: topics, source: source(), episodeTitle: title, library: library)
    }

    /// The saved list a successful save made, read back from the library as the screens read it.
    private func saved(_ result: Result<SavedList, SavedListError>, in library: SavedListLibrary) throws -> SavedList {
        let list = try XCTUnwrap(try? result.get(), "the save made a playlist, but it answered \(result)")
        return try XCTUnwrap(library.list(list.id), "the list is in the library")
    }

    // MARK: - What a save makes

    func test_save_usesEveryTopicInEpisodeOrder_notTheTrimmedSlice() throws {
        let library = makeLibrary()
        let topics = (1...5).map(topic)

        let list = try saved(save(topics, in: library), in: library)

        XCTAssertEqual(library.lists.count, 1, "one save makes one playlist")
        XCTAssertEqual(list.items.compactMap { $0.clip?.id }, (1...5).map(topicId),
                       "every topic of the episode, in the order given: the All tab shows three, the playlist holds five")
        XCTAssertEqual(list.items.map(\.kind), Array(repeating: "topic", count: 5), "each row is a topic")
        XCTAssertEqual(Set(list.items.map(\.episodeUrl)), ["https://cdn.example.com/ep-1.mp3"], "each row names the episode's own audio")
        XCTAssertEqual(list.items.first?.clip?.parts?.count, 2, "a topic keeps its parts")
    }

    func test_save_namesAfterTheEpisode_cutTo120() throws {
        let cases: [(title: String, expected: String, why: String)] = [
            ("  Episode 42: The Long Way Round \n", "Episode 42: The Long Way Round", "trimmed of whitespace and newlines"),
            (String(repeating: "a", count: 130), String(repeating: "a", count: 120), "cut to 120 code points"),
            (String(repeating: "a", count: 119) + " " + String(repeating: "b", count: 20), String(repeating: "a", count: 119),
             "trimmed again after the cut, so no trailing space is left"),
        ]
        for row in cases {
            let library = makeLibrary()

            let list = try saved(save([topic(1), topic(2)], title: row.title, in: library), in: library)

            XCTAssertEqual(list.name, row.expected, row.why)
        }
    }

    func test_save_emptyTitle_isNewPlaylist() throws {
        for title in ["", "   ", " \n\t "] {
            let library = makeLibrary()

            let list = try saved(save([topic(1), topic(2)], title: title, in: library), in: library)

            XCTAssertEqual(list.name, "New Playlist", "an episode with no title (\(title.debugDescription)) names its playlist New Playlist")
        }
    }

    func test_save_titleWithNul_fallsBackToNewPlaylist() throws {
        let library = makeLibrary()

        // `nameFrom` keeps a U+0000; `create` would refuse the name, so the save falls back before it asks.
        let result = save([topic(1), topic(2)], title: "Bad\u{0}Title", in: library)

        XCTAssertEqual(try saved(result, in: library).name, "New Playlist", "a title the server would refuse names the playlist New Playlist")
        XCTAssertEqual(library.lists.count, 1)
    }

    func test_save_atLimit_isTooManyLists() throws {
        let library = makeLibrary()
        for n in 1...SavedListRules.maxLists { try library.create(name: "List \(n)", drafts: []) }
        XCTAssertEqual(library.lists.count, 100, "the fixture really is at the cap")

        let result = save([topic(1), topic(2)], in: library)

        XCTAssertEqual(result, .failure(.tooManyLists))
        XCTAssertEqual(library.lists.count, 100, "no 101st playlist was made")
    }

    func test_save_skipsTopicsWithInvalidParts() throws {
        let library = makeLibrary()
        let outOfOrder = brokenTopic(2, parts: [UltraPart(startSec: 500, endSec: 600), UltraPart(startSec: 100, endSec: 200)])
        let noParts = brokenTopic(4, parts: [])
        let backwards = brokenTopic(6, parts: [UltraPart(startSec: 300, endSec: 300)])
        let topics = [topic(1), outOfOrder, topic(3), noParts, topic(5), backwards]

        let list = try saved(save(topics, in: library), in: library)

        XCTAssertEqual(list.items.compactMap { $0.clip?.id }, [topicId(1), topicId(3), topicId(5)],
                       "only the topics that build a run, in order")
    }

    // MARK: - Whether these topics are already saved

    func test_savedState_isDerived_fromALiveListHoldingTheseTopics() throws {
        let library = makeLibrary()
        let topics = (1...5).map(topic)
        let src = source()
        func holds() -> Bool { savedListHoldsTopics(library.lists, topics: topics, source: src) }
        XCTAssertFalse(holds(), "no playlists yet: not saved")

        // A matching list makes it saved.
        let made = try saved(saveTopicsAsSavedList(topics: topics, source: src, episodeTitle: "The Episode", library: library), in: library)
        XCTAssertTrue(holds(), "a live playlist holding exactly these topics, in order, means saved")

        // Deleting that list makes it unsaved again.
        library.delete(made.id)
        XCTAssertFalse(holds(), "the playlist was deleted, so the button offers a save again")

        // A list holding only some of the topics does not count.
        let drafts = topics.compactMap { UltraRun(topic: $0) }.map { SavedListItemDraft.clip($0, source: src) }
        try library.create(name: "Some", drafts: Array(drafts.prefix(2)))
        XCTAssertFalse(holds(), "a playlist holding only some of the topics is not a save of them")
        try library.create(name: "Extra", drafts: drafts + [SavedListItemDraft(podcastUrl: "https://feed.example.com/rss",
            episodeUrl: "https://cdn.example.com/other.mp3", episodeGuid: nil, title: "Other", podcastTitle: "Show", artUrl: "", clip: nil)])
        XCTAssertFalse(holds(), "nor one that holds them and more: the listener changed it")
        try library.create(name: "Reordered", drafts: Array(drafts.reversed()))
        XCTAssertFalse(holds(), "nor one holding them in another order")
    }

    func test_savedState_table() throws {
        let topics = (1...3).map(topic)
        let src = source()
        let drafts = topics.compactMap { UltraRun(topic: $0) }.map { SavedListItemDraft.clip($0, source: src) }
        let otherEpisode = UltraRunSource(episodeGuid: "ep-2", podcastUrl: "https://feed.example.com/rss",
                                          audioUrl: "https://cdn.example.com/ep-2.mp3", episodeTitle: "Another", podcastTitle: "Show",
                                          artworkUrl: nil, durationSeconds: 3600)
        let elsewhere = topics.compactMap { UltraRun(topic: $0) }.map { SavedListItemDraft.clip($0, source: otherEpisode) }
        let rows: [(drafts: [SavedListItemDraft], topics: [UltraTopic], expected: Bool, why: String)] = [
            (drafts, topics, true, "the same topics of the same episode"),
            (elsewhere, topics, false, "the same topic ids on another episode's audio are another episode's playlist"),
            (drafts, topics + [brokenTopic(9, parts: [])], true, "a topic that builds no run was never saved, so it is not expected"),
            (drafts, [], false, "no topics: nothing to have saved"),
            ([], topics, false, "an empty playlist"),
        ]
        for row in rows {
            let library = makeLibrary()
            try library.create(name: "A list", drafts: row.drafts)
            XCTAssertEqual(savedListHoldsTopics(library.lists, topics: row.topics, source: src), row.expected, row.why)
        }
    }

    // MARK: - When the topics section offers the button

    func test_offer_table() {
        let valid = [topic(1), topic(2)]
        let oneBroken = [topic(1), brokenTopic(2, parts: [])]
        let rows: [(topics: [UltraTopic], source: UltraRunSource?, hasLibrary: Bool, declared: Bool, readOnly: Bool, expected: Bool, why: String)] = [
            (valid, source(), true, true, false, true, "two topics that build a run, a source, a library and the clip switch"),
            (valid + [topic(3)], source(), true, true, false, true, "more than two"),
            (valid + [brokenTopic(3, parts: [])], source(), true, true, false, true, "two playable and one that is not"),
            (oneBroken, source(), true, true, false, false, "only one topic builds a run: the + menu already adds one"),
            ([topic(1)], source(), true, true, false, false, "a single topic"),
            ([], source(), true, true, false, false, "no topics"),
            ([brokenTopic(1, parts: []), brokenTopic(2, parts: [])], source(), true, true, false, false, "no topic builds a run"),
            (valid, nil, true, true, false, false, "an episode with no audio address has no source, so the queue menu does not draw"),
            (valid, source(), false, true, false, false, "a window nobody seeded the library in draws no lists"),
            (valid, source(), true, false, false, false, "with the clip switch off the queue menu does not draw, so neither does the button"),
            // A showcase podcast's results read by an account without Ultra are read-only: the rows draw no "+",
            // so the button is not drawn either, not merely greyed.
            (valid, source(), true, true, true, false, "a showcase podcast's topics read without Ultra offer no Save as Playlist"),
            (valid + [topic(3)], source(), true, true, true, false, "however many topics build a run"),
        ]
        for row in rows {
            XCTAssertEqual(topicsOfferSaveAsPlaylist(topics: row.topics, source: row.source, hasLibrary: row.hasLibrary,
                                                     clipDeclarationSwitch: row.declared, showcaseReadOnly: row.readOnly),
                           row.expected, row.why)
        }
    }

    /// The view hands the function the read-only mark the episode sheet's results slot sets (`\.ultraShowcaseReadOnly`), which is false
    /// wherever nobody seeded it, so an account with Ultra and every other host keep the button.
    func test_view_passesTheShowcaseReadOnlyMark() throws {
        let text = try code("YourPods/YourPods/Views/Ultra/UltraTopicsView.swift")

        XCTAssertTrue(text.contains("@Environment(\\.ultraShowcaseReadOnly)privatevarshowcaseReadOnly"), "the view reads the mark")
        XCTAssertTrue(text.contains("clipDeclarationSwitch:playerManager?.clipDeclarationSwitch()??false,showcaseReadOnly:showcaseReadOnly)"),
                      "and hands it to the draw test, after the clip switch")
    }

    // MARK: - The words

    func test_copy_announcement_isTheBriefsWords() {
        XCTAssertEqual(UltraTopicsSaveCopy.saved, "Saved as a playlist")
    }

    // MARK: - The view (read from source)

    private func code(_ path: String) throws -> String {
        let url = SourceScanning.repoRoot(from: #filePath).appendingPathComponent(path)
        let text = try String(contentsOf: url, encoding: .utf8)
        return String(SourceScanning.masked(text, keepStrings: true)).filter { !$0.isWhitespace }
    }

    /// The text from the first call of `call(` to its closing parenthesis. A declaration (`func call(`) is not a call.
    private func arguments(ofCall call: String, in text: String) throws -> String {
        var from = text.startIndex
        while let start = text.range(of: call, range: from..<text.endIndex) {
            from = start.upperBound
            if text[..<start.lowerBound].hasSuffix("func") { continue }
            let end = try XCTUnwrap(text[start.upperBound...].firstIndex(of: ")"), "`\(call)` is not closed")
            return String(text[start.upperBound..<end])
        }
        XCTFail("no call of `\(call)` is left in the view")
        return ""
    }

    /// The All tab shows the first three topics (`limit`); the playlist is the whole episode. The view must hand the function, and the
    /// draw test, the full `topics`, never the `shown` slice.
    func test_view_savesFromTheFullTopics_notTheShownSlice() throws {
        let text = try code("YourPods/YourPods/Views/Ultra/UltraTopicsView.swift")

        let save = try arguments(ofCall: "saveTopicsAsSavedList(", in: text)
        XCTAssertTrue(save.hasPrefix("topics:topics,"), "the save takes every topic: \(save)")
        XCTAssertFalse(save.contains("shown"), "and never the trimmed slice: \(save)")
        let offer = try arguments(ofCall: "topicsOfferSaveAsPlaylist(", in: text)
        XCTAssertTrue(offer.hasPrefix("topics:topics,"), "the draw test counts every topic: \(offer)")
        XCTAssertTrue(text.contains("lettitle=episode.title"), "the name is the episode's own title, read when the button is pressed, never the translated overlay")
        XCTAssertTrue(save.contains("episodeTitle:title,"), "and that title is the one the save is given: \(save)")
    }

    /// The saved state is read from the library's live lists whenever the view draws, never kept in view state. State that lives
    /// with the view offers a second save, and so a duplicate playlist, once the listener leaves the tab or the sheet and comes back.
    func test_view_derivesTheSavedState_fromTheLibrary_notFromViewState() throws {
        let text = try code("YourPods/YourPods/Views/Ultra/UltraTopicsView.swift")

        let held = try arguments(ofCall: "savedListHoldsTopics(", in: text)
        XCTAssertEqual(held, "library.lists,topics:topics,source:source", "read from the library's lists, over every topic")
        XCTAssertFalse(text.contains("savedGuid"), "nothing about 'saved' is stored in the view")
        XCTAssertFalse(text.contains("@Stateprivatevarsaved") || text.contains("@StateprivatevarisSaved"), "no stored saved flag")
        XCTAssertTrue(text.contains("@StateprivatevarisSaving"), "only the pending flag that ignores a second press during the load stays")
    }
}
