// YourPodsTests/UltraModelsDecodeTests.swift
import XCTest
@testable import YourPods

/// The Ultra wire models, decoded from the vendored server fixtures
/// and from mutated bodies.
///
/// The decoders are lenient by construction: only the fields named "required" can fail an object; every
/// other field reads as nil when it is missing, null or the wrong type; a word the app does not know is
/// kept raw; a list drops a bad element and keeps the rest.
///
/// This file is also compiled into `YourPodsMacTests`, which runs inside the developer's real
/// Mac app. It must name no writer: see `MacHostedTestsReadOnlyGuardTests.writes`. It builds every body
/// from literals and the fixtures, and touches no defaults, store, Keychain or file.
final class UltraModelsDecodeTests: XCTestCase {

    // MARK: - Helpers

    /// Decodes with the plain decoder the client uses. A throw is recorded as a failure that names the
    /// type and the body, so a red run reads as an assertion and not as a bare "caught error".
    private func decode<T: Decodable>(_ type: T.Type, data: Data,
                                      file: StaticString = #filePath, line: UInt = #line) -> T? {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            XCTFail("decoding \(type) threw: \(error)", file: file, line: line)
            return nil
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, json: String,
                                      file: StaticString = #filePath, line: UInt = #line) -> T? {
        do {
            return try JSONDecoder().decode(type, from: Data(json.utf8))
        } catch {
            XCTFail("decoding \(type) from \(json) threw: \(error)", file: file, line: line)
            return nil
        }
    }

    private func decodeFixture<T: Decodable>(_ type: T.Type, _ name: String,
                                             file: StaticString = #filePath, line: UInt = #line) throws -> T {
        try XCTUnwrap(decode(type, data: try UltraFixtures.data(name), file: file, line: line),
                      "\(name) did not decode", file: file, line: line)
    }

    /// Whether `object` decodes as `type` (a throw is the answer "no", not a failure).
    private func decodes<T: Decodable>(_ type: T.Type, _ object: [String: Any]) throws -> Bool {
        let data = try JSONSerialization.data(withJSONObject: object)
        return (try? JSONDecoder().decode(type, from: data)) != nil
    }

    /// The control decodes; with each required key removed, and with it null, the object does not.
    private func assertRequired<T: Decodable>(_ type: T.Type, _ object: [String: Any], keys: [String],
                                              file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(try decodes(type, object), "control: the untouched \(type) object must decode",
                      file: file, line: line)
        for key in keys {
            var removed = object
            removed.removeValue(forKey: key)
            XCTAssertFalse(try decodes(type, removed), "\(type) must not decode without `\(key)`",
                           file: file, line: line)
            var nulled = object
            nulled[key] = NSNull()
            XCTAssertFalse(try decodes(type, nulled), "\(type) must not decode with `\(key)` null",
                           file: file, line: line)
        }
    }

    /// An episode state with every field nil unless named, in declaration order.
    private func makeState(
        guid: String = "g", state: UltraState = .ready, enclosureUrl: String? = nil, stage: String? = nil,
        delayed: Bool? = nil, estimatedCredits: Int? = nil, reason: String? = nil, generation: Int? = nil,
        language: String? = nil, measuredDurationSec: Int? = nil, contentLength: Int? = nil,
        summary: String? = nil, keyPoints: [String]? = nil, moments: [UltraMoment]? = nil,
        transcriptUrl: String? = nil, chaptersUrl: String? = nil, charged: Int? = nil, cacheHit: Bool? = nil
    ) -> UltraEpisodeState {
        UltraEpisodeState(
            guid: guid, enclosureUrl: enclosureUrl, state: state, stage: stage, delayed: delayed,
            estimatedCredits: estimatedCredits, reason: reason, generation: generation, language: language,
            measuredDurationSec: measuredDurationSec, contentLength: contentLength, summary: summary,
            keyPoints: keyPoints, moments: moments, transcriptUrl: transcriptUrl, chaptersUrl: chaptersUrl,
            charged: charged, cacheHit: cacheHit)
    }

    // MARK: - Episode state: the fixtures

    func test_theProcessingFixture_decodes() throws {
        let state = try decodeFixture(UltraEpisodeState.self, "ultra-episode-processing-response")

        XCTAssertEqual(state, makeState(
            guid: "ep-411", state: .processing, enclosureUrl: "https://cdn.example.com/411.mp3",
            stage: "transcribing", delayed: false))
    }

    func test_theReadyFixture_decodesEveryResultField_andReadsPlayedAsFalse() throws {
        let raw = try UltraFixtures.object("ultra-episode-ready-response")
        let rawMoments = try XCTUnwrap(raw["moments"] as? [[String: Any]])
        XCTAssertEqual(rawMoments.count, 3)
        XCTAssertTrue(rawMoments.allSatisfy { $0["played"] is Bool },
                      "the fixture must carry `played` on every moment, or this test proves nothing about reading it")
        XCTAssertTrue(rawMoments.allSatisfy { ($0["played"] as? Bool) == false },
                      "every moment of this fixture is unplayed, so the default-valued `played` below is what was on the wire")

        let state = try decodeFixture(UltraEpisodeState.self, "ultra-episode-ready-response")

        XCTAssertEqual(state, makeState(
            guid: "ep-412", state: .ready, enclosureUrl: "https://cdn.example.com/412.mp3",
            generation: 1, language: "en", measuredDurationSec: 3541, contentLength: 56012345,
            summary: "The lab's ignition shot produced more fusion energy than the lasers delivered to the fuel, but far less than the building drew. The episode separates the physics milestone from a working power plant.",
            keyPoints: [
                "Ignition means the fuel gave out more energy than the lasers put into it, not more than the facility used.",
                "The gap between the two is about a factor of a hundred.",
                "Magnet-based designs face a different problem: holding the plasma long enough.",
            ],
            moments: [
                UltraMoment(id: "ultra-moment:9f2c1e0a-5b7d-4c3e-8a1f-2d6b4e9c7a10", startSec: 754, endSec: 819,
                            title: "We lit the match, not the fire",
                            quote: "It means the fuel gave out more energy than the lasers put into it. Not more than the building used."),
                UltraMoment(id: "ultra-moment:1b6d3f7a-2c4e-4a9b-9d0c-5e8f1a2b3c4d", startSec: 1635, endSec: 1683,
                            title: "The magnet that changed the maths",
                            quote: "One superconducting tape made small reactors plausible."),
                UltraMoment(id: "ultra-moment:c7a1e9d2-8f3b-4d6a-b5c0-7e2f9a4d1b6c", startSec: 2462, endSec: 2542,
                            title: "Who pays for the first plant",
                            quote: "Nobody builds the first one for the return."),
            ],
            transcriptUrl: "https://cdn.yourpods.app/transcripts/9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08.json",
            chaptersUrl: "https://cdn.yourpods.app/chapters/2c26b46b68ffc68ff99b453c1d30413413422d706483bfa0f98a5e886266e7ae.json",
            charged: 65, cacheHit: false))
    }

    // MARK: - Episode state: words the app does not know

    func test_anUnknownStateStageOrReasonWord_neverThrows_andIsKeptRaw() {
        let rows: [(body: String, expected: UltraEpisodeState)] = [
            (#"{"guid":"g","state":"ready"}"#, makeState()),
            (#"{"guid":"g","state":"quarantined"}"#, makeState(state: .unknown("quarantined"))),
            (#"{"guid":"g","state":""}"#, makeState(state: .unknown(""))),
            (#"{"guid":"g","state":"READY"}"#, makeState(state: .unknown("READY"))),
            (#"{"guid":"g","state":"processing","stage":"rendering","delayed":true}"#,
             makeState(state: .processing, stage: "rendering", delayed: true)),
            (#"{"guid":"g","state":"failed","reason":"a_reason_from_a_newer_server"}"#,
             makeState(state: .failed, reason: "a_reason_from_a_newer_server")),
            (#"{"guid":"g","state":"unavailable","reason":""}"#, makeState(state: .unavailable, reason: "")),
        ]
        for row in rows {
            guard let state = decode(UltraEpisodeState.self, json: row.body) else { continue }
            XCTAssertEqual(state, row.expected, row.body)
        }
    }

    func test_UltraState_rawRoundTripsEveryWord() {
        let known: [(raw: String, state: UltraState)] = [
            ("ready", .ready), ("processing", .processing), ("available", .available),
            ("failed", .failed), ("unavailable", .unavailable),
        ]
        for row in known {
            XCTAssertEqual(UltraState(raw: row.raw), row.state, row.raw)
            XCTAssertEqual(row.state.raw, row.raw, row.raw)
        }
        for word in ["", "READY", "queued", "ready "] {
            XCTAssertEqual(UltraState(raw: word), .unknown(word), "\"\(word)\"")
            XCTAssertEqual(UltraState(raw: word).raw, word, "\"\(word)\"")
        }
    }

    // MARK: - Episode state: numbers and optionals

    func test_integerFields_acceptWholeAndFractionalNumbers_fractionsAreFloored() {
        let rows: [(body: String, expected: UltraEpisodeState)] = [
            (#"{"guid":"g","state":"ready","generation":2.0,"estimatedCredits":14.5,"measuredDurationSec":3541.9,"contentLength":56012345.0,"charged":65.99}"#,
             makeState(estimatedCredits: 14, generation: 2, measuredDurationSec: 3541, contentLength: 56012345, charged: 65)),
            (#"{"guid":"g","state":"ready","generation":1,"measuredDurationSec":3541,"contentLength":0,"charged":0}"#,
             makeState(generation: 1, measuredDurationSec: 3541, contentLength: 0, charged: 0)),
            // Beyond ±1e15 reads as absent instead of trapping in `Int(_:)`.
            (#"{"guid":"g","state":"ready","contentLength":1e300,"charged":-1e300}"#, makeState()),
        ]
        for row in rows {
            guard let state = decode(UltraEpisodeState.self, json: row.body) else { continue }
            XCTAssertEqual(state, row.expected, row.body)
        }
    }

    func test_aNullOrWrongTypedOptional_readsAsAbsent_andNeverThrows() {
        let bad: [(key: String, value: String)] = [
            ("enclosureUrl", "5"), ("stage", #"["x"]"#), ("delayed", #""yes""#), ("estimatedCredits", #""14""#),
            ("reason", "7"), ("generation", "true"), ("language", #"["en"]"#), ("measuredDurationSec", #""3541""#),
            ("contentLength", #""56012345""#), ("summary", "3"), ("keyPoints", #""one point""#), ("moments", "42"),
            ("transcriptUrl", "false"), ("chaptersUrl", "1.5"), ("charged", "[1]"), ("cacheHit", #""true""#),
            ("language", "null"), ("contentLength", "null"), ("enclosureUrl", "null"), ("moments", "null"),
        ]
        for row in bad {
            let body = #"{"guid":"g","state":"ready","\#(row.key)":\#(row.value)}"#
            guard let state = decode(UltraEpisodeState.self, json: body) else { continue }
            XCTAssertEqual(state, makeState(), body)
        }
    }

    func test_quote_emptyReadsAsNil_otherwiseVerbatim() {
        let rows: [(quote: String?, expected: String?)] = [
            (#""""#, nil), (nil, nil), ("null", nil), ("7", nil),
            (#""Nobody builds the first one for the return.""#, "Nobody builds the first one for the return."),
        ]
        for row in rows {
            let member = row.quote.map { #","quote":\#($0)"# } ?? ""
            let body = #"{"guid":"g","state":"ready","moments":[{"id":"ultra-moment:m","startSec":1,"endSec":2,"title":"t"\#(member)}]}"#
            guard let state = decode(UltraEpisodeState.self, json: body) else { continue }
            XCTAssertEqual(state.moments,
                           [UltraMoment(id: "ultra-moment:m", startSec: 1, endSec: 2, title: "t", quote: row.expected)],
                           body)
        }
    }

    // MARK: - Episode state: lists inside it

    func test_keyPoints_keepBlanksAsSent_andDropNonStrings() {
        let body = #"{"guid":"g","state":"ready","keyPoints":["a","","  ","b",5,null,{"x":1},["y"],"c"]}"#
        guard let state = decode(UltraEpisodeState.self, json: body) else { return }

        XCTAssertEqual(state.keyPoints, ["a", "", "  ", "b", "c"])
    }

    func test_moments_decodeLossily_andFractionalSecondsAreFloored() {
        let body = """
        {"guid":"g","state":"ready","moments":[
          {"id":"ultra-moment:1","startSec":10,"endSec":20,"title":"one","quote":"q1","played":true},
          {"id":"ultra-moment:2","startSec":"5","endSec":9,"title":"startSec is a string"},
          {"id":"ultra-moment:3","startSec":1,"endSec":2},
          {"startSec":1,"endSec":2,"title":"no id"},
          7, null, [],
          {"id":"ultra-moment:4","startSec":30.9,"endSec":40.2,"title":"four","quote":""}
        ]}
        """
        guard let state = decode(UltraEpisodeState.self, json: body) else { return }

        XCTAssertEqual(state.moments, [
            UltraMoment(id: "ultra-moment:1", startSec: 10, endSec: 20, title: "one", quote: "q1", played: true),
            UltraMoment(id: "ultra-moment:4", startSec: 30, endSec: 40, title: "four", quote: nil),
        ])
    }

    func test_aMomentsKeyThatLosesEveryElement_isEmptyNotNil_andANonArrayIsNil() {
        let rows: [(moments: String, expected: [UltraMoment]?)] = [
            ("[7,null]", []), ("[]", []), (#""none""#, nil), ("null", nil), ("{}", nil),
        ]
        for row in rows {
            let body = #"{"guid":"g","state":"ready","moments":\#(row.moments)}"#
            guard let state = decode(UltraEpisodeState.self, json: body) else { continue }
            XCTAssertEqual(state.moments, row.expected, body)
        }
    }

    // MARK: - Episode state: required fields

    func test_aMissingOrNullRequiredField_failsAnEpisodeStateAndAMoment() throws {
        let ready = try UltraFixtures.object("ultra-episode-ready-response")
        let moment = try XCTUnwrap((ready["moments"] as? [[String: Any]])?.first)

        try assertRequired(UltraEpisodeState.self, ready, keys: ["guid", "state"])
        try assertRequired(UltraMoment.self, moment, keys: ["id", "startSec", "endSec", "title"])
    }

    // MARK: - Helpers (time literals)

    /// Epoch seconds for a wire time; the literals in the tests were computed with python's
    /// `datetime(..., tzinfo=timezone.utc).timestamp()`, never with the app's own parser.
    private func date(_ epoch: TimeInterval) -> Date { Date(timeIntervalSince1970: epoch) }

    // MARK: - A podcast's episode list

    func test_theEpisodesFixture_decodesAllFiveStates_andSynthesisesTheFeedInfo() throws {
        XCTAssertNil(try UltraFixtures.object("ultra-episodes-response")["feed"],
                     "the fixture omits `feed`: absent means supported")

        let list = try decodeFixture(UltraFeedEpisodes.self, "ultra-episodes-response")

        XCTAssertTrue(list.following)
        XCTAssertEqual(list.episodes, [
            makeState(guid: "ep-412", state: .ready, enclosureUrl: "https://cdn.example.com/412.mp3"),
            makeState(guid: "ep-411", state: .processing, enclosureUrl: "https://cdn.example.com/411.mp3",
                      stage: "transcribing", delayed: false),
            makeState(guid: "ep-410", state: .available, enclosureUrl: "https://cdn.example.com/410.mp3",
                      estimatedCredits: 14),
            makeState(guid: "ep-409", state: .failed, enclosureUrl: "https://cdn.example.com/409.mp3",
                      reason: "enclosure_unavailable"),
            makeState(guid: "ep-300", state: .unavailable, enclosureUrl: "https://cdn.example.com/300.mp3",
                      reason: "too_large"),
        ])
        XCTAssertEqual(list.feed, UltraFeedInfo(supported: true, reason: nil))
    }

    func test_theFeedInfo_isSynthesisedWhenAbsentOrUndecodable_andReadWhenPresent() {
        let supported = UltraFeedInfo(supported: true, reason: nil)
        let rows: [(feed: String?, expected: UltraFeedInfo)] = [
            (nil, supported),
            ("null", supported),
            (#""unsupported""#, supported),
            ("[]", supported),
            ("{}", supported),
            (#"{"supported":false,"reason":"private_feed"}"#, UltraFeedInfo(supported: false, reason: "private_feed")),
            (#"{"supported":false,"reason":"blocked"}"#, UltraFeedInfo(supported: false, reason: "blocked")),
            (#"{"supported":false}"#, UltraFeedInfo(supported: false, reason: nil)),
            (#"{"supported":true,"reason":5}"#, supported),
        ]
        for row in rows {
            let member = row.feed.map { #","feed":\#($0)"# } ?? ""
            let body = #"{"following":false,"episodes":[]\#(member)}"#
            guard let list = decode(UltraFeedEpisodes.self, json: body) else { continue }
            XCTAssertEqual(list.feed, row.expected, body)
        }
    }

    func test_following_isFalseWhenAbsentOrWrongTyped_andEpisodesDefaultToEmpty() {
        let rows: [(body: String, following: Bool)] = [
            ("{}", false),
            (#"{"following":true}"#, true),
            (#"{"following":"yes","episodes":"none"}"#, false),
            (#"{"following":null,"episodes":null}"#, false),
            (#"{"following":true,"episodes":[]}"#, true),
        ]
        for row in rows {
            guard let list = decode(UltraFeedEpisodes.self, json: row.body) else { continue }
            XCTAssertEqual(list.following, row.following, row.body)
            XCTAssertEqual(list.episodes, [], row.body)
        }
    }

    func test_episodes_decodeLossily_oneBadElementNeverTakesTheList() {
        let body = """
        {"following":true,"episodes":[
          {"guid":"ep-1","state":"ready"},
          {"state":"ready"},
          {"guid":"ep-2"},
          {"guid":"ep-3","state":5},
          "ep-4", null, 7,
          {"guid":"ep-5","state":"available","estimatedCredits":14}
        ]}
        """
        guard let list = decode(UltraFeedEpisodes.self, json: body) else { return }

        XCTAssertEqual(list.episodes.map(\.guid), ["ep-1", "ep-5"])
        XCTAssertEqual(list.episodes.last?.estimatedCredits, 14)
        XCTAssertTrue(list.following)
    }

    // MARK: - The requests list

    private func makeRequest(
        id: String, guid: String, enclosureUrl: String?, title: String?, state: UltraState,
        stage: String? = nil, delayed: Bool? = nil, reason: String? = nil, source: String?,
        createdAt: Date?, settledAt: Date? = nil, charged: Int?, cacheHit: Bool?, podcastTitle: String? = "Deep Frontier"
    ) -> UltraRequest {
        UltraRequest(
            id: id, feedUrl: "https://feeds.example.com/show.xml", guid: guid, enclosureUrl: enclosureUrl,
            title: title, state: state, stage: stage, delayed: delayed, reason: reason, source: source,
            createdAt: createdAt, settledAt: settledAt, charged: charged, cacheHit: cacheHit, podcastTitle: podcastTitle)
    }

    func test_theRequestsFixture_decodesFourRequests_andTheTimestamp() throws {
        let answer = try decodeFixture(UltraRequestsAnswer.self, "ultra-requests-response")

        XCTAssertEqual(answer.timestamp, date(1790877900), "2026-10-01T18:05:00Z")
        XCTAssertNil(answer.retryAfterSec, "the client sets it from the header; the body never carries it")
        XCTAssertEqual(answer.requests, [
            makeRequest(id: "4f1d2c3b-0a9e-4b8d-9c7f-6e5d4c3b2a10", guid: "ep-411",
                        enclosureUrl: "https://cdn.example.com/411.mp3", title: "411: The Deep Ocean Census",
                        state: .processing, stage: "transcribing", delayed: false, source: "follow",
                        createdAt: date(1790877731), charged: 0, cacheHit: false),
            makeRequest(id: "8a7b6c5d-4e3f-4a2b-8c1d-0e9f8a7b6c5d", guid: "ep-412",
                        enclosureUrl: "https://cdn.example.com/412.mp3", title: "412: The Long Road to Fusion",
                        state: .ready, source: "tap", createdAt: date(1790876403), settledAt: date(1790876812),
                        charged: 65, cacheHit: false),
            makeRequest(id: "2b3c4d5e-6f7a-4b8c-9d0e-1f2a3b4c5d6e", guid: "ep-410",
                        enclosureUrl: "https://cdn.example.com/410.mp3", title: "410: What the Census Missed",
                        state: .ready, source: "tap", createdAt: date(1790875800), settledAt: date(1790875800),
                        charged: 14, cacheHit: true),
            makeRequest(id: "6e5d4c3b-2a19-4087-b6a5-94837261f0e1", guid: "ep-409",
                        enclosureUrl: "https://cdn.example.com/409.mp3", title: "409: Tritium",
                        state: .failed, reason: "enclosure_unavailable", source: "tap",
                        createdAt: date(1790871000), settledAt: date(1790873901), charged: 0, cacheHit: false),
        ])
    }

    func test_requestTimes_parseWithAndWithoutFractionalSeconds_andNothingElse() {
        // 2026-10-02T14:03:07Z is 1790949787.
        let rows: [(json: String, epoch: TimeInterval?)] = [
            (#""2026-10-02T14:03:07Z""#, 1790949787),
            (#""2026-10-02T14:03:07.512Z""#, 1790949787.512),
            (#""2026-10-02T14:03:07""#, nil),
            (#""yesterday""#, nil),
            (#""""#, nil),
            ("1790949787", nil),
            ("null", nil),
        ]
        for row in rows {
            let body = #"{"id":"r","feedUrl":"f","guid":"g","state":"ready","createdAt":\#(row.json)}"#
            guard let request = decode(UltraRequest.self, json: body) else { continue }
            if let epoch = row.epoch {
                XCTAssertEqual(request.createdAt?.timeIntervalSince1970 ?? .nan, epoch, accuracy: 0.001, row.json)
            } else {
                XCTAssertNil(request.createdAt, row.json)
            }
        }
    }

    func test_anUnknownRequestStateOrSourceWord_isKeptRaw() {
        let rows: [(body: String, state: UltraState, source: String?)] = [
            (#"{"id":"r","feedUrl":"f","guid":"g","state":"cancelled","source":"import"}"#, .unknown("cancelled"), "import"),
            (#"{"id":"r","feedUrl":"f","guid":"g","state":"ready","source":"tap"}"#, .ready, "tap"),
            (#"{"id":"r","feedUrl":"f","guid":"g","state":"ready","source":"follow"}"#, .ready, "follow"),
            (#"{"id":"r","feedUrl":"f","guid":"g","state":"ready"}"#, .ready, nil),
            (#"{"id":"r","feedUrl":"f","guid":"g","state":"ready","source":3}"#, .ready, nil),
        ]
        for row in rows {
            guard let request = decode(UltraRequest.self, json: row.body) else { continue }
            XCTAssertEqual(request.state, row.state, row.body)
            XCTAssertEqual(request.source, row.source, row.body)
        }
    }

    func test_requests_decodeLossily_oneBadElementNeverTakesTheList() {
        let body = """
        {"requests":[
          {"id":"r1","feedUrl":"https://f/1","guid":"g1","state":"ready"},
          {"feedUrl":"https://f/2","guid":"g2","state":"ready"},
          {"id":"r3","feedUrl":7,"guid":"g3","state":"ready"},
          {"id":"r4","feedUrl":"https://f/4","guid":"g4"},
          null, "r5", [],
          {"id":"r6","feedUrl":"https://f/6","guid":"g6","state":"failed","reason":"x"}
        ],"timestamp":"2026-10-01T18:05:00Z"}
        """
        guard let answer = decode(UltraRequestsAnswer.self, json: body) else { return }

        XCTAssertEqual(answer.requests.map(\.id), ["r1", "r6"])
        XCTAssertEqual(answer.timestamp, date(1790877900))
    }

    func test_requestsAndTheirTimestamp_defaultWhenAbsentOrWrongTyped_andARetryAfterInTheBodyIsIgnored() {
        let rows: [(body: String, timestamp: Date?)] = [
            ("{}", nil),
            (#"{"requests":"none","timestamp":5}"#, nil),
            (#"{"requests":null,"timestamp":null}"#, nil),
            (#"{"requests":[],"timestamp":"2026-10-01T18:05:00Z","retryAfterSec":99}"#, date(1790877900)),
        ]
        for row in rows {
            guard let answer = decode(UltraRequestsAnswer.self, json: row.body) else { continue }
            XCTAssertEqual(answer.requests, [], row.body)
            XCTAssertEqual(answer.timestamp, row.timestamp, row.body)
            XCTAssertNil(answer.retryAfterSec, row.body)
        }
    }

    func test_aMissingOrNullRequiredField_failsARequest() throws {
        let requests = try XCTUnwrap(try UltraFixtures.object("ultra-requests-response")["requests"] as? [[String: Any]])
        let first = try XCTUnwrap(requests.first)

        try assertRequired(UltraRequest.self, first, keys: ["id", "feedUrl", "guid", "state"])
    }

    // MARK: - Credits

    func test_theCreditsFixture_decodes() throws {
        let credits = try decodeFixture(UltraCredits.self, "ultra-credits-response")

        XCTAssertEqual(credits, UltraCredits(
            balance: 1934, allowance: 2000, periodStart: date(1790845200), refillAt: date(1793523600),
            creditsPerMinute: 1.1, cacheHitFraction: 0.2, minCharge: 0, defaultEstimateMin: 60,
            supportedLanguages: ["en"]))
    }

    func test_creditsOptionalFields_readAsAbsent_whenMissingOrWrongTyped() {
        let required = #""balance":12,"creditsPerMinute":1.1,"minCharge":0,"defaultEstimateMin":60"#
        let bare = UltraCredits(
            balance: 12, allowance: nil, periodStart: nil, refillAt: nil, creditsPerMinute: 1.1,
            cacheHitFraction: nil, minCharge: 0, defaultEstimateMin: 60, supportedLanguages: nil)
        let rows: [(body: String, expected: UltraCredits)] = [
            ("{\(required)}", bare),
            (#"{\#(required),"allowance":"lots","periodStart":5,"refillAt":"soon","cacheHitFraction":[],"supportedLanguages":"en"}"#, bare),
            (#"{\#(required),"allowance":null,"periodStart":null,"refillAt":null,"cacheHitFraction":null,"supportedLanguages":null}"#, bare),
            // A list of languages drops what is not a string.
            (#"{\#(required),"supportedLanguages":["en",5,null,"de"]}"#,
             UltraCredits(balance: 12, allowance: nil, periodStart: nil, refillAt: nil, creditsPerMinute: 1.1,
                          cacheHitFraction: nil, minCharge: 0, defaultEstimateMin: 60,
                          supportedLanguages: ["en", "de"])),
        ]
        for row in rows {
            guard let credits = decode(UltraCredits.self, json: row.body) else { continue }
            XCTAssertEqual(credits, row.expected, row.body)
        }
    }

    func test_creditsNumbers_acceptIntegerAndFractionalForms() {
        let body = #"{"balance":1933.5,"allowance":2000,"creditsPerMinute":2,"cacheHitFraction":0,"minCharge":1.9,"defaultEstimateMin":59.9}"#
        guard let credits = decode(UltraCredits.self, json: body) else { return }

        XCTAssertEqual(credits.balance, 1933.5)
        XCTAssertEqual(credits.allowance, 2000)
        XCTAssertEqual(credits.creditsPerMinute, 2)
        XCTAssertEqual(credits.cacheHitFraction, 0)
        XCTAssertEqual(credits.minCharge, 1, "an integer field floors a fraction")
        XCTAssertEqual(credits.defaultEstimateMin, 59)
    }

    /// `enhancedShares`: the switch-open fixture carries it; the switch-closed one does not, and absent is
    /// the feature being off.
    func test_theEnhancedCreditsFixture_carriesEnhancedShares_andTheClosedOneDoesNot() throws {
        let open = try decodeFixture(UltraCredits.self, "ultra-credits-enhanced-response")
        XCTAssertEqual(open.enhancedShares, UltraEnhancedShares(limit: 3, used: 1, resetsAt: date(1793523600)))
        XCTAssertEqual(open.enhancedShares?.left, 2)
        XCTAssertEqual(open.enhancedShares?.resetsAt, open.refillAt, "always the same instant as refillAt")
        XCTAssertEqual(open.balance, 1934, "the rest of the answer reads as before")

        XCTAssertNil(try decodeFixture(UltraCredits.self, "ultra-credits-response").enhancedShares, "the switch is closed")
    }

    /// Decoded defensively: anything that cannot be read as a count is no feature (nil), never a decode failure of the credits.
    func test_enhancedShares_readAsOff_whenAbsentNullOrUnreadable_table() {
        let required = #""balance":12,"creditsPerMinute":1.1,"minCharge":0,"defaultEstimateMin":60"#
        let rows: [(name: String, value: String?, expected: UltraEnhancedShares?)] = [
            ("absent", nil, nil),
            ("null", "null", nil),
            ("not an object", #""3""#, nil),
            ("an array", "[3,1]", nil),
            ("no limit", #"{"used":1,"resetsAt":"2026-11-01T09:00:00Z"}"#, nil),
            ("no used", #"{"limit":3,"resetsAt":"2026-11-01T09:00:00Z"}"#, nil),
            ("a limit of the wrong type", #"{"limit":"3","used":1}"#, nil),
            ("no resetsAt: the count alone", #"{"limit":3,"used":0}"#, UltraEnhancedShares(limit: 3, used: 0, resetsAt: nil)),
            ("an unreadable resetsAt", #"{"limit":3,"used":2,"resetsAt":"soon"}"#, UltraEnhancedShares(limit: 3, used: 2, resetsAt: nil)),
            ("an unknown extra key", #"{"limit":3,"used":1,"bonus":9}"#, UltraEnhancedShares(limit: 3, used: 1, resetsAt: nil)),
        ]
        for row in rows {
            let body = row.value.map { #"{\#(required),"enhancedShares":\#($0)}"# } ?? "{\(required)}"
            guard let credits = decode(UltraCredits.self, json: body) else { XCTFail("\(row.name): the credits must still decode"); continue }
            XCTAssertEqual(credits.enhancedShares, row.expected, row.name)
            XCTAssertEqual(credits.balance, 12, row.name)
        }
    }

    func test_aMissingOrNullRequiredField_failsCredits() throws {
        let credits = try UltraFixtures.object("ultra-credits-response")

        try assertRequired(UltraCredits.self, credits,
                           keys: ["balance", "creditsPerMinute", "minCharge", "defaultEstimateMin"])
    }

    // MARK: - Follows

    func test_theFollowsFixture_decodesTwoFollows_oneActiveAndOnePaused() throws {
        let answer = try decodeFixture(UltraFollowsAnswer.self, "ultra-follows-response")

        XCTAssertEqual(answer.follows, [
            UltraFollow(feedUrl: "https://feeds.example.com/show.xml", createdAt: date(1790876400), pausedSince: nil,
                        podcastTitle: "Deep Frontier"),
            UltraFollow(feedUrl: "https://feeds.example.com/other.xml", createdAt: date(1790583120),
                        pausedSince: date(1792476900), podcastTitle: "Small Hours"),
        ])
    }

    /// `podcastTitle` on requests and follows is read when present; absent, blank or not a string is none.
    func test_podcastTitle_isReadOnRequestsAndFollows_whenPresent() throws {
        let requests = try decodeFixture(UltraRequestsAnswer.self, "ultra-requests-response").requests
        XCTAssertEqual(requests.first?.podcastTitle, "Deep Frontier")
        let follows = try decodeFixture(UltraFollowsAnswer.self, "ultra-follows-response").follows
        XCTAssertEqual(follows.map(\.podcastTitle), ["Deep Frontier", "Small Hours"])
        for (field, want) in [("", nil), (#","podcastTitle":"""#, nil), (#","podcastTitle":"  ""#, nil), (#","podcastTitle":7"#, nil),
                              (#","podcastTitle":"Show""#, "Show")] as [(String, String?)] {
            let follow = try JSONDecoder().decode(UltraFollow.self, from: Data(#"{"feedUrl":"https://f.example.com/a.xml"\#(field)}"#.utf8))
            XCTAssertEqual(follow.podcastTitle, want, field)
            let request = try JSONDecoder().decode(UltraRequest.self, from: Data(
                #"{"id":"r","feedUrl":"https://f.example.com/a.xml","guid":"g","state":"ready"\#(field)}"#.utf8))
            XCTAssertEqual(request.podcastTitle, want, field)
        }
    }

    func test_follows_decodeLossily_andDefaultToEmpty() {
        let body = """
        {"follows":[
          {"feedUrl":"https://f/1","createdAt":"2026-10-01T17:40:00Z","pausedSince":null},
          {"createdAt":"2026-10-01T17:40:00Z"},
          {"feedUrl":5},
          null, "x",
          {"feedUrl":"https://f/2","createdAt":"never","pausedSince":7}
        ]}
        """
        if let answer = decode(UltraFollowsAnswer.self, json: body) {
            XCTAssertEqual(answer.follows, [
                UltraFollow(feedUrl: "https://f/1", createdAt: date(1790876400), pausedSince: nil),
                UltraFollow(feedUrl: "https://f/2", createdAt: nil, pausedSince: nil),
            ])
        }
        for absent in ["{}", #"{"follows":null}"#, #"{"follows":"none"}"#, #"{"follows":[]}"#] {
            XCTAssertEqual(decode(UltraFollowsAnswer.self, json: absent)?.follows, [], absent)
        }
    }

    func test_aMissingOrNullRequiredField_failsAFollow() throws {
        let follows = try XCTUnwrap(try UltraFixtures.object("ultra-follows-response")["follows"] as? [[String: Any]])
        let first = try XCTUnwrap(follows.first)

        try assertRequired(UltraFollow.self, first, keys: ["feedUrl"])
    }

    // MARK: - Showcase

    func test_theShowcaseList_decodesTheFixture_andReadsAMissingTitleAsEmpty() throws {
        let answer = try JSONDecoder().decode(UltraShowcaseAnswer.self, from: UltraFixtures.data("ultra-showcase-response"))
        XCTAssertEqual(answer.feeds, [UltraShowcaseFeed(feedUrl: "https://feeds.example.com/showcase.xml", title: "Showcase Show")])
        let rows: [(body: String, expected: [UltraShowcaseFeed])] = [
            ("{}", []),
            (#"{"feeds":null}"#, []),
            (#"{"feeds":[{"feedUrl":"https://a.example/f"}]}"#, [.init(feedUrl: "https://a.example/f", title: "")]),
            (#"{"feeds":[{"feedUrl":"https://a.example/f","title":null}]}"#, [.init(feedUrl: "https://a.example/f", title: "")]),
            (#"{"feeds":[{"feedUrl":"https://a.example/f","title":7,"extra":true}]}"#, [.init(feedUrl: "https://a.example/f", title: "")]),
            (#"{"feeds":[{"title":"No URL"},5,{"feedUrl":"https://b.example/f","title":"B"}]}"#, [.init(feedUrl: "https://b.example/f", title: "B")]),
        ]
        for row in rows { XCTAssertEqual(decode(UltraShowcaseAnswer.self, json: row.body)?.feeds, row.expected, row.body) }
    }

    func test_feedEpisodes_showcase_isFalseWhenAbsentOrWrongTyped_andTrueOnlyWhenTrue() {
        let rows: [(body: String, showcase: Bool)] = [("{}", false), (#"{"showcase":true}"#, true),
                                                      (#"{"showcase":"yes"}"#, false), (#"{"showcase":null}"#, false)]
        for row in rows { XCTAssertEqual(decode(UltraFeedEpisodes.self, json: row.body)?.showcase, row.showcase, row.body) }
    }

    // MARK: - Topics

    // The server's own fixture (vendored verbatim). It holds only valid data and no
    // `topicsOmitted` / `topicsRetrying` (they are absent when false), so the invalid-topic and
    // flag cases are the inline-JSON tests below, not this file.

    func test_topicsFixture_decodesTheTopicItsMomentsAndTheAbsentFlags() throws {
        let state = try JSONDecoder().decode(UltraEpisodeState.self, from: UltraFixtures.data("ultra-episode-topics-response"))
        XCTAssertEqual(state.topics?.map(\.id), ["ultra-topic:6d2f1b4e-0c3a-4f7e-9a1b-5e8c2d7f3a10"])
        XCTAssertEqual(state.topics?.first?.parts, [UltraPart(startSec: 110, endSec: 420), UltraPart(startSec: 1800, endSec: 2100)])
        XCTAssertEqual(state.topics?.first?.played, false)
        XCTAssertEqual(state.moments?.first?.topicId, "ultra-topic:6d2f1b4e-0c3a-4f7e-9a1b-5e8c2d7f3a10")
        XCTAssertEqual(state.moments?.first?.played, false)
        XCTAssertFalse(state.topicsOmitted, "an absent `topicsOmitted` is false")
        XCTAssertFalse(state.topicsRetrying, "an absent `topicsRetrying` is false")
    }

    func test_topicsFixture_keepsEveryTopicFieldVerbatim_andTheMomentsOutsideTopics() throws {
        let state = try decodeFixture(UltraEpisodeState.self, "ultra-episode-topics-response")
        let topic = try XCTUnwrap(state.topics?.first)

        XCTAssertEqual(topic.title, "Why the tests were green")
        XCTAssertEqual(topic.totalSec, 610)
        XCTAssertFalse(topic.played)
        XCTAssertEqual(topic.summary, "The suite skipped every integration test without a database and nobody noticed.")
        // Two moments name no topic: they decode with a nil `topicId`, as a moment did before topics.
        XCTAssertEqual(state.moments?.count, 3)
        XCTAssertEqual(state.moments?.map(\.topicId), ["ultra-topic:6d2f1b4e-0c3a-4f7e-9a1b-5e8c2d7f3a10", nil, nil])
        XCTAssertEqual(state.moments?.map(\.played), [false, false, false])
        XCTAssertEqual(state.moments?.map(\.startSec), [120, 1635, 2462])
    }

    func test_aMomentNamingADroppedTopic_stillDecodes_andItsTopicIdStaysVerbatim() throws {
        // The server fixture has no invalid topic, so this is inline: topic `bad` overlaps its own parts and is
        // dropped; the moment that names it keeps its `topicId` (the view draws no link for it), and so does the
        // moment that names the topic that stayed.
        let body = #"""
        {"guid":"g","state":"ready",
         "topics":[
           {"id":"ultra-topic:bad","title":"Overlap","parts":[{"startSec":2000,"endSec":2100},{"startSec":2050,"endSec":2200}]},
           {"id":"ultra-topic:ok","title":"Fine","parts":[{"startSec":110,"endSec":420}]}],
         "moments":[
           {"id":"ultra-moment:a","startSec":2020,"endSec":2070,"title":"in the bad one","topicId":"ultra-topic:bad"},
           {"id":"ultra-moment:b","startSec":120,"endSec":185,"title":"in the good one","topicId":"ultra-topic:ok"},
           {"id":"ultra-moment:c","startSec":900,"endSec":950,"title":"alone"}]}
        """#
        let state = try JSONDecoder().decode(UltraEpisodeState.self, from: Data(body.utf8))

        XCTAssertEqual(state.topics?.map(\.id), ["ultra-topic:ok"])
        XCTAssertEqual(state.moments?.map(\.id), ["ultra-moment:a", "ultra-moment:b", "ultra-moment:c"])
        XCTAssertEqual(state.moments?.map(\.topicId), ["ultra-topic:bad", "ultra-topic:ok", nil])
    }

    func test_flags_decodeOnlyAsTrueBooleans() throws {
        let cases: [(json: String, omitted: Bool, retrying: Bool)] = [
            (#"{"guid":"g","state":"ready"}"#, false, false),
            (#"{"guid":"g","state":"ready","topicsOmitted":true,"topicsRetrying":true}"#, true, true),
            (#"{"guid":"g","state":"ready","topicsOmitted":"yes","topicsRetrying":1}"#, false, false),
        ]
        for c in cases {
            let s = try JSONDecoder().decode(UltraEpisodeState.self, from: Data(c.json.utf8))
            XCTAssertEqual(s.topicsOmitted, c.omitted, c.json)
            XCTAssertEqual(s.topicsRetrying, c.retrying, c.json)
        }
    }

    func test_partsAreValid_followsTheHalfOpenRule() {
        let p = { (a: Int, b: Int) in UltraPart(startSec: a, endSec: b) }
        let cases: [([UltraPart], Bool)] = [
            ([], false), ([p(0, 10)], true), ([p(10, 10)], false), ([p(-1, 10)], false),
            ([p(0, 10), p(10, 20)], true),            // touching is allowed
            ([p(0, 10), p(9, 20)], false),            // a 1 s overlap is refused
            ([p(20, 30), p(0, 10)], false),           // out of order
            (Array(repeating: (), count: 7).enumerated().map { p($0.offset * 10, $0.offset * 10 + 5) }, false),
            (Array(repeating: (), count: 6).enumerated().map { p($0.offset * 10, $0.offset * 10 + 5) }, true),
        ]
        for (parts, expected) in cases { XCTAssertEqual(UltraTopic.partsAreValid(parts), expected, "\(parts)") }
    }

    func test_aTopicMissingARequiredField_isDropped_notTheEpisode() throws {
        let json = #"{"guid":"g","state":"ready","topics":[{"id":"ultra-topic:a","parts":[{"startSec":1,"endSec":2}]},{"id":"ultra-topic:b","title":"B","parts":[{"startSec":1,"endSec":2}]}]}"#
        let s = try JSONDecoder().decode(UltraEpisodeState.self, from: Data(json.utf8))
        XCTAssertEqual(s.topics?.map(\.id), ["ultra-topic:b"])
    }

    func test_aTopicWhosePartsBreakTheRules_isDropped_andItsValidSiblingStays() {
        let ok = #"{"id":"ultra-topic:ok","title":"ok","parts":[{"startSec":1,"endSec":2}]}"#
        let sevenParts = (0..<7).map { "{\"startSec\":\($0 * 10),\"endSec\":\($0 * 10 + 5)}" }.joined(separator: ",")
        let rows: [(name: String, parts: String)] = [
            ("parts absent", ""),
            ("parts null", #","parts":null"#),
            ("parts not an array", #","parts":"1-2""#),
            ("no parts", #","parts":[]"#),
            ("zero-length part", #","parts":[{"startSec":5,"endSec":5}]"#),
            ("backwards part", #","parts":[{"startSec":9,"endSec":5}]"#),
            ("negative start", #","parts":[{"startSec":-1,"endSec":5}]"#),
            ("overlap", #","parts":[{"startSec":0,"endSec":10},{"startSec":9,"endSec":20}]"#),
            ("out of order", #","parts":[{"startSec":20,"endSec":30},{"startSec":0,"endSec":10}]"#),
            ("seven parts", #","parts":[\#(sevenParts)]"#),
            ("a part with a string start", #","parts":[{"startSec":"0","endSec":10}]"#),
            // One unreadable part never shrinks a topic: the whole topic goes, not just that part.
            ("a valid part and an unreadable one", #","parts":[{"startSec":0,"endSec":10},{"startSec":"x","endSec":20}]"#),
            ("an unreadable part after two valid ones", #","parts":[{"startSec":0,"endSec":10},{"startSec":10,"endSec":20},{"startSec":30}]"#),
            ("a part that is not an object", #","parts":[{"startSec":0,"endSec":10},7]"#),
        ]
        for row in rows {
            let bad = #"{"id":"ultra-topic:bad","title":"bad"\#(row.parts)}"#
            let body = #"{"guid":"g","state":"ready","topics":[\#(bad),\#(ok)]}"#
            guard let state = decode(UltraEpisodeState.self, json: body) else { continue }
            XCTAssertEqual(state.topics?.map(\.id), ["ultra-topic:ok"], row.name)
        }
    }

    func test_topicOptionalFields_readLeniently() {
        let rows: [(fields: String, summary: String?, totalSec: Int?, played: Bool)] = [
            ("", nil, nil, false),
            (#","summary":"","totalSec":null,"played":null"#, nil, nil, false),
            (#","summary":7,"totalSec":"689","played":"yes""#, nil, nil, false),
            (#","summary":"  ","totalSec":689.9,"played":true"#, "  ", 689, true),
            (#","summary":"The gist.","totalSec":0,"played":false"#, "The gist.", 0, false),
        ]
        for row in rows {
            let body = #"{"guid":"g","state":"ready","topics":[{"id":"ultra-topic:t","title":"T","parts":[{"startSec":1,"endSec":2}]\#(row.fields)}]}"#
            guard let topic = decode(UltraEpisodeState.self, json: body)?.topics?.first else {
                XCTFail("the topic did not decode: \(body)")
                continue
            }
            XCTAssertEqual(topic.id, "ultra-topic:t", body)
            XCTAssertEqual(topic.title, "T", body)
            XCTAssertEqual(topic.summary, row.summary, body)
            XCTAssertEqual(topic.totalSec, row.totalSec, body)
            XCTAssertEqual(topic.played, row.played, body)
        }
    }

    func test_aTopicsKeyThatLosesEveryElement_isEmptyNotNil_andANonArrayIsNil() {
        let rows: [(topics: String, expected: [String]?)] = [
            ("[]", []), ("[7,null]", []),
            (#"[{"id":"ultra-topic:a","title":"A","parts":[]}]"#, []),
            (#""none""#, nil), ("null", nil), ("{}", nil),
        ]
        for row in rows {
            let body = #"{"guid":"g","state":"ready","topics":\#(row.topics)}"#
            guard let state = decode(UltraEpisodeState.self, json: body) else { continue }
            XCTAssertEqual(state.topics?.map(\.id), row.expected, body)
            XCTAssertEqual(state.topics == nil, row.expected == nil, body)
        }
        XCTAssertNil(decode(UltraEpisodeState.self, json: #"{"guid":"g","state":"ready"}"#)?.topics,
                     "an episode with no `topics` key has none")
    }

    func test_momentTopicIdAndPlayed_readLeniently_andTopicIdIsVerbatim() {
        let rows: [(fields: String, topicId: String?, played: Bool)] = [
            ("", nil, false),
            (#","topicId":null,"played":null"#, nil, false),
            (#","topicId":7,"played":"true""#, nil, false),
            (#","topicId":"ultra-topic:a","played":true"#, "ultra-topic:a", true),
            (#","topicId":"ultra-topic:a","played":false"#, "ultra-topic:a", false),
        ]
        for row in rows {
            let body = #"{"id":"ultra-moment:m","startSec":1,"endSec":2,"title":"t"\#(row.fields)}"#
            guard let moment = decode(UltraMoment.self, json: body) else { continue }
            XCTAssertEqual(moment.topicId, row.topicId, body)
            XCTAssertEqual(moment.played, row.played, body)
        }
    }

    func test_theNewTopicFieldsDefault_soTheMemberwiseInitializersKeepCompiling() {
        let moment = UltraMoment(id: "ultra-moment:m", startSec: 1, endSec: 2, title: "t", quote: nil)
        XCTAssertNil(moment.topicId)
        XCTAssertFalse(moment.played)
        let state = makeState()
        XCTAssertNil(state.topics)
        XCTAssertFalse(state.topicsOmitted)
        XCTAssertFalse(state.topicsRetrying)
        // The episode screen's fields default to absent too.
        XCTAssertNil(state.roster)
        XCTAssertNil(state.bottomLine)
        XCTAssertNil(state.keyPointDetails)
        XCTAssertNil(state.chapterNotes)
        XCTAssertNil(state.sponsors)
        let topic = UltraTopic(id: "ultra-topic:t", title: "t", summary: nil, parts: [UltraPart(startSec: 0, endSec: 1)],
                               totalSec: nil, played: false)
        XCTAssertNil(topic.why)
    }

    // MARK: - The episode screen's fields

    func test_theRedesignFixture_decodesEveryScreenField() throws {
        let state = try decodeFixture(UltraEpisodeState.self, "ultra-episode-redesign-response")

        XCTAssertEqual(state.roster?.map(\.name), ["Dana Reyes", "Prof. Ankit Rao", "Narrator"])
        XCTAssertEqual(state.roster?.map(\.role), [.host, .guest, .other])
        XCTAssertEqual(state.bottomLine?.hasPrefix("Ignition is a physics milestone"), true)

        let details = try XCTUnwrap(state.keyPointDetails)
        XCTAssertEqual(details.count, 3)
        XCTAssertEqual(details[0].momentId, "ultra-moment:9f2c1e0a-5b7d-4c3e-8a1f-2d6b4e9c7a10")
        XCTAssertNotNil(details[0].why)
        XCTAssertEqual(details[1].topicId, "ultra-topic:6d2f1b4e-0c3a-4f7e-9a1b-5e8c2d7f3a10")
        XCTAssertNotNil(details[1].why)
        XCTAssertNil(details[2].why)
        XCTAssertNil(details[2].momentId)
        XCTAssertNil(details[2].topicId)
        XCTAssertEqual(state.keyPoints, details.map(\.text), "the server keeps keyPoints equal to the details' texts, in order")

        XCTAssertNotNil(state.topics?[0].why)
        XCTAssertNil(state.topics?[1].why)

        let notes = try XCTUnwrap(state.chapterNotes)
        XCTAssertEqual(notes.map(\.chapterStartSec), [245, 245])
        XCTAssertEqual(notes.map(\.startSec), [262, 330])
        XCTAssertEqual(notes[0].speaker, "Prof. Ankit Rao")
        XCTAssertNotNil(notes[0].basis)
        XCTAssertNil(notes[1].speaker)
        XCTAssertNil(notes[1].basis)
    }

    /// The common case (every field is omitted when absent): the ready and topics fixtures carry none of the screen's fields.
    func test_theReadyAndTopicsFixtures_decodeNoScreenField_table() throws {
        for name in ["ultra-episode-ready-response", "ultra-episode-topics-response"] {
            let state = try decodeFixture(UltraEpisodeState.self, name)
            XCTAssertNil(state.roster, name)
            XCTAssertNil(state.bottomLine, name)
            XCTAssertNil(state.keyPointDetails, name)
            XCTAssertNil(state.chapterNotes, name)
            XCTAssertNil(state.sponsors, name)
            XCTAssertTrue((state.topics ?? []).allSatisfy { $0.why == nil }, name)
        }
    }

    /// Each row breaks the redesign fixture one way and names what the decoder must make of it: a bad roster person or note is
    /// dropped alone, a bad key-point detail takes the whole list (it must keep its by-position alignment with `keyPoints`), and a
    /// text that is empty or not a string is absent.
    func test_screenFields_wrongShapes_table() throws {
        let base = try UltraFixtures.object("ultra-episode-redesign-response")
        typealias Edit = (inout [String: Any]) -> Void
        func edit(_ key: String, _ change: @escaping (inout [[String: Any]]) -> Void) -> Edit {
            { object in
                var list = object[key] as? [[String: Any]] ?? []
                change(&list)
                object[key] = list
            }
        }
        let names: (UltraEpisodeState) -> String = { $0.roster.map { $0.map(\.name).joined(separator: "|") } ?? "nil" }
        let roles: (UltraEpisodeState) -> String = { $0.roster.map { $0.map { String(describing: $0.role) }.joined(separator: "|") } ?? "nil" }
        let details: (UltraEpisodeState) -> String = { $0.keyPointDetails.map { "\($0.count)" } ?? "nil" }
        let countAndFirstMomentId: (UltraEpisodeState) -> String = { state in
            state.keyPointDetails.map { "\($0.count)|\($0.first?.momentId ?? "nil")" } ?? "nil"
        }
        let noteStarts: (UltraEpisodeState) -> String = { $0.chapterNotes.map { $0.map { "\($0.startSec)" }.joined(separator: "|") } ?? "nil" }
        let bottomLine: (UltraEpisodeState) -> String = { $0.bottomLine ?? "nil" }
        let firstTopicWhy: (UltraEpisodeState) -> String = { $0.topics?.first?.why ?? "nil" }
        let rows: [(name: String, edit: Edit, read: (UltraEpisodeState) -> String, expected: String)] = [
            ("roster element with no name", edit("roster") { $0[1]["name"] = nil }, names, "Dana Reyes|Narrator"),
            ("roster name of \"\"", edit("roster") { $0[1]["name"] = "" }, names, "Dana Reyes|Narrator"),
            ("roster role of 7", edit("roster") { $0[0]["role"] = 7 }, roles, "other|guest|other"),
            ("a detail with no text", edit("keyPointDetails") { $0[1]["text"] = nil }, details, "nil"),
            ("a detail with text of \"\"", edit("keyPointDetails") { $0[1]["text"] = "" }, details, "nil"),
            ("keyPointDetails of {}", { $0["keyPointDetails"] = [String: Any]() }, details, "nil"),
            ("a detail with momentId of \"\" (that id is nil, the list kept)", edit("keyPointDetails") { $0[0]["momentId"] = "" },
             countAndFirstMomentId, "3|nil"),
            ("a note with no claim", edit("chapterNotes") { $0[0]["claim"] = nil }, noteStarts, "330"),
            ("a note whose chapterStartSec is \"245\"", edit("chapterNotes") { $0[0]["chapterStartSec"] = "245" }, noteStarts, "330"),
            ("bottomLine of \"\"", { $0["bottomLine"] = "" }, bottomLine, "nil"),
            ("bottomLine of 42", { $0["bottomLine"] = 42 }, bottomLine, "nil"),
            ("a topic why of \"\"", edit("topics") { $0[0]["why"] = "" }, firstTopicWhy, "nil"),
            ("a topic why of 7", edit("topics") { $0[0]["why"] = 7 }, firstTopicWhy, "nil"),
        ]
        for row in rows {
            var object = base
            row.edit(&object)
            let state = try JSONDecoder().decode(UltraEpisodeState.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertEqual(row.read(state), row.expected, row.name)
        }
    }

    // MARK: - Sponsors heard in the episode

    func test_sponsors_decodeInOrder() throws {
        var object = try UltraFixtures.object("ultra-episode-redesign-response")
        object["sponsors"] = [["name": "GiveDirectly"], ["name": "Fin"], ["name": "LMNT"]]
        let state = try JSONDecoder().decode(UltraEpisodeState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(state.sponsors?.map(\.name), ["GiveDirectly", "Fin", "LMNT"])
    }

    /// Absent, `null` and a non-array are no list (nil); `[]` is an empty list; a sponsor with no usable name is dropped alone, and a
    /// key the app does not know on a sponsor is ignored.
    func test_sponsors_wrongShapes_table() throws {
        let base = try UltraFixtures.object("ultra-episode-redesign-response")
        let rows: [(name: String, sponsors: Any?, expected: String)] = [
            ("absent", nil, "nil"),
            ("null", NSNull(), "nil"),
            ("a string", "Fin", "nil"),
            ("an empty list", [Any](), "[]"),
            ("bad names dropped alone",
             [["name": "Fin"], ["name": ""], ["name": 7], [String: Any](), ["name": "LMNT"]] as [[String: Any]], "Fin|LMNT"),
            ("an element with an extra key", [["name": "Fin", "url": "x"]] as [[String: Any]], "Fin"),
        ]
        for row in rows {
            var object = base
            object["sponsors"] = row.sponsors
            let state = try JSONDecoder().decode(UltraEpisodeState.self, from: JSONSerialization.data(withJSONObject: object))
            let actual = state.sponsors.map { $0.isEmpty ? "[]" : $0.map(\.name).joined(separator: "|") } ?? "nil"
            XCTAssertEqual(actual, row.expected, row.name)
        }
    }

    // MARK: - Ratings

    func test_theEpisodeFeedbackFixture_decodesRatingsOpen_andTheServedVotes() throws {
        let state = try decodeFixture(UltraEpisodeState.self, "ultra-episode-feedback-response")
        XCTAssertTrue(state.ratingsOpen)
        XCTAssertEqual(state.generation, 1)
        XCTAssertEqual(state.feedback, [
            UltraFeedbackVote(kind: .moments, rating: .down, comment: "The second moment's quote stops in the middle of a sentence.",
                              clientUpdatedAt: Date(timeIntervalSince1970: 1_793_902_800)),
            UltraFeedbackVote(kind: .summary, rating: .up, comment: nil, clientUpdatedAt: Date(timeIntervalSince1970: 1_793_902_860)),
        ])
        let ready = try decodeFixture(UltraEpisodeState.self, "ultra-episode-ready-response")
        XCTAssertFalse(ready.ratingsOpen, "absent is closed (present only while ratings are open)")
        XCTAssertNil(ready.feedback)
    }

    func test_theFeedbackAnswers_decodeAsTheVoteNowStored() throws {
        XCTAssertEqual(try decodeFixture(UltraFeedbackVote.self, "ultra-feedback-response"),
                       UltraFeedbackVote(kind: .moments, rating: .down, comment: "The quote was cut off in the middle of a sentence.",
                                         clientUpdatedAt: Date(timeIntervalSince1970: 1_793_902_800)))
        XCTAssertEqual(try decodeFixture(UltraFeedbackVote.self, "ultra-feedback-cleared-response"),
                       UltraFeedbackVote(kind: .summary, rating: nil, comment: nil, clientUpdatedAt: Date(timeIntervalSince1970: 1_793_902_860)),
                       "a DELETE that applied: no rating means no vote")
    }

    /// `ratingsOpen` is a literal `true` or nothing. A served vote that cannot be read is dropped, never the list or the answer.
    func test_ratingsOpen_isOnlyALiteralTrue_andAServedVoteThatCannotBeReadIsDropped_table() throws {
        let base = try UltraFixtures.object("ultra-episode-ready-response")
        func decode(_ extra: [String: Any]) throws -> UltraEpisodeState {
            try JSONDecoder().decode(UltraEpisodeState.self, from: JSONSerialization.data(withJSONObject: base.merging(extra) { $1 }))
        }
        let open: [(value: Any, expected: Bool)] = [(true, true), (false, false), ("true", false), (1, false), (NSNull(), false)]
        for row in open { XCTAssertEqual(try decode(["ratingsOpen": row.value]).ratingsOpen, row.expected, "\(row.value)") }
        let vote: [String: Any] = ["target": ["kind": "topics"], "rating": "up", "clientUpdatedAt": "2026-11-05T18:20:00.512Z"]
        let served = try decode(["ratingsOpen": true, "feedback": [
            vote,
            ["target": ["kind": "intro"], "rating": "up", "clientUpdatedAt": "2026-11-05T18:20:00Z"],      // a kind this build does not know
            ["target": ["kind": "summary"], "rating": "meh", "clientUpdatedAt": "2026-11-05T18:20:00Z"],   // a rating that is not up or down
            ["target": ["kind": "moments"], "rating": "down"],                                            // no stamp
            ["target": ["kind": "chapters"], "rating": "down", "comment": "", "clientUpdatedAt": "2026-11-05T18:20:00Z"],
        ]])
        XCTAssertEqual(served.feedback, [
            UltraFeedbackVote(kind: .topics, rating: .up, comment: nil, clientUpdatedAt: Date(timeIntervalSince1970: 1_793_902_800.512)),
            UltraFeedbackVote(kind: .chapters, rating: .down, comment: nil, clientUpdatedAt: Date(timeIntervalSince1970: 1_793_902_800)),
        ], "a fractional stamp is read, an empty comment is none, and each unreadable entry is dropped alone")
    }

    // MARK: - Plain value types

    func test_theAttemptAndRefusalTypes_haveTheirDefaultsAndCompareByValue() {
        XCTAssertEqual(UltraAttempt(), UltraAttempt(submitting: false, refusal: nil, answer: nil))
        XCTAssertEqual(UltraRefusal(status: 422, reason: "private_feed"), UltraRefusal(status: 422, reason: "private_feed"))
        XCTAssertNotEqual(UltraRefusal(status: 422, reason: "private_feed"), UltraRefusal(status: 502, reason: "private_feed"))
        XCTAssertEqual(UltraAttemptRefusal.allowance(UltraCreditsRefusal(balance: 12, needed: 66, refillAt: nil)),
                       .allowance(UltraCreditsRefusal(balance: 12, needed: 66, refillAt: nil)))
        XCTAssertNotEqual(UltraAttemptRefusal.reason("private_feed"), .reason(nil))
        let answer = UltraEpisodeAnswer(state: makeState(), retryAfterSec: 15)
        XCTAssertEqual(answer.retryAfterSec, 15)
        XCTAssertEqual(answer.state, makeState())
    }

    /// A compile-time pin: if a stored property of any DTO stops being `Sendable`, this stops building.
    func test_everyDTO_isSendable() {
        func requireSendable<T: Sendable>(_ type: T.Type) {}
        requireSendable(UltraState.self)
        requireSendable(UltraMoment.self)
        requireSendable(UltraPart.self)
        requireSendable(UltraTopic.self)
        requireSendable(UltraPerson.self)
        requireSendable(UltraKeyPointDetail.self)
        requireSendable(UltraChapterNote.self)
        requireSendable(UltraEpisodeState.self)
        requireSendable(UltraEpisodeAnswer.self)
        requireSendable(UltraFeedInfo.self)
        requireSendable(UltraFeedEpisodes.self)
        requireSendable(UltraRequest.self)
        requireSendable(UltraRequestsAnswer.self)
        requireSendable(UltraCredits.self)
        requireSendable(UltraFollow.self)
        requireSendable(UltraFollowsAnswer.self)
        requireSendable(UltraShowcaseFeed.self)
        requireSendable(UltraShowcaseAnswer.self)
        requireSendable(UltraRefusal.self)
        requireSendable(UltraAttemptRefusal.self)
        requireSendable(UltraAttempt.self)
    }
}
