import XCTest
@testable import YourPods

final class ShareClientTests: XCTestCase {
    func test_makeCreateRequest_setsUrlMethodHeaderAndBody() throws {
        let payload = ShareCreatePayload(
            kind: .episode, podcastUrl: "https://f/show.xml",
            episodeUrl: "https://cdn/ep.mp3", episodeGuid: "g1", startSec: 342
        )
        let req = try ShareClient.makeCreateRequest(token: "tok-123", payload: payload)

        XCTAssertEqual(req.url?.absoluteString, "https://sync.yourpods.app/api/yourpods/share/create")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Firebase-AppCheck"), "tok-123")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")

        let body = try XCTUnwrap(req.httpBody)
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        XCTAssertEqual(json?["kind"] as? String, "episode")
        XCTAssertEqual(json?["podcastUrl"] as? String, "https://f/show.xml")
        XCTAssertEqual(json?["episodeUrl"] as? String, "https://cdn/ep.mp3")
        XCTAssertEqual(json?["episodeGuid"] as? String, "g1")
        XCTAssertEqual(json?["startSec"] as? Int, 342)
    }

    func test_makeCreateRequest_podcastKind_emptyEpisodeUrl() throws {
        let payload = ShareCreatePayload(
            kind: .podcast, podcastUrl: "https://f/show.xml",
            episodeUrl: nil, episodeGuid: nil, startSec: nil
        )
        let req = try ShareClient.makeCreateRequest(token: "t", payload: payload)
        let json = try JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any]
        XCTAssertEqual(json?["kind"] as? String, "podcast")
        XCTAssertEqual(json?["episodeUrl"] as? String, "")
        XCTAssertEqual(json?["startSec"] as? Int, 0)
    }

    func test_makeCreateRequestAuthenticated_usesBearerHeader() throws {
        let payload = ShareCreatePayload(
            kind: .episode, podcastUrl: "https://f/show.xml",
            episodeUrl: "https://cdn/ep.mp3", episodeGuid: "g1", startSec: 342
        )
        let req = try ShareClient.makeCreateRequestAuthenticated(bearerToken: "jwt-123", payload: payload)

        XCTAssertEqual(req.url?.absoluteString, "https://sync.yourpods.app/api/yourpods/share/create")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer jwt-123",
                       "Pro path must send Bearer token")
        XCTAssertNil(req.value(forHTTPHeaderField: "X-Firebase-AppCheck"),
                     "Pro path must NOT send App Check header — middleware checks it first")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")

        let body = try XCTUnwrap(req.httpBody)
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        XCTAssertEqual(json?["kind"] as? String, "episode")
        XCTAssertEqual(json?["startSec"] as? Int, 342)
    }

    private func episodePayload() -> ShareCreatePayload {
        ShareCreatePayload(kind: .episode, podcastUrl: "https://f/show.xml",
                           episodeUrl: "https://cdn/ep.mp3", episodeGuid: "g1", startSec: 1)
    }

    override func tearDown() { StubURLProtocol.responder = nil; super.tearDown() }

    // MARK: - Clip id

    func test_authenticatedRequest_carriesClipId() throws {
        let payload = ShareCreatePayload(
            kind: .episode, podcastUrl: "https://f/show.xml",
            episodeUrl: "https://cdn/ep.mp3", episodeGuid: "g1", startSec: 110, clipId: "ultra-moment:m1")
        let req = try ShareClient.makeCreateRequestAuthenticated(bearerToken: "jwt-123", payload: payload)
        let json = try JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any]
        XCTAssertEqual(json?["clipId"] as? String, "ultra-moment:m1")
        XCTAssertEqual(json?["startSec"] as? Int, 110)
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer jwt-123")
        XCTAssertNil(req.value(forHTTPHeaderField: "X-Firebase-AppCheck"),
                     "a request with the App Check header always gets 400 clip_not_found")
    }

    func test_authenticatedRequest_withoutAClip_writesNoClipId() throws {
        let req = try ShareClient.makeCreateRequestAuthenticated(bearerToken: "t", payload: episodePayload())
        let json = try JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any]
        XCTAssertNil(json?["clipId"])
    }

    func test_appCheckRequest_neverCarriesClipId_evenFromAClipPayload() throws {
        let payload = ShareCreatePayload(
            kind: .episode, podcastUrl: "https://f/show.xml",
            episodeUrl: "https://cdn/ep.mp3", episodeGuid: "g1", startSec: 110, clipId: "ultra-moment:m1")
        let req = try ShareClient.makeCreateRequest(token: "tok", payload: payload)
        let json = try JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any]
        XCTAssertNil(json?["clipId"])
    }

    // MARK: - The server's fixture

    private func shareFixture() throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "share-create-clip-request", withExtension: "json"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    /// The plain episode share fixture (server 2026.10.391): `canonical` at a whole second, `fractional` at the web's note time.
    private func episodeShareFixture() throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "share-create-episode-request", withExtension: "json"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    /// The real Bearer request builder, given a clip payload, writes the fixture's canonical body: a moment and a topic. The
    /// endpoint is camelCase `JSONSerialization`, so no key needs normalising beyond order, which a dictionary ignores.
    func test_authenticatedRequest_forAClip_isTheFixturesCanonicalBody() throws {
        let file = try shareFixture()
        for name in ["canonical", "canonicalTopic"] {
            let canonical = try XCTUnwrap(file[name] as? [String: Any], name)
            let payload = ShareCreatePayload(
                kind: .episode, podcastUrl: try XCTUnwrap(canonical["podcastUrl"] as? String),
                episodeUrl: canonical["episodeUrl"] as? String, episodeGuid: canonical["episodeGuid"] as? String,
                startSec: canonical["startSec"] as? Int, clipId: canonical["clipId"] as? String)
            let req = try ShareClient.makeCreateRequestAuthenticated(bearerToken: "jwt", payload: payload)
            let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any])
            XCTAssertEqual(NSDictionary(dictionary: sent), NSDictionary(dictionary: canonical), name)
            XCTAssertNil(req.value(forHTTPHeaderField: "X-Firebase-AppCheck"), "\(name): Bearer only")
        }
    }

    /// A note share is a plain timestamp share (kind `episode`, no `clipId`) at a whole second, and the plain episode fixture's
    /// `canonical` is its body. The note sits at the fixture's own `fractional` time (754.38). The server has floored a fraction
    /// since 2026.10.391 and older servers answer it with 400 invalid JSON, so the client floors. Both real request builders
    /// encode it.
    @MainActor
    func test_aNoteShareBody_isTheEpisodeFixturesCanonical_atAWholeSecond() throws {
        let file = try episodeShareFixture()
        let canonical = try XCTUnwrap(file["canonical"] as? [String: Any])
        let fractional = try XCTUnwrap(file["fractional"] as? [String: Any])
        let noteSeconds = try XCTUnwrap(fractional["startSec"] as? Double)
        XCTAssertNotEqual(noteSeconds, noteSeconds.rounded(.down), "the fixture's fractional time must have a fraction")
        let wholeSecond = try XCTUnwrap(canonical["startSec"] as? Int)
        XCTAssertEqual(Double(wholeSecond), noteSeconds.rounded(.down), "the fixture's canonical is its fractional time, floored")
        let note = Annotation(
            episodeUrl: try XCTUnwrap(canonical["episodeUrl"] as? String), podcastUrl: try XCTUnwrap(canonical["podcastUrl"] as? String),
            episodeGuid: canonical["episodeGuid"] as? String, timestampSec: noteSeconds, noteText: "n")
        let share = NoteShareRequest(annotation: note).share
        // As ShareLinkBuilder.richShareURL builds it.
        let payload = ShareCreatePayload(kind: share.kind, podcastUrl: share.podcastUrl, episodeUrl: share.episodeUrl,
                                         episodeGuid: share.episodeGuid, startSec: share.startSec)

        let bearer = try ShareClient.makeCreateRequestAuthenticated(bearerToken: "jwt", payload: payload)
        let appCheck = try ShareClient.makeCreateRequest(token: "tok", payload: payload)
        for (name, request) in [("Bearer", bearer), ("App Check", appCheck)] {
            let raw = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            XCTAssertTrue(raw.contains("\"startSec\":\(wholeSecond)"), "\(name): \(raw)")
            XCTAssertNil(raw.range(of: #""startSec":\d+\."#, options: .regularExpression), "\(name): a fraction is a 400 before 2026.10.391")
            let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            ServerFixtures.assertMatchesCanonical(sent, canonical)
            XCTAssertEqual(sent["kind"] as? String, "episode", name)
            XCTAssertNil(sent["clipId"], "\(name): a note share is not a clip")
        }
        XCTAssertNil(bearer.value(forHTTPHeaderField: "X-Firebase-AppCheck"), "the Bearer request carries no App Check header")
        XCTAssertEqual(bearer.value(forHTTPHeaderField: "Authorization"), "Bearer jwt")
    }

    /// The fixture's answers, through the real client: 200 gives the link, and the one 400 `clip_not_found` is `.rejected(400)`,
    /// which `ShareLinkBuilder.makeClipItems` turns into the timestamp fallback (ShareLinkBuilderTests, "400 clip_not_found").
    func test_createShareAuthenticated_fixtureAnswers() async throws {
        let responses = try XCTUnwrap(try shareFixture()["responses"] as? [String: Any])
        let created = try XCTUnwrap(responses["created"] as? [String: Any])
        let refused = try XCTUnwrap(responses["clipNotFound"] as? [String: Any])
        let payload = ShareCreatePayload(kind: .episode, podcastUrl: "https://f/show.xml", episodeUrl: "https://cdn/ep.mp3",
                                         episodeGuid: "g1", startSec: 300, clipId: "ultra-moment:m1")
        let createdStatus = try XCTUnwrap(created["status"] as? Int)
        let createdBody = try JSONSerialization.data(withJSONObject: try XCTUnwrap(created["body"]))
        let refusedStatus = try XCTUnwrap(refused["status"] as? Int)
        let refusedBody = try JSONSerialization.data(withJSONObject: try XCTUnwrap(refused["body"]))
        let client = ShareClient(session: Self.stubbedSession())

        StubURLProtocol.responder = { req in
            (Self.httpResponse(req, createdStatus), createdBody)
        }
        let url = try await client.createShareAuthenticated(payload, bearerToken: "jwt")
        XCTAssertEqual(url.absoluteString, "https://share.yourpods.app/s/qZ7mK3vR9t")

        StubURLProtocol.responder = { req in
            (Self.httpResponse(req, refusedStatus), refusedBody)
        }
        do { _ = try await client.createShareAuthenticated(payload, bearerToken: "jwt"); XCTFail("expected throw") }
        catch { XCTAssertEqual(error as? ShareClientError, .rejected(400)) }
    }

    // MARK: - Enhanced share

    private func fixture(_ name: String) throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "json"), name)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    /// The real Bearer request builder, given the Enhanced share item's payload, writes the fixture's `canonical` (an episode share)
    /// and `canonicalClip` (a moment share) bodies, with `Authorization: Bearer` and no App Check header.
    func test_enhancedRequest_isTheEnhancedFixturesCanonicalBody_signedAndWithoutAppCheck() throws {
        let file = try fixture("share-create-enhanced-request")
        for name in ["canonical", "canonicalClip"] {
            let canonical = try XCTUnwrap(file[name] as? [String: Any], name)
            let payload = ShareCreatePayload(
                kind: .episode, podcastUrl: try XCTUnwrap(canonical["podcastUrl"] as? String),
                episodeUrl: canonical["episodeUrl"] as? String, episodeGuid: canonical["episodeGuid"] as? String,
                startSec: canonical["startSec"] as? Int, clipId: canonical["clipId"] as? String, enhanced: true)
            let req = try ShareClient.makeCreateRequestAuthenticated(bearerToken: "jwt", payload: payload)
            let raw = String(decoding: try XCTUnwrap(req.httpBody), as: UTF8.self)
            XCTAssertTrue(raw.contains(#""enhanced":true"#), "\(name): a JSON boolean, not 1: \(raw)")
            let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            ServerFixtures.assertMatchesCanonical(sent, canonical)
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer jwt", name)
            XCTAssertNil(req.value(forHTTPHeaderField: "X-Firebase-AppCheck"), "\(name): a request with the header has no user")
        }
    }

    /// Every other share stays plain on the wire: no `enhanced` key from a payload that did not ask, and never from the App Check
    /// request, even given a payload that did.
    func test_onlyTheEnhancedBearerRequest_carriesEnhanced() throws {
        var asked = episodePayload()
        asked.enhanced = true
        let rows: [(name: String, request: URLRequest)] = [
            ("Bearer, not asked", try ShareClient.makeCreateRequestAuthenticated(bearerToken: "jwt", payload: episodePayload())),
            ("App Check, not asked", try ShareClient.makeCreateRequest(token: "tok", payload: episodePayload())),
            ("App Check, asked", try ShareClient.makeCreateRequest(token: "tok", payload: asked)),
        ]
        for row in rows {
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(row.request.httpBody)) as? [String: Any])
            XCTAssertNil(json["enhanced"], row.name)
        }
    }

    /// The request fixture's seven answers are the response fixture's, as both files say.
    func test_theEnhancedFixtures_agreeOnTheirSharedAnswers() throws {
        let asked = try XCTUnwrap(try fixture("share-create-enhanced-request")["responses"] as? [String: Any])
        let all = try XCTUnwrap(try fixture("share-create-enhanced-response")["responses"] as? [String: Any])
        XCTAssertEqual(asked.count, 7)
        XCTAssertEqual(all.count, 10)
        for (name, value) in asked {
            XCTAssertEqual(NSDictionary(dictionary: try XCTUnwrap(value as? [String: Any])),
                           NSDictionary(dictionary: try XCTUnwrap(all[name] as? [String: Any])), name)
        }
    }

    /// Each of the ten answers, served as written, through the real client: the link always, and each enhanced field only when the
    /// body carries it (absent is nil, never `false` or 0).
    func test_createEnhancedShare_readsEveryFixtureAnswer() async throws {
        let responses = try XCTUnwrap(try fixture("share-create-enhanced-response")["responses"] as? [String: Any])
        let client = ShareClient(session: Self.stubbedSession())
        var payload = episodePayload()
        payload.enhanced = true
        let expected: [String: (enhanced: Bool?, reason: String?, left: Int?)] = [
            "granted": (true, nil, 2), "limitReached": (false, "limit_reached", 0), "notUltra": (false, "not_ultra", nil),
            "notUnlocked": (false, "not_unlocked", 3), "notReady": (false, "not_ready", 3), "plain": (false, nil, nil),
            "showcase": (true, nil, nil), "notAsked": (false, nil, 3), "showcaseSignedIn": (true, nil, 3), "podcast": (false, nil, nil),
        ]
        XCTAssertEqual(Set(responses.keys), Set(expected.keys))
        for (name, want) in expected {
            let entry = try XCTUnwrap(responses[name] as? [String: Any], name)
            let status = try XCTUnwrap(entry["status"] as? Int)
            let body = try JSONSerialization.data(withJSONObject: try XCTUnwrap(entry["body"]))
            StubURLProtocol.responder = { req in (Self.httpResponse(req, status), body) }
            let answer = try await client.createEnhancedShare(payload, bearerToken: "jwt")
            XCTAssertEqual(answer, ShareCreateAnswer(url: URL(string: "https://share.yourpods.app/s/qZ7mK3vR9t")!,
                                                     enhanced: want.enhanced, enhancedReason: want.reason, enhancedLeft: want.left), name)
        }
    }

    /// A defensive read: an answer with only `shareUrl` (an old server), or with the enhanced fields of the wrong type, still gives
    /// the link, and each field it cannot read is nil. Refusals map as on every other path.
    func test_createEnhancedShare_decodesDefensively_table() async throws {
        let client = ShareClient(session: Self.stubbedSession())
        let url = URL(string: "https://share.yourpods.app/s/abc")!
        let rows: [(name: String, body: String, expected: ShareCreateAnswer)] = [
            ("shareUrl alone", #"{"shareUrl":"https://share.yourpods.app/s/abc"}"#,
             ShareCreateAnswer(url: url, enhanced: nil, enhancedReason: nil, enhancedLeft: nil)),
            ("wrong types", #"{"shareUrl":"https://share.yourpods.app/s/abc","enhanced":"yes","enhancedReason":5,"enhancedLeft":"two"}"#,
             ShareCreateAnswer(url: url, enhanced: nil, enhancedReason: nil, enhancedLeft: nil)),
            ("nulls", #"{"shareUrl":"https://share.yourpods.app/s/abc","enhanced":null,"enhancedReason":null,"enhancedLeft":null}"#,
             ShareCreateAnswer(url: url, enhanced: nil, enhancedReason: nil, enhancedLeft: nil)),
            ("EDGE: enhanced as the number 1 is not a boolean", #"{"shareUrl":"https://share.yourpods.app/s/abc","enhanced":1}"#,
             ShareCreateAnswer(url: url, enhanced: nil, enhancedReason: nil, enhancedLeft: nil)),
            ("EDGE: a negative count reads as none", #"{"shareUrl":"https://share.yourpods.app/s/abc","enhanced":false,"enhancedLeft":-2}"#,
             ShareCreateAnswer(url: url, enhanced: false, enhancedReason: nil, enhancedLeft: 0)),
        ]
        for row in rows {
            StubURLProtocol.responder = { req in (Self.httpResponse(req, 200), Data(row.body.utf8)) }
            let answer = try await client.createEnhancedShare(episodePayload(), bearerToken: "jwt")
            XCTAssertEqual(answer, row.expected, row.name)
        }
        let refusals: [(Int, String, ShareClientError)] = [(400, #"{"error":"private_feed"}"#, .privateFeed), (429, "", .rejected(429)),
                                                         (200, #"{"enhanced":true}"#, .badResponse)]
        for (status, body, expected) in refusals {
            StubURLProtocol.responder = { req in (Self.httpResponse(req, status), Data(body.utf8)) }
            do { _ = try await client.createEnhancedShare(episodePayload(), bearerToken: "jwt"); XCTFail("\(status) \(body): expected throw") }
            catch { XCTAssertEqual(error as? ShareClientError, expected, "\(status) \(body)") }
        }
    }

    func test_createShare_success_returnsShareUrl() async throws {
        StubURLProtocol.responder = { req in
            (Self.httpResponse(req, 200), Data(#"{"shareUrl":"https://share.yourpods.app/s/abc"}"#.utf8))
        }
        let client = ShareClient(session: Self.stubbedSession())
        let url = try await client.createShare(episodePayload(), token: "t")
        XCTAssertEqual(url.absoluteString, "https://share.yourpods.app/s/abc")
    }

    func test_createShare_401_mapsToAppCheckInvalid() async {
        StubURLProtocol.responder = { req in (Self.httpResponse(req, 401), Data()) }
        await assertCreateThrows(.appCheckInvalid)
    }

    func test_createShare_403_mapsToAppNotAllowed() async {
        StubURLProtocol.responder = { req in (Self.httpResponse(req, 403), Data()) }
        await assertCreateThrows(.appNotAllowed)
    }

    func test_createShare_500_mapsToRejected() async {
        StubURLProtocol.responder = { req in (Self.httpResponse(req, 500), Data()) }
        await assertCreateThrows(.rejected(500))
    }

    /// The code is in `error` (there is no `reason` key). Any other 400 body stays `.rejected(400)`.
    func test_createShare_400_mapsTheErrorCode_onBothPaths() async {
        let cases: [(name: String, body: String, expected: ShareClientError)] = [
            ("private_feed", #"{"error":"private_feed"}"#, .privateFeed),
            ("another code", #"{"error":"clip_not_found"}"#, .rejected(400)),
            ("no body", "", .rejected(400)),
            ("code under reason", #"{"reason":"private_feed"}"#, .rejected(400)),
        ]
        let client = ShareClient(session: Self.stubbedSession())
        for c in cases {
            StubURLProtocol.responder = { req in (Self.httpResponse(req, 400), Data(c.body.utf8)) }
            do { _ = try await client.createShare(episodePayload(), token: "t"); XCTFail("\(c.name): expected throw") }
            catch { XCTAssertEqual(error as? ShareClientError, c.expected, "\(c.name), App Check") }
            do { _ = try await client.createShareAuthenticated(episodePayload(), bearerToken: "jwt"); XCTFail("\(c.name): expected throw") }
            catch { XCTAssertEqual(error as? ShareClientError, c.expected, "\(c.name), Bearer") }
        }
    }

    /// Both share fixtures' `responses.privateFeed` (server 2026.11.410), served as written, reach `.privateFeed` on both paths.
    func test_createShare_fixturePrivateFeedResponse_mapsToPrivateFeed_onBothPaths() async throws {
        let client = ShareClient(session: Self.stubbedSession())
        for fixture in [try shareFixture(), try episodeShareFixture()] {
            let responses = try XCTUnwrap(fixture["responses"] as? [String: Any])
            let refusal = try XCTUnwrap(responses["privateFeed"] as? [String: Any], "the fixture has no responses.privateFeed")
            let status = try XCTUnwrap(refusal["status"] as? Int)
            let body = try JSONSerialization.data(withJSONObject: XCTUnwrap(refusal["body"]))
            StubURLProtocol.responder = { req in (Self.httpResponse(req, status), body) }
            do { _ = try await client.createShare(episodePayload(), token: "t"); XCTFail("expected throw, App Check") }
            catch { XCTAssertEqual(error as? ShareClientError, .privateFeed, "App Check") }
            do { _ = try await client.createShareAuthenticated(episodePayload(), bearerToken: "jwt"); XCTFail("expected throw, Bearer") }
            catch { XCTAssertEqual(error as? ShareClientError, .privateFeed, "Bearer") }
        }
    }

    private func assertCreateThrows(_ expected: ShareClientError) async {
        let client = ShareClient(session: Self.stubbedSession())
        do { _ = try await client.createShare(episodePayload(), token: "t"); XCTFail("expected throw") }
        catch { XCTAssertEqual(error as? ShareClientError, expected) }
    }

    private static func httpResponse(_ req: URLRequest, _ code: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
    }
    private static func stubbedSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }
}

/// Minimal URLProtocol stub for deterministic ShareClient tests.
private final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responder: ((URLRequest) -> (HTTPURLResponse, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if let responder = Self.responder {
            let (response, data) = responder(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
