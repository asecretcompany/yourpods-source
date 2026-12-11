// YourPodsTests/TranslationModelTests.swift
import XCTest
@testable import YourPods

final class TranslationRecordCodingTests: XCTestCase {
    private func json(_ value: some Encodable) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: YourPodsProClient.camelCaseEncoder().encode(value)) as? [String: Any])
    }

    func test_encode_usesTheSpecKeys_andOmitsEveryNilField() throws {
        let record = TranslationRecord(
            feedUrl: "https://example.com/feed.xml", enclosureUrl: "https://cdn.example.com/412.mp3",
            kind: .translation, lang: "nl", sourceLang: "en", engine: TranslationEngine(translate: "apple-translation"),
            updatedAt: "2026-10-16T18:02:11.412Z", source: TranslationSourceHashes(title: "abc"),
            text: TranslationText(title: "Titel", chapters: [TranslatedChapter(startSec: 0, title: "Intro")]))
        let body = try json(record)
        XCTAssertEqual(Set(body.keys), ["feedUrl", "enclosureUrl", "kind", "lang", "sourceLang", "engine", "updatedAt", "source", "text"])
        XCTAssertEqual(body["kind"] as? String, "translation")
        XCTAssertEqual(body["engine"] as? [String: String], ["translate": "apple-translation"], "engine is an object")
        XCTAssertEqual(Set((body["source"] as? [String: Any] ?? [:]).keys), ["title"])
        XCTAssertEqual(Set((body["text"] as? [String: Any] ?? [:]).keys), ["title", "chapters"])
    }

    func test_engineTokens_matchTheServersPattern() {
        XCTAssertNotNil(TranslationEngine.appleTranslation.range(of: TranslationEngine.tokenPattern, options: .regularExpression),
                        "a token outside ^[a-z0-9][a-z0-9.-]{0,63}$ is dropped as bad_engine")
    }

    func test_forPush_neverCarriesTheServersCursor() throws {
        var record = TranslationRecord(feedUrl: "f", enclosureUrl: "e", kind: .translation, lang: "nl")
        record.serverUpdatedAt = "2026-10-16T18:02:11.412345Z"
        XCTAssertNil(try json(record.forPush)["serverUpdatedAt"])
    }

    func test_tombstone_isTheIdentityKindLanguageTimeAndDeleted() throws {
        let live = TranslationRecord(feedUrl: "f", guid: "g", enclosureUrl: "e", kind: .translation, lang: "nl",
                                     sourceLang: "en", text: TranslationText(title: "T"))
        let body = try json(TranslationRecord.tombstone(of: live, updatedAt: "2026-10-16T18:02:11.412Z"))
        XCTAssertEqual(Set(body.keys), ["feedUrl", "guid", "enclosureUrl", "kind", "lang", "updatedAt", "deleted"])
        XCTAssertEqual(body["deleted"] as? Bool, true)
    }

    func test_itemList_skipsAnItemThatDoesNotDecode_andKeepsTheRest() throws {
        let data = Data(#"{"items":[{"feedUrl":"f","enclosureUrl":"e","kind":"translation","lang":"nl"},{"feedUrl":"f","enclosureUrl":"e","kind":"subtitle","lang":"nl"},{"kind":"translation"}]}"#.utf8)
        let list = try JSONDecoder().decode(TranslationItemList.self, from: data)
        XCTAssertEqual(list.items.map(\.lang), ["nl"])
        XCTAssertEqual(list.skipped, 2)
        XCTAssertEqual(try JSONDecoder().decode(TranslationItemList.self, from: Data("{}".utf8)), TranslationItemList(items: []))
    }
}

final class TranslationClockTests: XCTestCase {
    func test_stamp_isRFC3339UTCWithMilliseconds() {
        XCTAssertEqual(TranslationClock.stamp(Date(timeIntervalSince1970: 1_792_173_731.5)), "2026-10-16T18:02:11.500Z")
    }

    func test_date_readsEveryShapeTheServerEmits() {
        // RFC3339Nano, UTC Z, 0–6 fraction digits with trailing zeros dropped; this app's own milliseconds; an offset.
        let base = Date(timeIntervalSince1970: 1_792_173_731)   // 2026-10-16T18:02:11Z
        let cases: [(String, TimeInterval?)] = [
            ("2026-10-16T18:02:11Z", 0), ("2026-10-16T18:02:11.9Z", 0.9), ("2026-10-16T18:02:11.1Z", 0.1),
            ("2026-10-16T18:02:11.412Z", 0.412), ("2026-10-16T18:02:11.412345Z", 0.412), ("2026-10-16T18:02:11.411999999Z", 0.411),
            ("2026-10-16T18:02:11.412345+00:00", 0.412), ("garbage", nil), ("", nil),
        ]
        for (stamp, offset) in cases {
            let parsed = TranslationClock.date(stamp)
            if let offset { XCTAssertEqual(parsed?.timeIntervalSince(base) ?? -1, offset, accuracy: 0.0005, stamp) }
            else { XCTAssertNil(parsed, stamp) }
        }
    }

    /// Apply unless the local copy is strictly newer; a tie applies; a pulled stamp that is absent or
    /// unreadable applies (the server copy wins); a local copy with no readable stamp never blocks.
    func test_pulledApplies_isRule4() {
        let cases: [(pulled: String?, local: String?, applies: Bool)] = [
            ("2026-10-16T18:02:11.413Z", "2026-10-16T18:02:11.412Z", true),
            ("2026-10-16T18:02:11.412Z", "2026-10-16T18:02:11.412Z", true),     // a tie applies
            ("2026-10-16T18:02:11.411Z", "2026-10-16T18:02:11.412Z", false),
            (nil, "2026-10-16T18:02:11.412Z", true),                              // no stamp: the server copy wins
            ("garbage", "2026-10-16T18:02:11.412Z", true),
            ("2026-10-16T18:02:11.412Z", nil, true),
            ("2026-10-16T18:05:39.9Z", "2026-10-16T18:05:39.900Z", true),         // the fixture's 1-digit fraction
            ("2026-10-16T18:02:11.412345Z", "2026-10-16T18:02:11.413Z", false),
        ]
        for c in cases {
            XCTAssertEqual(TranslationClock.pulledApplies(c.pulled, over: c.local), c.applies, "\(c.pulled ?? "nil") over \(c.local ?? "nil")")
        }
    }
}

final class TranslationLanguageTests: XCTestCase {
    func test_bareTag_readsEveryFormAFeedALocaleOrTheServerUses() {
        let cases: [(String?, String?)] = [
            ("en", "en"), ("en-US", "en"), ("en_us", "en"), (" NL ", "nl"), ("de-DE-1996", "de"), ("zh-Hant-TW", "zh"),
            ("fil", "fil"), ("", nil), (nil, nil), ("english", nil), ("e", nil), ("12", nil),
        ]
        for (raw, expected) in cases { XCTAssertEqual(TranslationLanguage.bareTag(raw), expected, raw ?? "nil") }
    }

    func test_target_isTheChosenOneOfTheSix_elseTheDevicesFirstOfTheSix_elseEnglish() {
        let cases: [(chosen: String?, preferred: [String], expected: String)] = [
            (nil, ["nl-NL", "en-US"], "nl"), (nil, ["ja-JP", "fr-FR"], "fr"),
            (nil, ["ja-JP"], "en"),             // EDGE: a phone in none of the six reads English
            ("de", ["nl-NL"], "de"),
            ("ja", ["nl-NL"], "nl"),            // EDGE: a synced value the apps do not offer reads as the default
            ("DE-de", ["en"], "de"),            // EDGE: a region form, as the web's prompt or another client may store it
            ("", ["it"], "it"),
        ]
        for c in cases {
            XCTAssertEqual(TranslationLanguage.target(chosen: c.chosen, preferred: c.preferred), c.expected, "\(c.chosen ?? "nil") \(c.preferred)")
        }
    }
}

final class TranslationEpisodeRefTests: XCTestCase {
    private let feed = "https://example.com/feed.xml"
    private let audio = "https://cdn.example.com/412.mp3"

    func test_guid_isSentOnlyWhenTheFeedGaveOne() {
        let cases: [(guid: String?, expected: String?)] = [
            ("ep-412", "ep-412"), ("  ep-412 ", "ep-412"),
            (audio, nil),                       // RSSService's made-up GUID: the enclosure URL
            ("  \(audio)", nil), ("", nil), (nil, nil),
        ]
        for c in cases { XCTAssertEqual(TranslationEpisodeRef(feedUrl: feed, guid: c.guid, audioUrl: audio)?.guid, c.expected, c.guid ?? "nil") }
    }

    func test_EDGE_noEnclosure_orNoFeed_meansNoIdentity_soTheRecordNeverLeavesTheDevice() {
        XCTAssertNil(TranslationEpisodeRef(feedUrl: feed, guid: "a-random-uuid", audioUrl: nil))
        XCTAssertNil(TranslationEpisodeRef(feedUrl: feed, guid: "ep", audioUrl: "  "))
        XCTAssertNil(TranslationEpisodeRef(feedUrl: nil, guid: "ep", audioUrl: audio))
        XCTAssertNil(TranslationEpisodeRef(feedUrl: "", guid: "ep", audioUrl: audio))
    }

    func test_EDGE_aPublisherGuidEqualToTheEnclosure_getsTheServerKeyAnEnclosureOnlyRecordGets() throws {
        let publisherGuid = try XCTUnwrap(TranslationEpisodeRef(feedUrl: feed, guid: audio, audioUrl: audio))
        let enclosureOnly = try XCTUnwrap(TranslationEpisodeRef(feedUrl: feed, guid: nil, audioUrl: audio))
        XCTAssertEqual(publisherGuid.serverKey, enclosureOnly.serverKey)
        XCTAssertEqual(publisherGuid.serverKey, audio)
    }

    func test_storageKeys_areTheGuidsFirst_thenTheEnclosures() throws {
        XCTAssertEqual(try XCTUnwrap(TranslationEpisodeRef(feedUrl: feed, guid: "ep-412", audioUrl: audio)).storageKeys, ["g\nep-412", "a\n\(audio)"])
        XCTAssertEqual(try XCTUnwrap(TranslationEpisodeRef(feedUrl: feed, guid: nil, audioUrl: audio)).storageKeys, ["a\n\(audio)"])
    }

    func test_episodeKey_followsTheServersCoalesce() {
        XCTAssertEqual(TranslationEpisodeRef.episodeKey(guid: "ep", enclosureUrl: audio), "g\nep")
        XCTAssertEqual(TranslationEpisodeRef.episodeKey(guid: "", enclosureUrl: audio), "a\n\(audio)")
        XCTAssertEqual(TranslationEpisodeRef.episodeKey(guid: nil, enclosureUrl: audio), "a\n\(audio)")
        XCTAssertEqual(TranslationEpisodeRef.episodeKey(guid: "ep", enclosureUrl: nil), "g\nep", "a long enclosure is dropped beside a guid")
        XCTAssertNil(TranslationEpisodeRef.episodeKey(guid: nil, enclosureUrl: nil))
    }

    func test_matches_isTheSameFeedAndTheSameGuidOrEnclosure() throws {
        let ref = try XCTUnwrap(TranslationEpisodeRef(feedUrl: feed, guid: "ep-412", audioUrl: audio))
        let cases: [(TranslationRecord, Bool)] = [
            (TranslationRecord(feedUrl: feed, guid: "ep-412", kind: .translation, lang: "nl"), true),
            (TranslationRecord(feedUrl: feed, enclosureUrl: audio, kind: .translation, lang: "nl"), true),
            (TranslationRecord(feedUrl: feed, guid: "other", enclosureUrl: "https://cdn.example.com/x.mp3", kind: .translation, lang: "nl"), false),
            (TranslationRecord(feedUrl: "https://elsewhere.example.com/feed.xml", guid: "ep-412", kind: .translation, lang: "nl"), false),
        ]
        for (record, expected) in cases { XCTAssertEqual(TranslationEpisodeRef.matches(record, ref), expected, "\(record.guid ?? "-") \(record.enclosureUrl ?? "-")") }
    }
}

final class TranslationHashesTests: XCTestCase {
    func test_sha256Hex_isLowercaseHexOfTheUTF8Bytes() {
        XCTAssertEqual(TranslationHashes.sha256Hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func test_chaptersString_isStartTabTitle_joinedByNewline_wholeSecondsWithoutAFraction() {
        XCTAssertEqual(TranslationHashes.chaptersString([(0, "Intro"), (61.5, "Part two"), (120, "End")]), "0\tIntro\n61.5\tPart two\n120\tEnd")
    }

    func test_current_hashesOnlyWhatTheEpisodeHas() {
        XCTAssertEqual(TranslationHashes.current(title: "T", description: nil, chapters: [], ultraGeneration: nil),
                       TranslationSourceHashes(title: TranslationHashes.sha256Hex("T")))
        let full = TranslationHashes.current(title: "T", description: "<p>D</p>", chapters: [(0, "Intro")], ultraGeneration: 2)
        XCTAssertEqual(full.description, TranslationHashes.sha256Hex("<p>D</p>"))
        XCTAssertEqual(full.chapters, TranslationHashes.sha256Hex("0\tIntro"))
        XCTAssertEqual(full.ultraGeneration, 2)
    }
}
