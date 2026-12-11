import XCTest
@testable import YourPods

// MARK: - Episode Action Tests

/// Tests EpisodeAction JSON parsing and encoding.
final class EpisodeActionTests: XCTestCase {
    
    func test_from_validJSON_parsesAllFields() {
        let json: [String: Any] = [
            "podcast": "https://example.com/feed",
            "episode": "https://example.com/ep1.mp3",
            "guid": "ep-1",
            "action": "play",
            "timestamp": 1700000000,
            "position": 300,
            "started": 0,
            "total": 3600,
            "device": "swift-client"
        ]
        
        let action = EpisodeAction.from(json: json)
        XCTAssertNotNil(action)
        XCTAssertEqual(action?.podcast, "https://example.com/feed")
        XCTAssertEqual(action?.guid, "ep-1")
        XCTAssertEqual(action?.position, 300)
        XCTAssertEqual(action?.total, 3600)
    }
    
    func test_from_missingRequiredFields_returnsNil() {
        let json: [String: Any] = [
            "podcast": "https://example.com/feed",
            // Missing "episode" and "action"
        ]
        
        XCTAssertNil(EpisodeAction.from(json: json),
                     "Should return nil when required fields are missing")
    }
    
    func test_from_isoTimestamp_parsesCorrectly() {
        let json: [String: Any] = [
            "podcast": "https://example.com/feed",
            "episode": "https://example.com/ep1.mp3",
            "action": "play",
            "timestamp": "2023-11-14T22:13:20Z"
        ]
        
        let action = EpisodeAction.from(json: json)
        XCTAssertNotNil(action)
        // ISO 8601 timestamp "2023-11-14T22:13:20Z" = 1700000000
        XCTAssertEqual(action?.timestamp, 1700000000)
    }
    
    // MARK: - Real Server Timestamp Formats

    /// Real gPodder backends return timezone-less timestamps (Nextcloud gpoddersync
    /// emits PHP `format("Y-m-d\TH:i:s")`; the gpodder.net docs use `2009-12-12T09:00:00`).
    /// A default `ISO8601DateFormatter` *requires* a timezone designator, so those
    /// strings used to fall through to wall-clock `Date()` — making every stale
    /// history row masquerade as "now" and overwrite newer local state.
    func test_from_parsesRealServerTimestampFormats() {
        // Fractional seconds truncate (`Int(timeIntervalSince1970)`), they do not round.
        let cases: [(String, Int)] = [
            ("2021-08-22T22:33:00", 1_629_671_580),          // Nextcloud gpoddersync (no TZ ⇒ UTC)
            ("2009-12-12T09:00:00", 1_260_608_400),          // gpodder.net documented format
            // Pins that an explicit offset parses at all, and is honoured rather than
            // dropped. It does NOT guard the chain's ordering — see
            // test_timestampFormatters_eachAcceptsOnlyItsOwnShape for that.
            ("2009-12-12T09:00:00+01:00", 1_260_604_800),
            ("2023-11-14T22:13:20Z", 1_700_000_000),         // existing Z-suffixed case
            ("2023-11-14T22:13:20.500Z", 1_700_000_000),     // fractional seconds truncate
        ]
        for (wire, expected) in cases {
            let action = EpisodeAction.from(
                json: ["podcast": "p", "episode": "e", "action": "play", "timestamp": wire]
            )
            XCTAssertEqual(action?.timestamp, expected, "failed for \(wire)")
        }
    }

    // MARK: - Formatter Contract

    /// What actually makes the parse chain safe is that each formatter accepts
    /// **only its own shape** — not the order they're tried in. Asserting that
    /// end-to-end through `parseTimestamp` cannot work: every ordering of the
    /// current formatters produces identical results for every real input, so an
    /// end-to-end row would pass no matter how the chain were rearranged.
    ///
    /// These assertions pin the contract on the formatters directly. The
    /// load-bearing one is `isoNoTZ` rejecting offset-bearing input: `DateFormatter`
    /// is strict on the Foundation we test against and returns nil rather than
    /// prefix-matching away a `+01:00`. If a future Foundation reintroduces lenient
    /// prefix matching, this fails loudly here instead of silently drifting
    /// timestamps by an hour in production.
    func test_timestampFormatters_eachAcceptsOnlyItsOwnShape() {
        // (input, expectedEpoch) — nil expectation means "must refuse to parse".
        let noTZCases: [(String, Int?)] = [
            ("2009-12-12T09:00:00", 1_260_608_400),   // its own shape
            ("2009-12-12T09:00:00+01:00", nil),       // must NOT swallow the offset
            ("2009-12-12T09:00:00-0800", nil),
            ("2009-12-12T09:00:00Z", nil),
            ("2009-12-12T09:00:00.500Z", nil),
        ]
        assertFormatterShape(
            noTZCases, name: "isoNoTZ",
            parse: { EpisodeAction.isoNoTZ.date(from: $0) }
        )

        let withTZCases: [(String, Int?)] = [
            ("2023-11-14T22:13:20Z", 1_700_000_000),      // its own shape
            ("2009-12-12T09:00:00+01:00", 1_260_604_800), // offsets are honoured, not dropped
            ("2009-12-12T09:00:00", nil),                 // no TZ designator
            ("2023-11-14T22:13:20.500Z", nil),            // fractional needs the other formatter
        ]
        assertFormatterShape(
            withTZCases, name: "isoWithTZ",
            parse: { EpisodeAction.isoWithTZ.date(from: $0) }
        )

        let fractionalCases: [(String, Int?)] = [
            ("2023-11-14T22:13:20.500Z", 1_700_000_000),  // its own shape
            ("2023-11-14T22:13:20Z", nil),                // no fractional part
            ("2009-12-12T09:00:00", nil),
        ]
        assertFormatterShape(
            fractionalCases, name: "isoWithTZFractional",
            parse: { EpisodeAction.isoWithTZFractional.date(from: $0) }
        )
    }

    private func assertFormatterShape(
        _ cases: [(String, Int?)],
        name: String,
        parse: (String) -> Date?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for (input, expected) in cases {
            let parsed = parse(input).map { Int($0.timeIntervalSince1970) }
            XCTAssertEqual(
                parsed, expected,
                "\(name) mis-parsed '\(input)' — expected "
                    + (expected.map(String.init) ?? "nil (must refuse)")
                    + ", got " + (parsed.map(String.init) ?? "nil"),
                file: file, line: line
            )
        }
    }

    /// EDGE: an unparseable timestamp must sort OLDEST so it can never outrank
    /// local state in the staleness guard, nor drag the since-cursor forward.
    func test_from_garbledTimestamp_neverOutranksLocalState() {
        let action = EpisodeAction.from(
            json: ["podcast": "p", "episode": "e", "action": "play", "timestamp": "not-a-date"]
        )
        XCTAssertEqual(action?.timestamp, 0,
                       "unparseable timestamps must sort OLDEST, never default to now")
    }

    func test_toUploadJSON_includesRequiredFields() {
        let action = EpisodeAction(
            podcast: "https://example.com/feed",
            episode: "https://example.com/ep1.mp3",
            guid: "ep-1",
            action: "play",
            timestamp: 1700000000,
            position: 300,
            started: 0,
            total: 3600,
            device: "swift-client"
        )
        
        let json = action.toUploadJSON()
        XCTAssertEqual(json["podcast"] as? String, "https://example.com/feed")
        XCTAssertEqual(json["action"] as? String, "play")
        XCTAssertEqual(json["position"] as? Int, 300)
        XCTAssertEqual(json["guid"] as? String, "ep-1")
        // timestamp should be ISO formatted string
        XCTAssertNotNil(json["timestamp"] as? String)
    }
    
    func test_toUploadJSON_omitsNilOptionals() {
        let action = EpisodeAction(
            podcast: "https://example.com/feed",
            episode: "https://example.com/ep1.mp3",
            guid: nil,
            action: "play",
            timestamp: 1700000000,
            position: nil,
            started: nil,
            total: nil,
            device: nil
        )
        
        let json = action.toUploadJSON()
        XCTAssertNil(json["guid"], "Nil guid should not be in upload JSON")
        XCTAssertNil(json["position"], "Nil position should not be in upload JSON")
        XCTAssertNil(json["device"], "Nil device should not be in upload JSON")
    }
    
    func test_codable_roundTrip() {
        let original = EpisodeAction(
            podcast: "https://example.com/feed",
            episode: "https://example.com/ep1.mp3",
            guid: "ep-1",
            action: "play",
            timestamp: 1700000000,
            position: 300,
            started: 0,
            total: 3600,
            device: "swift-client"
        )
        
        let data = try! JSONEncoder().encode(original)
        let decoded = try! JSONDecoder().decode(EpisodeAction.self, from: data)
        
        XCTAssertEqual(decoded.podcast, original.podcast)
        XCTAssertEqual(decoded.guid, original.guid)
        XCTAssertEqual(decoded.position, original.position)
        XCTAssertEqual(decoded.timestamp, original.timestamp)
    }
}
