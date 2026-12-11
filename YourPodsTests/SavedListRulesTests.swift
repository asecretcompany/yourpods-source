import XCTest
@testable import YourPods

/// The saved-list value types' pure rules: the caps, the name and string checks, the row
/// key, and the drafts built from an Up Next row or an Ultra clip. No store, clock, defaults or files.
final class SavedListRulesTests: XCTestCase {

    private let family = "\u{1F469}\u{200D}\u{1F469}\u{200D}\u{1F467}"   // 👩‍👩‍👧: one grapheme, 5 code points

    // MARK: - normalizedName

    func test_normalizedName_trimsAndCountsCodePoints() {
        let rows: [(raw: String, expected: String?, why: String)] = [
            ("  a  ", "a", "whitespace is trimmed"),
            ("\n\tMy list \n", "My list", "newlines and tabs are whitespace too"),
            (String(repeating: "a", count: 120), String(repeating: "a", count: 120), "120 code points are kept"),
            (String(repeating: "a", count: 121), nil, "121 code points are over the cap"),
            (" " + String(repeating: "a", count: 120) + " ", String(repeating: "a", count: 120),
             "the count is taken after trimming"),
            (String(repeating: "a", count: 119) + family, nil,
             "119 letters and a family emoji are 120 graphemes but 124 code points"),
            (String(repeating: "a", count: 115) + family, String(repeating: "a", count: 115) + family,
             "115 letters and a family emoji are exactly 120 code points"),
            ("", nil, "empty"),
            ("  \n ", nil, "only whitespace"),
            ("a\u{0}b", nil, "U+0000 inside"),
            ("\u{0}", nil, "U+0000 alone"),
        ]
        for row in rows {
            XCTAssertEqual(SavedListRules.normalizedName(row.raw), row.expected, row.why)
        }
    }

    // MARK: - nameFrom(episodeTitle:fallback:)

    func test_nameFromEpisodeTitle_cutsAt120_andFallsBack() {
        let fallback = "New Playlist"
        let rows: [(title: String, expected: String, why: String)] = [
            ("  Short title  ", "Short title", "trimmed"),
            (String(repeating: "a", count: 120), String(repeating: "a", count: 120), "120 code points are kept whole"),
            (String(repeating: "a", count: 130), String(repeating: "a", count: 120), "cut to 120 code points"),
            ("  " + String(repeating: "a", count: 130), String(repeating: "a", count: 120),
             "leading whitespace is trimmed before the cut"),
            (String(repeating: "a", count: 119) + " " + String(repeating: "b", count: 10),
             String(repeating: "a", count: 119), "whitespace left at the end of the cut is trimmed again"),
            ("", fallback, "empty falls back"),
            (" \n\t ", fallback, "only whitespace falls back"),
        ]
        for row in rows {
            XCTAssertEqual(SavedListRules.nameFrom(episodeTitle: row.title, fallback: fallback), row.expected,
                           row.why)
        }
    }

    func test_nameFromEpisodeTitle_countsCodePoints_andResultIsAValidName() {
        // 119 letters and a family emoji: the cut falls inside the emoji, after its first code point.
        let name = SavedListRules.nameFrom(episodeTitle: String(repeating: "a", count: 119) + family,
                                           fallback: "New Playlist")
        XCTAssertEqual(name.unicodeScalars.count, 120)
        XCTAssertEqual(SavedListRules.normalizedName(name), name, "a cut name is one the library accepts")
    }

    // MARK: - isStorable

    private func draft(podcastUrl: String = "https://feed.example/rss",
                       episodeUrl: String = "https://cdn.example/ep.mp3",
                       episodeGuid: String? = "guid-1",
                       title: String = "Episode",
                       podcastTitle: String = "Show",
                       artUrl: String = "https://cdn.example/art.jpg") -> SavedListItemDraft {
        SavedListItemDraft(podcastUrl: podcastUrl, episodeUrl: episodeUrl, episodeGuid: episodeGuid, title: title,
                           podcastTitle: podcastTitle, artUrl: artUrl, clip: nil)
    }

    func test_isStorable_refusesNulAndLongEpisodeUrl() {
        let prefix = "https://x.test/"                           // 15 bytes
        let rows: [(draft: SavedListItemDraft, expected: Bool, why: String)] = [
            (draft(), true, "an ordinary draft"),
            (draft(episodeGuid: nil, artUrl: ""), true, "no guid and no art are fine"),
            (draft(episodeUrl: prefix + String(repeating: "a", count: 2048 - prefix.utf8.count)), true,
             "2,048 bytes are kept"),
            (draft(episodeUrl: prefix + String(repeating: "a", count: 2049 - prefix.utf8.count)), false,
             "2,049 bytes are refused"),
            // 1,016 two-byte letters and one ASCII byte are 1,017 characters and 2,048 bytes; one more
            // two-byte letter is 2,049 bytes in 1,018 characters.
            (draft(episodeUrl: prefix + String(repeating: "\u{E9}", count: 1016) + "a"), true,
             "a multi-byte URL at 2,048 bytes is kept"),
            (draft(episodeUrl: prefix + String(repeating: "\u{E9}", count: 1017)), false,
             "a multi-byte URL is counted in bytes, not characters"),
            (draft(episodeUrl: ""), false, "an empty episode URL"),
            (draft(podcastUrl: "https://feed.example/\u{0}rss"), false, "U+0000 in podcastUrl"),
            (draft(episodeUrl: "https://cdn.example/\u{0}.mp3"), false, "U+0000 in episodeUrl"),
            (draft(episodeGuid: "g\u{0}"), false, "U+0000 in episodeGuid"),
            (draft(title: "\u{0}Episode"), false, "U+0000 in title"),
            (draft(podcastTitle: "Sho\u{0}w"), false, "U+0000 in podcastTitle"),
            (draft(artUrl: "https://cdn.example/\u{0}"), false, "U+0000 in artUrl"),
        ]
        for row in rows {
            XCTAssertEqual(SavedListRules.isStorable(row.draft), row.expected, row.why)
        }
    }

    // MARK: - rowKey

    func test_rowKey_isExactUrlPlusLowercaseClipId() {
        let url = "https://cdn.example/Ep.mp3"
        let clip = "ultra-topic:AB12CD34-0000-4000-8000-0000000000AA"
        let lower = "ultra-topic:ab12cd34-0000-4000-8000-0000000000aa"

        XCTAssertNotEqual(SavedListRules.rowKey(episodeUrl: url, clipId: nil),
                          SavedListRules.rowKey(episodeUrl: url.lowercased(), clipId: nil),
                          "a different URL case is a different row")
        XCTAssertNotEqual(SavedListRules.rowKey(episodeUrl: url, clipId: nil),
                          SavedListRules.rowKey(episodeUrl: url + "?utm_source=x", clipId: nil),
                          "the URL is compared exactly, query and all")
        XCTAssertEqual(SavedListRules.rowKey(episodeUrl: url, clipId: clip),
                       SavedListRules.rowKey(episodeUrl: url, clipId: lower),
                       "the clip id's case is folded")
        XCTAssertNotEqual(SavedListRules.rowKey(episodeUrl: url, clipId: nil),
                          SavedListRules.rowKey(episodeUrl: url, clipId: lower),
                          "an episode and one of its clips are different rows")
        XCTAssertNotEqual(SavedListRules.rowKey(episodeUrl: url, clipId: lower),
                          SavedListRules.rowKey(episodeUrl: url,
                                                clipId: "ultra-moment:ab12cd34-0000-4000-8000-0000000000aa"),
                          "two clips of one episode are different rows")
        XCTAssertNotEqual(SavedListRules.rowKey(episodeUrl: url, clipId: lower),
                          SavedListRules.rowKey(episodeUrl: url.lowercased(), clipId: lower),
                          "the URL case counts for a clip row as well")
    }

    // MARK: - SavedListItemDraft.episode

    private func queueItem(id: String = "guid-1",
                           audioUrl: String = "https://cdn.example/ep.mp3",
                           artworkUrl: String? = "https://cdn.example/art.jpg",
                           startSec: Int? = nil, endSec: Int? = nil,
                           queueClip: QueueClip? = nil) -> QueueItem {
        QueueItem(id: id, title: "Episode", podcastTitle: "Show", audioUrl: audioUrl, artworkUrl: artworkUrl,
                  durationSeconds: 1800, podcastUrl: "https://feed.example/rss", pubDate: nil,
                  startSec: startSec, endSec: endSec, queueClip: queueClip)
    }

    func test_episodeDraft_carriesTheQueueItemsAudioUrlVerbatim() {
        let url = "https://cdn.example/ep.mp3?utm_source=x"
        let draft = SavedListItemDraft.episode(queueItem(audioUrl: url))
        XCTAssertEqual(draft?.episodeUrl, url, "the raw enclosure string, never P3-stripped")
        XCTAssertEqual(draft?.episodeGuid, "guid-1")
        XCTAssertEqual(draft?.podcastUrl, "https://feed.example/rss")
        XCTAssertEqual(draft?.title, "Episode")
        XCTAssertEqual(draft?.podcastTitle, "Show")
        XCTAssertEqual(draft?.artUrl, "https://cdn.example/art.jpg")
        XCTAssertNil(draft?.clip, "an episode row has no clip")
    }

    func test_episodeDraft_noArtwork_isAnEmptyArtUrl() {
        XCTAssertEqual(SavedListItemDraft.episode(queueItem(artworkUrl: nil))?.artUrl, "")
    }

    func test_episodeDraft_guidlessItem_hasNilGuid() {
        let url = "https://cdn.example/ep.mp3"
        let rows: [(id: String, expected: String?, why: String)] = [
            (url, nil, "a guid-less episode is keyed by its URL, so it sends no guid"),
            ("", nil, "an empty guid is null on the wire, never \"\""),
            ("guid-1", "guid-1", "a real guid is kept"),
        ]
        for row in rows {
            let draft = SavedListItemDraft.episode(queueItem(id: row.id, audioUrl: url))
            XCTAssertNotNil(draft, "the item itself is storable: \(row.why)")
            XCTAssertEqual(draft?.episodeGuid, row.expected, row.why)
        }
    }

    func test_episodeDraft_isNilForAClipRowAndASegment() {
        let clip = QueueClip(id: "ultra-moment:00000000-0000-4000-8000-000000000001", title: "Moment",
                             startSec: 10, endSec: 70, parts: nil, episodeGuid: "guid-1")
        XCTAssertNotNil(clip)
        let rows: [(item: QueueItem, isEpisode: Bool, why: String)] = [
            (queueItem(), true, "an episode row is an episode"),
            (queueItem(id: "ultra-moment:00000000-0000-4000-8000-000000000001", queueClip: clip), false,
             "a clip row is not an episode"),
            (queueItem(id: "playback-segment:abc", startSec: 10, endSec: 70), false,
             "a bounded segment is not an episode"),
            (queueItem(startSec: 10, endSec: 10), true, "an empty window is no segment, so the row is an episode"),
        ]
        for row in rows {
            XCTAssertEqual(SavedListItemDraft.episode(row.item) != nil, row.isEpisode, row.why)
        }
    }

    // MARK: - SavedListItemDraft.clip

    private func source(guid: String = "guid-1", audioUrl: String = "https://cdn.example/ep.mp3",
                        artworkUrl: String? = "https://cdn.example/art.jpg") -> UltraRunSource {
        UltraRunSource(episodeGuid: guid, podcastUrl: "https://feed.example/rss", audioUrl: audioUrl,
                       episodeTitle: "Episode", podcastTitle: "Show", artworkUrl: artworkUrl, durationSeconds: 1800)
    }

    private func run(_ clip: QueueClip?) throws -> UltraRun {
        let clip = try XCTUnwrap(clip)
        return try XCTUnwrap(UltraRun(queueClip: clip))
    }

    func test_clipDraft_topicKeepsParts_momentHasNone() throws {
        let topicId = "ultra-topic:AB12CD34-0000-4000-8000-0000000000AA"
        let topic = try run(QueueClip(id: topicId, title: "The topic", startSec: 754, endSec: 6262,
                                      parts: [QueueClipPart(startSec: 754, endSec: 1201),
                                              QueueClipPart(startSec: 6020, endSec: 6262)],
                                      episodeGuid: nil))
        let topicDraft = SavedListItemDraft.clip(topic, source: source())
        XCTAssertEqual(topicDraft.clip, SavedListClip(id: topicId.lowercased(), title: "The topic",
                                                      startSec: 754, endSec: 6262,
                                                      parts: [QueueClipPart(startSec: 754, endSec: 1201),
                                                              QueueClipPart(startSec: 6020, endSec: 6262)]),
                       "a topic keeps its parts, with outer bounds, and the id the server stores (lowercase)")

        let momentId = "ultra-moment:FF00FF00-0000-4000-8000-0000000000BB"
        let moment = try run(QueueClip(id: momentId, title: "The moment", startSec: 100, endSec: 160,
                                       parts: nil, episodeGuid: nil))
        let momentDraft = SavedListItemDraft.clip(moment, source: source())
        XCTAssertEqual(momentDraft.clip, SavedListClip(id: momentId.lowercased(), title: "The moment",
                                                       startSec: 100, endSec: 160, parts: nil),
                       "a moment is one range and has no parts")
    }

    func test_clipDraft_readsTheEpisodeFromTheSource() throws {
        let moment = try run(QueueClip(id: "ultra-moment:00000000-0000-4000-8000-000000000001", title: "M",
                                       startSec: 5, endSec: 9, parts: nil, episodeGuid: nil))
        let url = "https://cdn.example/ep.mp3?utm_source=x"
        let draft = SavedListItemDraft.clip(moment, source: source(audioUrl: url))
        XCTAssertEqual(draft.episodeUrl, url, "the enclosure, verbatim")
        XCTAssertEqual(draft.episodeGuid, "guid-1")
        XCTAssertEqual(draft.podcastUrl, "https://feed.example/rss")
        XCTAssertEqual(draft.title, "Episode", "the row's title is the episode's; the clip's is in `clip`")
        XCTAssertEqual(draft.podcastTitle, "Show")
        XCTAssertEqual(draft.artUrl, "https://cdn.example/art.jpg")
        XCTAssertEqual(SavedListItemDraft.clip(moment, source: source(artworkUrl: nil)).artUrl, "")
    }

    func test_clipDraft_guidlessSource_hasNilGuid() throws {
        let moment = try run(QueueClip(id: "ultra-moment:00000000-0000-4000-8000-000000000001", title: "M",
                                       startSec: 5, endSec: 9, parts: nil, episodeGuid: nil))
        let url = "https://cdn.example/ep.mp3"
        let rows: [(guid: String, expected: String?, why: String)] = [
            // A guid-less clip names its episode by the audio URL (`UltraRunSource(queueItem:)`).
            (url, nil, "a guid-less clip's source carries the audio URL, so the draft sends no guid"),
            ("", nil, "an empty guid is null on the wire, never \"\""),
            ("g", "g", "a real guid is kept"),
        ]
        for row in rows {
            XCTAssertEqual(SavedListItemDraft.clip(moment, source: source(guid: row.guid, audioUrl: url)).episodeGuid,
                           row.expected, row.why)
        }
    }

    // MARK: - newId

    func test_newId_isLowercaseUUID() {
        let id = SavedListRules.newId()
        XCTAssertNotNil(UUID(uuidString: id), "a UUID")
        XCTAssertEqual(id, id.lowercased(), "in the server's spelling")
        XCTAssertEqual(id.count, 36)
        XCTAssertNotEqual(id, SavedListRules.newId(), "a new one each time")
    }
}
