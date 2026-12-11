// YourPodsTests/UltraFixturesTests.swift
import XCTest
import CryptoKit
@testable import YourPods

/// The twenty-two `ultra-*.json` fixtures vendored from the server (among them `ultra-refusals`, the four ratings
/// fixtures `ultra-feedback-request`, `ultra-feedback-response`, `ultra-feedback-cleared-response` and
/// `ultra-episode-feedback-response`, `ultra-clip-played-request`, `ultra-episode-topics-response`, the worker's
/// `ultra-transcript` and `ultra-chapters`, `ultra-episode-redesign-response`, `ultra-showcase-response`,
/// `ultra-credits-enhanced-response` and `ultra-credits-yearly-response`) are in this test bundle,
/// parse, and hold the shape the tests that read them assume. A fixture missing from the bundle makes every
/// test that reads it fail on a thrown error; this class says so in one place.
final class UltraFixturesTests: XCTestCase {

    static let names = [
        "ultra-credits-response", "ultra-episode-processing-response", "ultra-episode-ready-response",
        "ultra-episodes-response", "ultra-feed-keys", "ultra-follow-request", "ultra-follows-response",
        "ultra-refusals", "ultra-requests-response", "ultra-unlock-request", "ultra-clip-played-request",
        "ultra-episode-topics-response", "ultra-transcript", "ultra-chapters",
        "ultra-feedback-request", "ultra-feedback-response", "ultra-feedback-cleared-response",
        "ultra-episode-feedback-response", "ultra-episode-redesign-response", "ultra-showcase-response",
        "ultra-credits-enhanced-response", "ultra-credits-yearly-response",
    ]

    // MARK: - The bundle

    func test_everyVendoredFixture_loadsAsAJSONObject() {
        XCTAssertEqual(Self.names.count, 22)
        for name in Self.names {
            XCTAssertNoThrow(try UltraFixtures.object(name),
                             "\(name).json must be in the test bundle and hold a JSON object")
        }
    }

    func test_aMissingFixture_throwsAnErrorNamingTheFile() {
        XCTAssertThrowsError(try UltraFixtures.data("ultra-no-such-fixture")) { error in
            XCTAssertTrue(String(describing: error).contains("ultra-no-such-fixture"),
                          "the error must name the file: \(error)")
        }
    }

    // MARK: - The topics fixture is the server's

    /// `ultra-episode-topics-response.json` was hand-written until the server published its
    /// own. The server's file is vendored verbatim, so it carries no `_note` of ours;
    /// a `_note` back in it would mean the hand-written copy came back over the vendored one.
    func test_theTopicsFixture_isTheServersFile_notTheHandWrittenOne() throws {
        let fixture = try UltraFixtures.object("ultra-episode-topics-response")
        XCTAssertNil(fixture["_note"], "the vendored topics fixture carries no note of ours")
        let topics = try XCTUnwrap(fixture["topics"] as? [[String: Any]])
        XCTAssertEqual(topics.map { $0["id"] as? String }, ["ultra-topic:6d2f1b4e-0c3a-4f7e-9a1b-5e8c2d7f3a10"])
        XCTAssertEqual((fixture["moments"] as? [Any])?.count, 3)
        // Absent when false: the server fixture holds neither flag.
        XCTAssertNil(fixture["topicsOmitted"])
        XCTAssertNil(fixture["topicsRetrying"])
    }

    // MARK: - The redesign fixture is the server's

    /// `ultra-episode-redesign-response.json` is vendored byte for byte from the server
    /// (the episode screen's fields, and later `sponsors`). It is the only fixture with the five screen fields; the ready and topics fixtures are the case
    /// with none of them, which the server's API says is the common one (every field is omitted when absent, never null or empty).
    func test_theRedesignFixture_isTheServersBytes_andTheOnlyOneWithTheScreenFields() throws {
        XCTAssertEqual(Self.sha256Hex(try UltraFixtures.data("ultra-episode-redesign-response")),
                       "430e8382282f2202e99e37c4701a8c4fd9507e08d74ee9aba54036ea1df46405")
        let redesign = try UltraFixtures.object("ultra-episode-redesign-response")
        for key in ["roster", "bottomLine", "keyPointDetails", "chapterNotes"] { XCTAssertNotNil(redesign[key], key) }
        XCTAssertNotNil((redesign["topics"] as? [[String: Any]])?.first?["why"])
        for name in ["ultra-episode-ready-response", "ultra-episode-topics-response"] {   // the case with none of them
            let object = try UltraFixtures.object(name)
            for key in ["roster", "bottomLine", "keyPointDetails", "chapterNotes"] { XCTAssertNil(object[key], "\(name): \(key)") }
            XCTAssertTrue(((object["topics"] as? [[String: Any]]) ?? []).allSatisfy { $0["why"] == nil }, name)
        }
    }

    // MARK: - The sponsors fixture is the server's

    /// The server's redesign fixture gained `sponsors`: there is
    /// no separate sponsors file. The names decode in the order the server wrote them.
    func test_theSponsorsFixture_decodes() throws {
        let state = try JSONDecoder().decode(UltraEpisodeState.self, from: UltraFixtures.data("ultra-episode-redesign-response"))
        XCTAssertEqual(state.sponsors?.map(\.name), ["GiveDirectly", "LMNT"])
    }

    // MARK: - The worker's two files are the server's

    /// `ultra-transcript.json` and `ultra-chapters.json` are the files the Ultra worker writes, vendored byte for
    /// byte from the server (the web's own parsers read the same bytes). They hold the agreed shapes:
    /// a transcript segment whose speaker is unresolved omits the key, and a chapter carries `startTime` and `title` only.
    func test_theWorkerFiles_areTheServersBytes_andHoldTheRuledShapes() throws {
        let transcript = try UltraFixtures.object("ultra-transcript")
        XCTAssertEqual(transcript["version"] as? String, "1.0.0")
        let segments = try XCTUnwrap(transcript["segments"] as? [[String: Any]])
        XCTAssertEqual(segments.count, 5)
        let unresolved = try XCTUnwrap(segments.dropFirst(2).first, "the fixture needs its third segment, the one with no speaker")
        XCTAssertNil(unresolved["speaker"], "an unresolved speaker is omitted, never null or empty")
        let chapters = try UltraFixtures.object("ultra-chapters")
        XCTAssertEqual(chapters["version"] as? String, "1.2.0")
        XCTAssertEqual((chapters["chapters"] as? [[String: Any]])?.map { Set($0.keys) }, [["startTime", "title"], ["startTime", "title"]])
        // "Byte for byte" is pinned, not just claimed: these are the digests of the server's files (the sidecar
        // `ultra-transcript.provenance.json` records the transcript's). A re-vendor changes them here on purpose.
        XCTAssertEqual(Self.sha256Hex(try UltraFixtures.data("ultra-transcript")),
                       "7f79926404a3b6bb7007518fd0292f823742d86946541338abe275d81a7c634c")
        XCTAssertEqual(Self.sha256Hex(try UltraFixtures.data("ultra-chapters")),
                       "915f6c5d3099eec5eeffcb7c54c65a9d9ca1c5c30fc4730dc38f297149ff87c8")
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - The episodes fixture is the server's

    /// `ultra-episodes-response.json` was first vendored before the server added `showcase` (the key is
    /// always present). It is re-vendored from the server since; a copy without the key would mean the old file came back over
    /// it. The decoder reads the key into `UltraFeedEpisodes.showcase` (false when absent); the file's `false` reads as it did before the key was read.
    func test_theEpisodesFixture_carriesTheServersShowcaseKey_andTheDecoderReadsIt() throws {
        let fixture = try UltraFixtures.object("ultra-episodes-response")
        XCTAssertEqual(fixture["showcase"] as? Bool, false, "the server's file states `showcase` on every list")
        let decoded = try JSONDecoder().decode(UltraFeedEpisodes.self, from: UltraFixtures.data("ultra-episodes-response"))
        var withoutKey = fixture
        withoutKey["showcase"] = nil
        let baseline = try JSONDecoder().decode(UltraFeedEpisodes.self, from: JSONSerialization.data(withJSONObject: withoutKey))
        XCTAssertEqual(decoded, baseline, "the file's `showcase: false` reads the same as a copy without the key, because an absent key reads as false")
        XCTAssertTrue(decoded.following)
        XCTAssertEqual(decoded.episodes.count, 5)
        XCTAssertFalse(decoded.showcase)
        var flagged = fixture; flagged["showcase"] = true
        XCTAssertTrue(try JSONDecoder().decode(UltraFeedEpisodes.self, from: JSONSerialization.data(withJSONObject: flagged)).showcase)
    }

    // MARK: - The showcase fixture is the server's

    func test_theShowcaseFixture_isTheServersBytes() throws {
        XCTAssertEqual(Self.sha256Hex(try UltraFixtures.data("ultra-showcase-response")),
                       "5cbc6b843ed010968e07b66ec27b7535bb58d9c7b91380f3ed0960d25906e3f7")
    }

    // MARK: - The yearly credits fixture is the server's

    /// `ultra-credits-yearly-response.json` is vendored from the server, its descriptive text shortened for this repository.
    /// Unlike `ultra-credits-response.json` it is a wrapped fixture, its answer at `responses[0].body`. A yearly subscriber's allowance
    /// is the monthly one: `refillAt` is one month after `periodStart` (2026-12-05 to 2027-01-05), never the end of the paid year, so the
    /// app's gauge date stays monthly whatever the plan.
    func test_theYearlyCreditsFixture_isTheServersBytes_andRefillsMonthly() throws {
        XCTAssertEqual(Self.sha256Hex(try UltraFixtures.data("ultra-credits-yearly-response")),
                       "874a83ea039e49a008ab00393693b64f9b1329e084700e6be96492e812128e51")
        let fixture = try UltraFixtures.object("ultra-credits-yearly-response")
        XCTAssertEqual(fixture["endpoint"] as? String, "GET /api/yourpods/ultra/credits")
        let responses = try XCTUnwrap(fixture["responses"] as? [[String: Any]])
        XCTAssertEqual(responses.count, 1, "one answer; a new one needs a check here")
        XCTAssertEqual(responses.first?["status"] as? Int, 200)
        let body = try XCTUnwrap(responses.first?["body"] as? [String: Any])
        let credits = try JSONDecoder().decode(UltraCredits.self, from: JSONSerialization.data(withJSONObject: body))

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let periodStart = try XCTUnwrap(utc.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 9)))
        XCTAssertEqual(credits.periodStart, periodStart)
        XCTAssertEqual(credits.refillAt, utc.date(byAdding: .month, value: 1, to: periodStart), "one month after periodStart")
        XCTAssertEqual(credits.allowance, 2000, "the monthly allowance")
    }

    // MARK: - The two fixtures whose shape is pinned here

    func test_theRefusalsFixture_holdsTheFifteenRefusals_ofSpec12_2AndContract10_12() throws {
        let refusals = try XCTUnwrap(UltraFixtures.object("ultra-refusals")["refusals"] as? [String: Any])
        XCTAssertEqual(Set(refusals.keys), [
            "ultra_required", "credits_exhausted", "private_feed", "blocked", "unsupported_language",
            "no_guid", "not_in_feed", "too_large", "follow_limit", "feed_unreachable", "not_unlocked",
            "feedback_invalid", "comment_too_long", "ratings_closed", "stale_generation",
        ])
    }

    func test_theFeedKeysFixture_holdsTwentyThreeCasesAndSevenInvalidInputs() throws {
        let fixture = try UltraFixtures.object("ultra-feed-keys")
        XCTAssertEqual((fixture["cases"] as? [Any])?.count, 23)
        XCTAssertEqual((fixture["invalid"] as? [Any])?.count, 7)
    }
}
