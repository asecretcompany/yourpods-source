/// Wire format for the playback CAS exchange (iOS side).
///
/// `PlaybackReconcilerTests` covers the *decision*; this covers the *bytes*. Both halves
/// are needed and neither substitutes for the other: a correct ladder fed a `version` the
/// decoder dropped resolves confidently and wrongly.
///
/// Every test drives the real `YourPodsProClient.syncPlayback(...)` through `any SyncClient`
/// rather than encoding a DTO in isolation. Two shipped regressions say a test that builds
/// its own `JSONEncoder` proves nothing about the call path: the shared encoder carries
/// `.convertToSnakeCase` (silent 400s on camelCase endpoints), and a signature that stops
/// witnessing a `SyncClient` requirement dispatches to the no-op default with no error.
import XCTest
@testable import YourPods

@MainActor
final class PlaybackCASWireTests: XCTestCase {

    // MARK: - Mock URLProtocol

    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestBodies: [Data] = []
        /// Body the stub answers with. Defaults to the versioned (CAS) shape.
        nonisolated(unsafe) static var responseBody = Data(#"{"message":"synced","count":0,"accepted":[],"conflicts":[]}"#.utf8)

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let stream = request.httpBodyStream {
                stream.open()
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read > 0 { data.append(buffer, count: read) }
                }
                stream.close()
                Self.requestBodies.append(data)
            } else if let body = request.httpBody {
                Self.requestBodies.append(body)
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var session: URLSession!
    private var client: YourPodsProClient!

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.requestBodies = []
        MockURLProtocol.responseBody = Data(#"{"message":"synced","count":0,"accepted":[],"conflicts":[]}"#.utf8)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        session = URLSession(configuration: config)
        client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: session
        )
    }

    override func tearDown() async throws {
        MockURLProtocol.requestBodies = []
        session = nil
        client = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    @discardableResult
    private func push(
        baseVersion: Int64?,
        positionSec: Double? = 100,
        completed: Bool? = nil,
        clientUpdatedAt: Date? = nil,
        episodeUrl: String = "https://example.com/ep1.mp3"
    ) async throws -> ProPlaybackSyncResponse? {
        let syncClient: any SyncClient = client
        return try await syncClient.syncPlayback(
            podcastUrl: "https://feeds.example.com/podcast",
            episodeUrl: episodeUrl,
            episodeGuid: "guid-1",
            positionSec: positionSec,
            durationSec: 3600,
            nowPlaying: nil,
            completed: completed,
            deviceId: "device-a",
            clientUpdatedAt: clientUpdatedAt,
            baseVersion: baseVersion,
            metadata: nil
        )
    }

    private func sentBody() throws -> [String: Any] {
        // A request that never happened is a failure, not a skip: a signature that stopped witnessing the requirement
        // dispatches to the no-op default and sends nothing.
        let data = try XCTUnwrap(MockURLProtocol.requestBodies.first, "no request body captured: the client never reached the network (a signature that stopped witnessing SyncClient.syncPlayback?)")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], "the body is not a JSON object")
    }

    /// The server reads `baseVersion` or `base_version` from a generic map,
    /// so either spelling is accepted. The shared encoder
    /// emits snake_case; assert on whichever is present rather than pinning a spelling
    /// the server does not care about.
    private func baseVersionOnWire(_ body: [String: Any]) -> Any? {
        body["baseVersion"] ?? body["base_version"]
    }

    // MARK: - An absent position and stamp are absent keys

    /// A device that cannot say when it observed a playhead sends none, and no stamp: a
    /// versioned clear asserts only the flags. `null` is not absence — the server's CAS arm
    /// keeps the stored position only when the key is missing.
    func test_positionAndStamp_absent_areOmittedEntirely_notNull() async throws {
        try await push(baseVersion: 7, positionSec: nil, completed: false, clientUpdatedAt: nil)

        let body = try sentBody()
        for key in ["positionSec", "position_sec", "position", "clientUpdatedAt", "client_updated_at"] {
            XCTAssertNil(body[key], "\(key) must be absent, not null: \(body)")
        }
        XCTAssertNotNil(baseVersionOnWire(body), "still a versioned write")
    }

    // MARK: - The server's own request fixtures, through the real client

    /// Pushes the `canonical` body of vendored request fixture `name` (`YourPodsTests/Fixtures`, vendored
    /// from the server, MANIFEST-pinned) through the real `YourPodsProClient.syncPlayback`, held as
    /// `any SyncClient`, and returns the fixture's `legacySnake`: the body the shared snake_case encoder is meant to put on
    /// the wire for those arguments (the server reads either casing the same). A key the fixture
    /// does not have is an argument left nil: the encoder omits a nil, never writes `null`.
    private func pushFixture(_ name: String) async throws -> [String: Any] {
        let fixture = try ServerFixtures.object(name)
        let canonical = try XCTUnwrap(fixture["canonical"] as? [String: Any], "\(name).json has no canonical body")
        let legacySnake = try XCTUnwrap(fixture["legacySnake"] as? [String: Any], "\(name).json has no legacySnake body")
        func string(_ key: String) throws -> String {
            try XCTUnwrap(canonical[key] as? String, "\(name).json canonical has no string \(key)")
        }
        let stamp = try (canonical["clientUpdatedAt"] as? String).map { text in
            try XCTUnwrap(ISO8601DateFormatter().date(from: text), "\(name).json clientUpdatedAt is not an RFC 3339 instant: \(text)")
        }
        let syncClient: any SyncClient = client
        try await syncClient.syncPlayback(
            podcastUrl: try string("podcastUrl"),
            episodeUrl: try string("episodeUrl"),
            episodeGuid: try string("episodeGuid"),
            positionSec: (canonical["positionSec"] as? NSNumber)?.doubleValue,
            durationSec: (canonical["durationSec"] as? NSNumber)?.doubleValue,
            nowPlaying: canonical["nowPlaying"] as? Bool,
            completed: canonical["completed"] as? Bool,
            deviceId: canonical["deviceId"] as? String,
            clientUpdatedAt: stamp,
            baseVersion: (canonical["baseVersion"] as? NSNumber)?.int64Value,
            metadata: nil
        )
        return legacySnake
    }

    /// The server's own example of this body: `legacySnake` from the server's
    /// `playback-sync-request-position-absent.json`, vendored byte for byte. iOS sends this
    /// endpoint snake_case through the shared encoder; the server's own test proves it reads this
    /// body the same as `canonical` — it clears `nowPlaying` and keeps the stored position.
    func test_versionedClearWithoutAPosition_matchesTheServersFixture() async throws {
        let legacySnake = try await pushFixture("playback-sync-request-position-absent")

        ServerFixtures.assertMatchesCanonical(try sentBody(), legacySnake)
        // A push without metadata leaves the three keys out; it never sends them as `null`.
        let body = try sentBody()
        for key in ["title", "podcast_title", "art_url"] {
            XCTAssertFalse(body.keys.contains(key), "\(key) must be absent, not null: \(body)")
        }
    }

    /// A stop on an episode nothing this launch observed carries the tap time and no position.
    /// Without a stamp the server's event-time comparison is skipped and the stop lands verbatim, over a newer claim another
    /// device made; with one, a strictly older stop is kept out. An absent position keeps the stored one.
    /// The position-absent fixture above has neither key, so it does not pin this body.
    ///
    /// The real client's body is compared with `legacySnake` of the server's
    /// `playback-sync-request-stamped-stop.json`: podcast_url, episode_url, episode_guid, now_playing:false, client_updated_at and base_version, and no position_sec,
    /// no completed, no duration_sec and no device_id. The stamp is compared as an instant: the client writes fractional
    /// seconds (`...:00.000Z`) and the fixture has none. The server tests its
    /// own half; what the app's funnel hands this call is
    /// `NowPlayingObservationTests.test_Scenario_theQ7StopAndTheQ4Claim_recordTheServersFixtureShape_table`, and the two
    /// together prove the wire body.
    func test_flagsOnlyStop_matchesTheServersStampedStopFixture() async throws {
        let legacySnake = try await pushFixture("playback-sync-request-stamped-stop")

        ServerFixtures.assertMatchesCanonical(try sentBody(), legacySnake, instantKeys: ["client_updated_at"])
    }

    /// A claim made before any audio was heard (a cold start, a queue row's load at its saved
    /// place) says which episode is playing, stamped at the act, and names no position. An absent position keeps the stored
    /// one while the stamp still advances the row's event time, as the server's own test pins.
    ///
    /// The real client's body is compared with `legacySnake` of the server's
    /// `playback-sync-request-positionless-claim.json`: the stamped stop's keys with now_playing:true, and no position_sec and no completed. The stamp is
    /// compared as an instant, as above. The funnel half is in `NowPlayingObservationTests`, as for the stop.
    func test_positionlessClaim_matchesTheServersPositionlessClaimFixture() async throws {
        let legacySnake = try await pushFixture("playback-sync-request-positionless-claim")

        ServerFixtures.assertMatchesCanonical(try sentBody(), legacySnake, instantKeys: ["client_updated_at"])
    }

    // MARK: - An absent completed is an absent key

    /// The player omits `completed` from a stop that claims a finish (`PlayerManager.wireCompleted`), so the real client must put
    /// no `completed` key on the wire. The server treats a missing key as absent and keeps the stored flag.
    /// This pins the encoder (`encodeIfPresent`): the client already omits a nil.
    func test_completed_absent_isOmittedEntirely_notNull() async throws {
        try await push(baseVersion: 7, completed: nil)

        let body = try sentBody()
        XCTAssertNil(body["completed"], "completed must be absent, not null: \(body)")
        XCTAssertFalse(body.keys.contains("completed"), "completed must be absent, not null: \(body)")
        XCTAssertNotNil(baseVersionOnWire(body), "still a versioned write")
    }

    // MARK: - baseVersion is tri-state on the wire

    /// `nil` ⇒ the key is **absent**, not `null` and not `0`. Absent is the legacy
    /// last-write-wins path (gPodder bridge, builds ≤75); `0` is a positive claim that no
    /// row exists. Collapsing them turns every legacy push into a fresh-install claim, so
    /// the distinction has to survive encoding — Go reads it as `*int64` for this reason.
    func test_baseVersion_nil_isOmittedEntirely_notNullAndNotZero() async throws {
        try await push(baseVersion: nil)
        let body = try sentBody()
        XCTAssertNil(
            baseVersionOnWire(body),
            "a nil baseVersion must not appear on the wire at all — the server distinguishes absent from 0"
        )
    }

    /// The `0` sentinel must survive as the number `0`. Encoded as absent, a fresh
    /// install silently rejoins the legacy path and its first push clobbers the server.
    func test_baseVersion_zeroSentinel_isEncodedAsZero_notDropped() async throws {
        try await push(baseVersion: 0)
        let body = try sentBody()
        guard let value = baseVersionOnWire(body) else {
            return XCTFail("baseVersion 0 must be present on the wire, not dropped as a falsy value")
        }
        XCTAssertEqual((value as? NSNumber)?.int64Value, 0)
    }

    func test_baseVersion_knownVersion_isEncodedAsANumber() async throws {
        try await push(baseVersion: 41)
        let body = try sentBody()
        XCTAssertEqual((baseVersionOnWire(body) as? NSNumber)?.int64Value, 41)
    }

    // MARK: - clientUpdatedAt must be an RFC3339 string (false-completion Cause B)

    /// The server parses `clientUpdatedAt` as RFC3339 **text**. The shared encoder has no
    /// `dateEncodingStrategy`, so a `Date` goes out as a bare number, the server stores
    /// nil, and every iOS push then looks gPodder-origin — which makes it eligible for the
    /// `ClientUpdatedAt == nil`-gated `position >= duration` auto-complete. That is the
    /// paused-mid-episode-marked-played bug, and it is a wire-format bug, not a logic one.
    func test_clientUpdatedAt_isEncodedAsAnRFC3339String_notANumber() async throws {
        try await push(baseVersion: 7, clientUpdatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let body = try sentBody()
        let value = body["clientUpdatedAt"] ?? body["client_updated_at"]
        guard let text = value as? String else {
            return XCTFail("clientUpdatedAt must be a string — got \(String(describing: value)); a number is dropped to nil server-side and re-opens the false-completion path")
        }
        XCTAssertTrue(
            text.hasPrefix("2023-11-14T22:13:20"),
            "expected an RFC3339 instant, got \(text)"
        )
        XCTAssertNotNil(
            ISO8601DateFormatter().date(from: text)
                ?? { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }().date(from: text),
            "the server calls time.Parse(time.RFC3339, …) — an unparseable string is dropped exactly like a number"
        )
    }

    // MARK: - Response decode

    /// The push has to come back as data. Both call sites discard the response today
    /// (`performPOST` is `@discardableResult`), so `accepted[]`/`conflicts[]` is entirely
    /// new plumbing — a conflict the client never reads is a conflict it never resolves.
    func test_response_decodesAcceptedAndConflicts() async throws {
        MockURLProtocol.responseBody = Data(#"""
        {"message":"synced","count":1,
         "accepted":[{"episodeUrl":"https://example.com/ep1.mp3","version":42}],
         "conflicts":[{"episodeUrl":"https://example.com/ep2.mp3",
                       "server":{"positionSec":2167.4,"completed":true,"nowPlaying":false,"version":12}}]}
        """#.utf8)

        let response = try await push(baseVersion: 41)
        guard let response else { return XCTFail("syncPlayback must return the decoded response") }

        XCTAssertEqual(response.count, 1)
        XCTAssertEqual(response.accepted.count, 1)
        XCTAssertEqual(response.accepted.first?.episodeUrl, "https://example.com/ep1.mp3")
        XCTAssertEqual(response.accepted.first?.version, 42)

        XCTAssertEqual(response.conflicts.count, 1)
        XCTAssertEqual(response.conflicts.first?.episodeUrl, "https://example.com/ep2.mp3")
        XCTAssertEqual(response.conflicts.first?.server.positionSec, 2167.4)
        XCTAssertEqual(response.conflicts.first?.server.completed, true)
        XCTAssertEqual(response.conflicts.first?.server.nowPlaying, false)
        XCTAssertEqual(response.conflicts.first?.server.version, 12)
    }

    /// A conflict entry must reach the reconciler without losing a field — `nowPlaying`
    /// in particular, since ladder steps (b) and (c) cannot be evaluated without it and a
    /// dropped `false` would look exactly like a dropped `true`.
    func test_conflict_mapsIntoTheReconcilersInputType() async throws {
        MockURLProtocol.responseBody = Data(#"""
        {"message":"synced","count":0,"accepted":[],
         "conflicts":[{"episodeUrl":"https://example.com/ep2.mp3",
                       "server":{"positionSec":2167.4,"completed":false,"nowPlaying":true,"version":12}}]}
        """#.utf8)

        let response = try await push(baseVersion: 41)
        XCTAssertEqual(
            response?.conflicts.first?.server.asPlaybackConflict,
            ServerPlaybackConflict(positionSec: 2167.4, completed: false, nowPlaying: true, version: 12)
        )
    }

    /// The server's own response example, `playback-sync-response.json`,
    /// served to the real client as the body of a push. In this shape `accepted[]` also reports `nowPlaying` and
    /// the clamped stamp the row now holds, `clientUpdatedAt`, and a conflict's `server` carries its own `clientUpdatedAt`,
    /// with fractional seconds (`...:00.25Z`).
    ///
    /// iOS reads `nowPlaying` (a stop whose ack reads `true` was kept out and is final) and has no field for either
    /// `clientUpdatedAt`: nothing reads the ack's stamp yet. So the pin is that the keys, fractional seconds included, don't cost the answer.
    /// The client decodes with `try?`, so a key that broke the decode would turn the whole answer into `nil`, and every ack and
    /// conflict in the batch would be lost with it. The two instants are asserted on the raw fixture so the test cannot pass
    /// after the keys are removed from it.
    func test_theResponseFixture_decodesThroughTheClient_withTheCASKeysPresent() async throws {
        MockURLProtocol.responseBody = try ServerFixtures.data("playback-sync-response")
        let raw = try ServerFixtures.object("playback-sync-response")
        let rawAccepted = try XCTUnwrap((raw["accepted"] as? [[String: Any]])?.first)
        let rawServer = try XCTUnwrap(((raw["conflicts"] as? [[String: Any]])?.first)?["server"] as? [String: Any])
        XCTAssertEqual(rawAccepted["clientUpdatedAt"] as? String, "2026-10-29T10:00:00Z", "precondition: clientUpdatedAt on an ack")
        XCTAssertEqual(rawServer["clientUpdatedAt"] as? String, "2026-10-29T09:30:00.25Z", "precondition: clientUpdatedAt on a conflict, with a fraction")

        let decoded = try await push(baseVersion: 1)
        let response = try XCTUnwrap(decoded, "the fixture's answer decoded to nil: a key in it broke the decode")

        XCTAssertEqual(response.count, 1)
        let ack = try XCTUnwrap(response.accepted.first)
        XCTAssertEqual(response.accepted.count, 1)
        XCTAssertEqual(ack.episodeUrl, "https://cdn.example.com/ep1.mp3")
        XCTAssertEqual(ack.version, 2)
        XCTAssertEqual(ack.completed, false)
        XCTAssertEqual(try XCTUnwrap(ack.positionSec), 1834.2, accuracy: 0.0001)
        XCTAssertEqual(ack.nowPlaying, true, "the ack reports the flag the row holds")
        let conflict = try XCTUnwrap(response.conflicts.first)
        XCTAssertEqual(response.conflicts.count, 1)
        XCTAssertEqual(conflict.episodeUrl, "https://cdn.example.com/ep2.mp3")
        XCTAssertEqual(conflict.server.asPlaybackConflict,
                       ServerPlaybackConflict(positionSec: 600, completed: false, nowPlaying: false, version: 1))
    }

    /// EDGE: a server that predates versioned playback answers `{"message":"synced","count":1}` with
    /// no arrays at all. That must decode as empty, not throw — a hard failure here would
    /// break every push against an un-migrated deployment, turning a rollout ordering
    /// problem into total sync loss.
    func test_response_legacyShapeWithoutArrays_decodesAsEmpty_ratherThanThrowing() async throws {
        MockURLProtocol.responseBody = Data(#"{"message":"synced","count":1}"#.utf8)

        let response = try await push(baseVersion: nil)
        XCTAssertEqual(response?.count, 1)
        XCTAssertEqual(response?.accepted, [])
        XCTAssertEqual(response?.conflicts, [])
    }

    /// EDGE: an empty body (a proxy stripping it, or a 204-shaped answer) must not throw
    /// either. The push itself succeeded; there is simply nothing to act on.
    func test_response_emptyBody_isNotAnError() async throws {
        MockURLProtocol.responseBody = Data()
        let response = try await push(baseVersion: nil)
        XCTAssertNil(response, "an unparseable body means no CAS answer, not a failed push")
    }

    // MARK: - The batch path must carry an event time too

    /// `uploadEpisodeActions` posts to the same `/playback/sync` endpoint, and it dropped
    /// the event time it already had: `EpisodeAction.timestamp` is a Unix instant, and
    /// every batched item went out with no `clientUpdatedAt` at all.
    ///
    /// Server-side that is indistinguishable from a gPodder-origin write, which is the
    /// exact gate on the `position >= duration` auto-complete. Paired with a frozen or
    /// short `QueueItem` duration, an episode paused near the end satisfies
    /// `position >= duration` and comes back marked played. Same false-completion class
    /// the single-push path was fixed for earlier — this is the route that stayed open.
    func test_batchUpload_carriesTheActionsEventTime_notNil() async throws {
        let syncClient: any SyncClient = client
        let eventTime = 1_700_000_000

        _ = try await syncClient.uploadEpisodeActions([
            EpisodeAction(
                podcast: "https://feeds.example.com/podcast",
                episode: "https://example.com/ep1.mp3",
                guid: "guid-1",
                action: "play",
                timestamp: eventTime,
                position: 2100,
                started: 0,
                total: 2167,
                device: "device-a"
            )
        ])

        guard let data = MockURLProtocol.requestBodies.first,
              let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let item = items.first else {
            return XCTFail("expected a JSON array body")
        }
        let value = item["clientUpdatedAt"] ?? item["client_updated_at"]
        guard let text = value as? String else {
            return XCTFail("batched play actions must carry their own event time — got \(String(describing: value)); nil makes an iOS push look gPodder-origin and eligible for the position>=duration auto-complete")
        }
        XCTAssertTrue(
            text.hasPrefix("2023-11-14T22:13:20"),
            "must be the action's own timestamp, not now() — a re-sent outbox entry would otherwise win against newer server state. Got \(text)"
        )
    }

    /// EDGE: an action with no usable timestamp must omit the field rather than send the
    /// epoch. `1970-01-01` is not "unknown" to the server — it is a very old event time
    /// that loses every ordering comparison, which silently discards the push.
    func test_batchUpload_omitsEventTime_whenTheActionHasNone() async throws {
        let syncClient: any SyncClient = client

        _ = try await syncClient.uploadEpisodeActions([
            EpisodeAction(
                podcast: "https://feeds.example.com/podcast",
                episode: "https://example.com/ep1.mp3",
                guid: nil,
                action: "play",
                timestamp: 0,
                position: 10,
                started: nil,
                total: nil,
                device: nil
            )
        ])

        guard let data = MockURLProtocol.requestBodies.first,
              let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let item = items.first else {
            return XCTFail("expected a JSON array body")
        }
        XCTAssertNil(
            item["clientUpdatedAt"] ?? item["client_updated_at"],
            "a zero timestamp must be omitted, not sent as 1970 — the epoch loses every event-time comparison"
        )
    }

    /// `episodeUrl` is echoed byte-for-byte in both arrays and the
    /// client maps outcomes back by that exact string. Anything that normalizes it —
    /// percent-decoding, case-folding the host, dropping a query — leaves the ack
    /// unmatched and the episode permanently dirty.
    func test_episodeUrl_isMatchedByteForByte_notNormalized() async throws {
        let awkward = "https://CDN.Example.com/ep%20one+two.mp3?token=a%2Bb&t=1"
        MockURLProtocol.responseBody = Data(#"""
        {"message":"synced","count":1,
         "accepted":[{"episodeUrl":"https://CDN.Example.com/ep%20one+two.mp3?token=a%2Bb&t=1","version":9}],
         "conflicts":[]}
        """#.utf8)

        let response = try await push(baseVersion: 8, episodeUrl: awkward)
        XCTAssertEqual(
            response?.accepted.first?.episodeUrl, awkward,
            "the echoed URL must survive decoding unchanged — the client has no other key to map the ack by"
        )
    }
}
