// YourPodsTests/WatchWireFormatTests.swift
import XCTest
@testable import YourPods

final class WatchWireFormatTests: XCTestCase {

    // MARK: - Episode list items (the guid/imageUrl regression)

    func test_episodeListItem_roundTrip() {
        let item = WatchWireFormat.EpisodeListItem(
            guid: "ep-guid-1", title: "Episode One", duration: 1800,
            audioUrl: "https://example.com/1.mp3", imageUrl: "https://example.com/1.jpg")
        let dict = WatchWireFormat.encodeEpisodeListItem(item)
        // Wire keys are locked — the watch parses exactly these.
        XCTAssertEqual(dict["guid"] as? String, "ep-guid-1")
        XCTAssertEqual(dict["imageUrl"] as? String, "https://example.com/1.jpg")
        let decoded = WatchWireFormat.decodeEpisodeListItem(dict)
        XCTAssertEqual(decoded?.guid, "ep-guid-1")
        XCTAssertEqual(decoded?.title, "Episode One")
        XCTAssertEqual(decoded?.duration, 1800)
        XCTAssertEqual(decoded?.audioUrl, "https://example.com/1.mp3")
        XCTAssertEqual(decoded?.imageUrl, "https://example.com/1.jpg")
    }

    func test_episodeListItem_decodesLegacyKeys() {
        // EDGE: an old iOS build sends "id" + "artUri" — decoder must still work.
        let legacy: [String: Any] = ["id": "ep-guid-2", "title": "Old", "duration": 60,
                                     "audioUrl": "https://example.com/2.mp3",
                                     "artUri": "https://example.com/2.jpg"]
        let decoded = WatchWireFormat.decodeEpisodeListItem(legacy)
        XCTAssertEqual(decoded?.guid, "ep-guid-2")
        XCTAssertEqual(decoded?.imageUrl, "https://example.com/2.jpg")
    }

    func test_episodeListItem_missingGuid_returnsNil() {
        XCTAssertNil(WatchWireFormat.decodeEpisodeListItem(["title": "No id"]))
    }

    // MARK: - Library items

    func test_libraryItem_roundTrip() {
        let item = WatchWireFormat.LibraryItem(
            feedUrl: "https://example.com/feed", title: "Show",
            artUri: "https://example.com/art.jpg", author: "Host")
        let dict = WatchWireFormat.encodeLibraryItem(item)
        // Wire keys are locked: every shipped watch build parses exactly these four.
        XCTAssertEqual(dict as NSDictionary,
                       ["feedUrl": "https://example.com/feed", "title": "Show",
                        "artUri": "https://example.com/art.jpg", "author": "Host"] as NSDictionary)
        XCTAssertEqual(WatchWireFormat.decodeLibraryItem(dict), item)
    }

    func test_libraryItem_encodesMissingArtworkAsEmptyString() {
        // Shipped watch builds read `artUri` as a String; the key stays present.
        let dict = WatchWireFormat.encodeLibraryItem(
            WatchWireFormat.LibraryItem(feedUrl: "https://example.com/feed", title: "Show", artUri: nil, author: ""))
        XCTAssertEqual(dict["artUri"] as? String, "")
    }

    func test_libraryItem_decode_fallbacks() {
        typealias Item = WatchWireFormat.LibraryItem
        let cases: [(name: String, dict: [String: Any], expected: Item?)] = [
            ("EDGE: no feedUrl is not a podcast", ["title": "No feed"], nil),
            ("EDGE: only a feedUrl", ["feedUrl": "https://example.com/f"],
             Item(feedUrl: "https://example.com/f", title: WireString.unknownTitle, artUri: nil, author: "")),
            ("EDGE: empty artwork decodes as nil",
             ["feedUrl": "https://example.com/f", "title": "T", "artUri": "", "author": "A"],
             Item(feedUrl: "https://example.com/f", title: "T", artUri: nil, author: "A")),
        ]
        for testCase in cases {
            XCTAssertEqual(WatchWireFormat.decodeLibraryItem(testCase.dict), testCase.expected, testCase.name)
        }
    }

    func test_libraryFolderMetadata_roundTripsAndLegacyRowsStayFlat() {
        let row: [String: Any] = ["feedUrl": "https://example.com/f", "title": "Show",
                                  "folderId": "id-1", "folderName": "News", "folderOrder": 3]
        let decoded = WatchWireFormat.decodeLibraryItem(row)!
        let encoded = WatchWireFormat.encodeLibraryItem(decoded)
        XCTAssertEqual(encoded["folderId"] as? String, "id-1")
        XCTAssertEqual(encoded["folderName"] as? String, "News")
        XCTAssertEqual(encoded["folderOrder"] as? Int, 3)
        let old = WatchWireFormat.encodeLibraryItem(WatchWireFormat.decodeLibraryItem(["feedUrl": "old"])!)
        XCTAssertNil(old["folderId"])
        XCTAssertNil(old["folderName"])
        XCTAssertNil(old["folderOrder"])
    }

    func test_libraryReply_decode() {
        let item = WatchWireFormat.LibraryItem(
            feedUrl: "https://example.com/feed", title: "Show", artUri: nil, author: "Host")
        let row = WatchWireFormat.encodeLibraryItem(item)
        let cases: [(name: String, reply: [String: Any], expected: WatchWireFormat.LibraryReply)] = [
            ("the phone answered", ["status": "ok", "library": [row]], .library([item])),
            ("EDGE: an empty library is still an answer",
             ["status": "ok", "library": [[String: Any]]()], .library([])),
            ("EDGE: a row without a feedUrl is dropped, the rest kept",
             ["status": "ok", "library": [["title": "No feed"], row]], .library([item])),
            ("an older iPhone build answers a bare ok and sends the library as a message",
             ["status": "ok"], .sentSeparately),
            ("the phone could not read its library", ["status": "unavailable"], .unavailable),
            ("the phone's service is going away", ["status": "gone"], .unavailable),
            ("EDGE: an empty reply", [:], .unavailable),
        ]
        for testCase in cases {
            XCTAssertEqual(WatchWireFormat.decodeLibraryReply(testCase.reply), testCase.expected, testCase.name)
        }
    }

    // MARK: - Queue items

    func test_queueItem_roundTrip_preservesChapters() {
        let payload = WatchWireFormat.QueueItemPayload(
            id: "q1", title: "T", album: "Pod", artist: "Pod", duration: 100,
            position: 42, url: "https://example.com/a.mp3", artUri: "https://example.com/a.jpg",
            autoDownload: true, isAvailableOnPhone: true,
            chapters: [["startTime": 0.0, "title": "Intro"]])
        let dict = WatchWireFormat.encodeQueueItem(payload)
        let decoded = WatchWireFormat.decodeQueueItem(dict)
        XCTAssertEqual(decoded?.id, "q1")
        XCTAssertEqual(decoded?.position, 42)
        XCTAssertEqual(decoded?.autoDownload, true)
        XCTAssertEqual(decoded?.chapters?.first?["title"] as? String, "Intro")
    }

    // MARK: - Artwork fields

    /// The encoders write a missing image as `""` (WatchConnectivity payloads
    /// can't carry nil), and the watch then took `""` as a real URL — which beat
    /// every `??` fallback behind it. Absent artwork must decode as nil.
    func test_decode_emptyArtworkStrings_decodeAsNil() {
        let queue = WatchWireFormat.decodeQueueItem(WatchWireFormat.encodeQueueItem(.init(
            id: "q1", title: "T", album: "Pod", artist: "Pod", duration: 100,
            position: 0, url: nil, artUri: nil, autoDownload: false,
            isAvailableOnPhone: true, chapters: nil, podcastArtUri: nil)))
        let list = WatchWireFormat.decodeEpisodeListItem(WatchWireFormat.encodeEpisodeListItem(.init(
            guid: "g1", title: "T", duration: 60, audioUrl: nil, imageUrl: nil,
            podcastImageUrl: nil)))
        let legacyList = WatchWireFormat.decodeEpisodeListItem(
            ["guid": "g2", "imageUrl": "", "artUri": "https://example.com/legacy.jpg"])

        let cases: [(name: String, value: String?, expected: String?)] = [
            ("queue artUri", queue?.artUri, nil),
            ("queue podcastArtUri", queue?.podcastArtUri, nil),
            ("list imageUrl", list?.imageUrl, nil),
            ("list podcastImageUrl", list?.podcastImageUrl, nil),
            ("EDGE: empty imageUrl falls through to legacy artUri", legacyList?.imageUrl,
             "https://example.com/legacy.jpg"),
        ]
        for c in cases {
            XCTAssertEqual(c.value, c.expected, c.name)
        }
    }

    func test_podcastArtwork_roundTrips_forQueueAndEpisodeListItems() {
        let queue = WatchWireFormat.decodeQueueItem(WatchWireFormat.encodeQueueItem(.init(
            id: "q1", title: "T", album: "Pod", artist: "Pod", duration: 100,
            position: 0, url: nil, artUri: "https://example.com/ep.jpg", autoDownload: false,
            isAvailableOnPhone: true, chapters: nil,
            podcastArtUri: "https://example.com/logo.jpg")))
        let listDict = WatchWireFormat.encodeEpisodeListItem(.init(
            guid: "g1", title: "T", duration: 60, audioUrl: nil,
            imageUrl: "https://example.com/ep.jpg", podcastImageUrl: "https://example.com/logo.jpg"))

        XCTAssertEqual(queue?.podcastArtUri, "https://example.com/logo.jpg")
        // Same key Recently Updated has always sent, so older watch builds keep reading it.
        XCTAssertEqual(listDict["podcastArtUri"] as? String, "https://example.com/logo.jpg")
        XCTAssertEqual(WatchWireFormat.decodeEpisodeListItem(listDict)?.podcastImageUrl,
                       "https://example.com/logo.jpg")
    }

    // MARK: - Feed credentials (iPhone -> Watch, protected feeds)

    func test_feedCredentials_roundTrip() {
        let set = WatchWireFormat.FeedCredentialSet(version: 1_763_000_000_000, items: [
            .init(feedUrl: "https://a.example.com/feed.xml", username: "alice", password: "p:w"),
            .init(feedUrl: "http://b.example.com/rss", username: "bob", password: "hunter2"),
        ])

        let dict = WatchWireFormat.encodeFeedCredentials(set)

        XCTAssertEqual(Array(dict.keys), ["feed_credentials"], "one top-level key, spelled as the wire key")
        XCTAssertEqual(WatchWireFormat.feedCredentialsKey, "feed_credentials")
        XCTAssertEqual(WatchWireFormat.decodeFeedCredentials(dict), set)
    }

    func test_feedCredentials_decodeRejectsMissingVersionAndDropsIncompleteItems_table() {
        let good: [String: Any] = ["feedUrl": "https://a.example.com/feed", "username": "u", "password": "p"]
        var noPassword = good
        noPassword["password"] = nil
        var noUsername = good
        noUsername["username"] = nil
        var noFeedUrl = good
        noFeedUrl["feedUrl"] = nil
        let version: Int64 = 1_763_000_000_000
        let goodItem = WatchWireFormat.FeedCredential(feedUrl: "https://a.example.com/feed", username: "u", password: "p")

        let rows: [(name: String, userInfo: [String: Any], expected: WatchWireFormat.FeedCredentialSet?)] = [
            ("no feed_credentials key", ["other": 1], nil),
            ("no version", ["feed_credentials": ["items": [good]]], nil),
            ("no items array: a malformed set must not wipe the Watch",
             ["feed_credentials": ["version": version]], nil),
            ("an item missing password is dropped",
             ["feed_credentials": ["version": version, "items": [good, noPassword]]],
             .init(version: version, items: [goodItem])),
            ("an item missing username is dropped",
             ["feed_credentials": ["version": version, "items": [noUsername, good]]],
             .init(version: version, items: [goodItem])),
            ("an item missing feedUrl is dropped",
             ["feed_credentials": ["version": version, "items": [noFeedUrl]]],
             .init(version: version, items: [])),
            ("an empty set is a real answer: it wipes the Watch",
             ["feed_credentials": ["version": version, "items": [[String: Any]]()]],
             .init(version: version, items: [])),
        ]
        for row in rows {
            XCTAssertEqual(WatchWireFormat.decodeFeedCredentials(row.userInfo), row.expected, row.name)
        }
    }

    func test_basicAuthHeader_matchesKeychainHelperEncoding() {
        let credential = WatchWireFormat.FeedCredential(feedUrl: "x", username: "yp", password: "s3:cr3t")
        XCTAssertEqual(credential.basicAuthHeader, "Basic eXA6czM6Y3IzdA==")
    }

    func test_feedCredential_descriptionsNeverContainThePassword() {
        let secret = "hunter2-SECRET"
        let credential = WatchWireFormat.FeedCredential(feedUrl: "https://a.example.com/feed.xml",
                                                        username: "alice", password: secret)
        let set = WatchWireFormat.FeedCredentialSet(version: 7, items: [credential])

        let renderings: [(name: String, text: String)] = [
            ("credential, describing", String(describing: credential)),
            ("credential, reflecting", String(reflecting: credential)),
            ("credential, interpolated", "\(credential)"),
            ("credential in an array", String(describing: [credential])),
            ("credential in an optional", String(describing: Optional(credential))),
            ("set, describing", String(describing: set)),
            ("set, reflecting", String(reflecting: set)),
            ("set, interpolated", "\(set)"),
        ]
        for rendering in renderings {
            // The message names the rendering, never its text: that text is what must not hold the password.
            XCTAssertFalse(rendering.text.contains(secret), "\(rendering.name) shows the password")
        }

        // Redaction keeps what a log line needs to tell two logins apart.
        let shown = String(describing: credential)
        XCTAssertTrue(shown.contains("https://a.example.com/feed.xml"), "the feed URL stays visible")
        XCTAssertTrue(shown.contains("alice"), "the username stays visible")
        XCTAssertTrue(shown.contains("<redacted>"), "the password is replaced by a marker")
    }

    // MARK: - Feed URLs and the P3 flag on the rows

    func test_rows_carryFeedKeys_absentWhenNil_table() {
        let feed = "https://example.com/feed.xml"
        // sent -> what the wire holds and what decodes. nil and "" both leave the key out.
        let urlRows: [(sent: String?, expected: String?)] = [(feed, feed), (nil, nil), ("", nil)]
        for row in urlRows {
            let queue = WatchWireFormat.encodeQueueItem(.init(
                id: "q1", title: "T", album: "A", artist: "A", duration: 1, position: 0,
                url: nil, artUri: nil, autoDownload: false, isAvailableOnPhone: true,
                chapters: nil, podcastUrl: row.sent))
            XCTAssertEqual(queue["podcastUrl"] as? String, row.expected, "queue wire, sent \(row.sent ?? "nil")")
            XCTAssertEqual(queue.keys.contains("podcastUrl"), row.expected != nil, "queue key, sent \(row.sent ?? "nil")")
            XCTAssertEqual(WatchWireFormat.decodeQueueItem(queue)?.podcastUrl, row.expected, "queue decode, sent \(row.sent ?? "nil")")

            let list = WatchWireFormat.encodeEpisodeListItem(.init(
                guid: "g1", title: "T", duration: 1, audioUrl: nil, imageUrl: nil, feedUrl: row.sent))
            XCTAssertEqual(list["feedUrl"] as? String, row.expected, "list wire, sent \(row.sent ?? "nil")")
            XCTAssertEqual(list.keys.contains("feedUrl"), row.expected != nil, "list key, sent \(row.sent ?? "nil")")
            XCTAssertEqual(WatchWireFormat.decodeEpisodeListItem(list)?.feedUrl, row.expected, "list decode, sent \(row.sent ?? "nil")")
        }

        // The P3 flag rides on a library row only when it is on.
        for privacyMode in [true, false] {
            let dict = WatchWireFormat.encodeLibraryItem(.init(
                feedUrl: feed, title: "T", artUri: nil, author: "A", privacyMode: privacyMode))
            XCTAssertEqual(dict["privacyMode"] as? Bool, privacyMode ? true : nil, "wire, privacyMode \(privacyMode)")
            XCTAssertEqual(dict.keys.contains("privacyMode"), privacyMode, "key, privacyMode \(privacyMode)")
            XCTAssertEqual(WatchWireFormat.decodeLibraryItem(dict)?.privacyMode, privacyMode, "decode, privacyMode \(privacyMode)")
        }
        let oldPhone: [String: Any] = ["feedUrl": feed, "title": "T", "artUri": "", "author": "A"]
        XCTAssertEqual(WatchWireFormat.decodeLibraryItem(oldPhone)?.privacyMode, false,
                       "a row from an iPhone that never sends the key is not private-mode")
    }

    func test_playableURL_stripsOnlyWithPrivacyMode_table() {
        let tracked = "https://dts.podtrac.com/redirect.mp3/cdn.example.com/ep.mp3"
        let stripped = TrackingURLStripper.strip(tracked).url
        XCTAssertNotEqual(stripped, tracked, "fixture: the stripper must change this URL, or the table proves nothing")

        let rows: [(raw: String?, privacyMode: Bool, expected: String?)] = [
            (tracked, true, stripped),
            (tracked, false, tracked),
            (nil, true, nil),
            ("", true, ""),
        ]
        for row in rows {
            XCTAssertEqual(WatchWireFormat.playableURL(row.raw, privacyMode: row.privacyMode), row.expected,
                           "raw \(row.raw ?? "nil"), privacyMode \(row.privacyMode)")
        }
    }

    // MARK: - Actions

    func test_action_roundTrip() {
        let dict = WatchWireFormat.encodeAction(.updateProgress, episodeId: "e1",
                                                position: 90, sentAt: 1_700_000_000)
        XCTAssertEqual(dict["command"] as? String, "update_progress")
        let decoded = WatchWireFormat.decodeAction(dict)
        XCTAssertEqual(decoded?.action, .updateProgress)
        XCTAssertEqual(decoded?.episodeId, "e1")
        XCTAssertEqual(decoded?.position, 90)
        XCTAssertEqual(decoded?.sentAt, 1_700_000_000)
    }

    func test_action_commandStrings_matchLegacyProtocol() {
        // These strings are the live protocol — never change them.
        XCTAssertEqual(WatchWireFormat.encodeAction(.markAsPlayed, episodeId: "e", position: nil, sentAt: 0)["command"] as? String, "mark_as_played")
        XCTAssertEqual(WatchWireFormat.encodeAction(.removeFromQueue, episodeId: "e", position: nil, sentAt: 0)["command"] as? String, "remove_from_queue")
    }

    func test_action_feedUrl_isSentOnlyForFeedCheckEpisodes() {
        let plain = WatchWireFormat.encodeAction(.markAsPlayed, episodeId: "e", position: nil, sentAt: 1)
        XCTAssertNil(plain["feedUrl"], "an ordinary action keeps its old shape")
        let decodedPlain = WatchWireFormat.decodeAction(plain)
        XCTAssertEqual(decodedPlain?.episodeId, "e", "an old-shape action still decodes")
        XCTAssertNil(decodedPlain?.feedUrl)

        let found = WatchWireFormat.encodeAction(.updateProgress, episodeId: "e", position: 30, sentAt: 1,
                                                 feedUrl: "https://example.com/feed")
        XCTAssertEqual(found["feedUrl"] as? String, "https://example.com/feed")
        XCTAssertEqual(WatchWireFormat.decodeAction(found)?.feedUrl, "https://example.com/feed")
        XCTAssertEqual(WatchWireFormat.decodeAction(found)?.position, 30)
    }
}
