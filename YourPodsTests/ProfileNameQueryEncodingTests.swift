import XCTest
@testable import YourPods

/// Six client methods put the Sync Profile Name in a `?profileName=` query, and
/// the server partitions every one of them on
/// `db.CanonicalProfileName(r.URL.Query().Get("profileName"))`. Two of the six
/// (`/groups/sync`, `/groups/assignments/sync`) are DELETE-then-INSERT full
/// replaces, so for those the partition the URL names is the partition that
/// gets erased.
///
/// The bug: all six built the query with
/// `addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)`.
/// `.urlQueryAllowed` is the set of characters legal *anywhere in a query
/// string* — which necessarily includes the sub-delimiters that separate and
/// key the parameters: `&`, `=`, `+` and `?`. Encoding a single query *value*
/// with it is a category error. `Work & Home` goes on the wire verbatim, the
/// server's `Query().Get("profileName")` returns `Work `, and a name that
/// *begins* with `&` yields `""` — which `CanonicalProfileName` collapses to the
/// default `yourpodspro` partition. The groups push that follows then deletes
/// that partition's rows and replaces them with this device's.
///
/// The correct set for a query *value* is RFC 3986's unreserved set
/// (`ALPHA / DIGIT / "-" / "." / "_" / "~"`); everything else is escaped.
///
/// Two properties are pinned here, and the second matters as much as the first:
///
///   1. **Round trip.** The name that goes in comes back out of
///      `URLComponents.queryItems` unchanged. That is exactly the operation the
///      Go handler performs.
///   2. **Reads and writes agree.** All six methods must encode identically. A
///      GET that reads partition A while the POST replaces partition B is its
///      own data-loss bug even when neither is mangled.
///
/// Every row drives the REAL client method through a stubbed `URLProtocol` and
/// inspects the URL that was actually dispatched. A test that re-derives the
/// encoding with its own `addingPercentEncoding` call can never see this bug.
///
/// The last section covers the four query values that are not the profile name
/// (`?episodeUrl=` and the three `?since=` cursors — playback/recent,
/// annotations and stats). They are the same category error, they were left out
/// of the original six-site scope, and one of them — the queue delete — is the
/// only one of the ten whose damage a user can watch happen.
@MainActor
final class ProfileNameQueryEncodingTests: XCTestCase {

    // MARK: - Mock URLProtocol

    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestURLs: [URL] = []

        static func reset() { requestURLs = [] }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let url = request.url { Self.requestURLs.append(url) }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            // `{}` decodes into every response type these methods use — except
            // `AnnotationSyncResponse`, whose `annotations` array is not
            // optional. Bodied per path rather than swallowed with `try?`: an
            // error that the test discards is an error that could also be a
            // request never dispatched.
            let body = (request.url?.path.hasSuffix("/annotations") == true)
                ? #"{"annotations":[]}"#
                : "{}"
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var session: URLSession!
    private var client: YourPodsProClient!

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.reset()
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
        MockURLProtocol.reset()
        session = nil
        client = nil
        try await super.tearDown()
    }

    // MARK: - The six call sites

    /// Name → the path it must reach, and how to invoke it. All six, not just
    /// the two destructive ones: a read and a write that disagree about the
    /// partition is its own bug.
    private var callSites: [(label: String, path: String, invoke: (String) async throws -> Void)] {
        let client = self.client!
        return [
            ("getProfileSettings", "/api/yourpods/settings/profile",
             { _ = try await client.getProfileSettings(profileName: $0) }),
            ("getProfilePodcastSettings", "/api/yourpods/settings/profile/podcasts",
             { _ = try await client.getProfilePodcastSettings(profileName: $0) }),
            ("getGroups", "/api/yourpods/groups",
             { _ = try await client.getGroups(profileName: $0) }),
            ("syncGroups", "/api/yourpods/groups/sync",
             { _ = try await client.syncGroups(profileName: $0, groups: [], baseVersion: nil, allowEmpty: false) }),
            ("getGroupAssignments", "/api/yourpods/groups/assignments",
             { _ = try await client.getGroupAssignments(profileName: $0) }),
            ("syncGroupAssignments", "/api/yourpods/groups/assignments/sync",
             { _ = try await client.syncGroupAssignments(profileName: $0, assignments: [], baseVersion: 0, allowEmpty: false) }),
        ]
    }

    /// Names that `.urlQueryAllowed` passes through unescaped, each paired with
    /// what it did to the partition and with the encoding the unreserved set
    /// produces instead.
    private static let hazardousNames: [(name: String, encoded: String, damage: String)] = [
        ("Work & Home", "Work%20%26%20Home",
         "'&' opens the next parameter — the server saw profileName='Work ' and wrote a partition nobody reads"),
        ("&shared", "%26shared",
         "a leading '&' left profileName empty; CanonicalProfileName maps '' to the DEFAULT partition, so the groups full-replace deleted the default profile's folders"),
        ("a=b", "a%3Db",
         "'=' re-keys the parameter; Go's parser splits on the first '=', so the value silently truncates"),
        ("rock+pop", "rock%2Bpop",
         "'+' decodes to a space in a query string — 'rock+pop' and 'rock pop' collapse onto one partition"),
        ("what?now", "what%3Fnow",
         "a second '?' inside the query is parsed inconsistently across HTTP stacks"),
    ]

    /// Names that were already safe. They are here because the fix changes the
    /// encoder for *every* name, and a fix that moves an existing, working user
    /// onto a different partition is the same data-loss bug pointed the other
    /// way. `%20` and `%23` are what `.urlQueryAllowed` already produced.
    private static let unaffectedNames: [(name: String, encoded: String)] = [
        ("yourpodssync", "yourpodssync"),
        ("yourpodspro", "yourpodspro"),
        ("my-fork", "my-fork"),
        ("team_2.0~beta", "team_2.0~beta"),
        ("Work Home", "Work%20Home"),
        ("team#2", "team%232"),
        ("família", "fam%C3%ADlia"),
    ]

    // MARK: - Property 1: the name round-trips

    func test_everyCallSite_percentEncodesHazardousNames() async throws {
        for site in callSites {
            for testCase in Self.hazardousNames {
                MockURLProtocol.reset()
                try await site.invoke(testCase.name)

                let url = try capturedURL(site: site.label, name: testCase.name)
                XCTAssertEqual(url.path, site.path, "\(site.label) hit the wrong endpoint")

                let components = try XCTUnwrap(
                    URLComponents(url: url, resolvingAgainstBaseURL: false),
                    "could not parse \(url.absoluteString)"
                )
                XCTAssertEqual(
                    components.percentEncodedQuery, "profileName=\(testCase.encoded)",
                    """
                    \(site.label) sent an under-encoded profile name. \(testCase.damage). \
                    Sent: \(url.absoluteString)
                    """
                )
                XCTAssertEqual(
                    components.queryItems?.first(where: { $0.name == "profileName" })?.value,
                    testCase.name,
                    """
                    \(site.label): the query param must decode back to the name passed in — \
                    that decode is literally what r.URL.Query().Get("profileName") does. \
                    Sent: \(url.absoluteString)
                    """
                )
            }
        }
    }

    func test_everyCallSite_leavesAlreadySafeNamesOnTheSamePartition() async throws {
        for site in callSites {
            for testCase in Self.unaffectedNames {
                MockURLProtocol.reset()
                try await site.invoke(testCase.name)

                let url = try capturedURL(site: site.label, name: testCase.name)
                let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
                XCTAssertEqual(
                    components.percentEncodedQuery, "profileName=\(testCase.encoded)",
                    """
                    \(site.label) moved '\(testCase.name)' to a different partition than it \
                    used to reach. This name was never mangled; re-encoding it strands the \
                    user's existing server data. Sent: \(url.absoluteString)
                    """
                )
            }
        }
    }

    // MARK: - Property 2: the six agree with each other

    /// The read path and the write path must name the same partition. A GET
    /// that reads A while the full-replace POST erases B loses data even when
    /// neither encoding is malformed.
    func test_allSixCallSitesEncodeTheProfileNameIdentically() async throws {
        for testCase in Self.hazardousNames + Self.unaffectedNames.map({ ($0.name, $0.encoded, "") }) {
            var queriesByCallSite: [String: String] = [:]
            for site in callSites {
                MockURLProtocol.reset()
                try await site.invoke(testCase.name)
                let url = try capturedURL(site: site.label, name: testCase.name)
                let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
                queriesByCallSite[site.label] = components.percentEncodedQuery ?? "<none>"
            }

            XCTAssertEqual(
                Set(queriesByCallSite.values).count, 1,
                """
                The six call sites disagree about which partition '\(testCase.name)' names. \
                Reads and writes must resolve to the same server rows:
                  \(queriesByCallSite.sorted(by: { $0.key < $1.key }).map { "\($0.key): \($0.value)" }.joined(separator: "\n  "))
                """
            )
        }
    }

    // MARK: - The query values that are not the profile name

    /// `?profileName=` was the six-site cluster the audit named, but it was
    /// never the only query *value* the client builds with `.urlQueryAllowed`.
    /// These four carry values that contain the separators by nature:
    ///
    /// * `deleteQueueItem` puts a whole episode URL in `?episodeUrl=`, and
    ///   enclosure URLs routinely end in `?utm_source=rss&utm_medium=pod`. The
    ///   raw `&` splits the parameter, `Query().Get("episodeUrl")` returns the
    ///   truncated prefix, the server row is never deleted, and the item comes
    ///   back on the next queue pull. The user removes it from Up Next over and
    ///   over and it keeps returning.
    /// * all three `?since=` cursors carry RFC3339 stamps, and an RFC3339 stamp with
    ///   a positive UTC offset contains `+`. Go's `net/url` decodes a raw `+`
    ///   in a query as a **space**, so the cursor the server parses is not the
    ///   cursor that was sent.
    ///
    /// That last one is why these rows pin `percentEncodedQuery` and not only
    /// the decoded round trip: `URLComponents` does *not* decode `+` to a
    /// space, so a decode-only assertion is green on a wire the server
    /// misreads. The literal is the contract.
    private static let otherQueryValueSites: [(label: String, path: String, parameter: String, value: String, encoded: String, damage: String)] = [
        ("deleteQueueItem", "/api/yourpods/queue", "episodeUrl",
         "https://cdn.example/ep.mp3?utm_source=rss&utm_medium=pod",
         "https%3A%2F%2Fcdn.example%2Fep.mp3%3Futm_source%3Drss%26utm_medium%3Dpod",
         "the raw '&' opened a second parameter — the server deleted nothing and the episode resurrects on every queue pull"),
        ("getEpisodeActionsWithHiddenChanges", "/api/yourpods/playback/recent", "since",
         "2026-07-31T12:00:00.000+02:00",
         "2026-07-31T12%3A00%3A00.000%2B02%3A00",
         "a raw '+' in the delta cursor decodes to a space in Go, so the server parses a different instant than the one it issued"),
        ("pullAnnotations", "/api/yourpods/annotations", "since",
         "2026-07-31T12:00:00.000+02:00",
         "2026-07-31T12%3A00%3A00.000%2B02%3A00",
         "a raw '+' in the annotations cursor decodes to a space in Go, degrading the delta pull to an error or a full pull"),
        // `getStats(since:)` builds its own ISO8601DateFormatter with GMT default
        // (never emits `+`), so unlike the two sites above this row can't drive a
        // raw '+' onto the wire through the public Date-based API today. What it
        // DOES prove: getStats was still raw-interpolating `?since=` — the sole
        // holdout of the encoder rule this fix established at the other two
        // `?since=` sites and at `?episodeUrl=`. The colon in the GMT stamp is the
        // observable difference: raw before the fix, `%3A`-escaped after — the
        // same defense that would also catch a future positive-offset formatter.
        ("getStats", "/api/yourpods/stats", "since",
         "2026-08-04T09:25:34Z",
         "2026-08-04T09%3A25%3A34Z",
         "the ISO8601 stamp went out with raw colons instead of routing through encodedQueryValue like its two sibling ?since= sites"),
    ]

    private func invokeOtherSite(_ label: String, value: String) async throws {
        switch label {
        case "deleteQueueItem":
            try await client.deleteQueueItem(episodeUrl: value)
        case "getEpisodeActionsWithHiddenChanges":
            _ = try await client.getEpisodeActionsWithHiddenChanges(sinceToken: value)
        case "pullAnnotations":
            _ = try await client.pullAnnotations(since: value)
        case "getStats":
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            let date = try XCTUnwrap(formatter.date(from: value), "could not parse test date \(value)")
            _ = try await client.getStats(since: date)
        default:
            XCTFail("no invocation for \(label)")
        }
    }

    func test_everyOtherQueryValue_isEncodedAsAValueToo() async throws {
        for site in Self.otherQueryValueSites {
            MockURLProtocol.reset()
            try await invokeOtherSite(site.label, value: site.value)

            let url = try capturedURL(site: site.label, name: site.value)
            XCTAssertEqual(url.path, site.path, "\(site.label) hit the wrong endpoint")

            let components = try XCTUnwrap(
                URLComponents(url: url, resolvingAgainstBaseURL: false),
                "could not parse \(url.absoluteString)"
            )
            XCTAssertEqual(
                components.percentEncodedQuery, "\(site.parameter)=\(site.encoded)",
                """
                \(site.label) sent an under-encoded query value. \(site.damage). \
                Sent: \(url.absoluteString)
                """
            )
            XCTAssertEqual(
                components.queryItems?.count, 1,
                """
                \(site.label) put \(components.queryItems?.count ?? 0) parameters on the wire \
                instead of 1 — the value's own separators became query syntax. \
                Sent: \(url.absoluteString)
                """
            )
            XCTAssertEqual(
                components.queryItems?.first(where: { $0.name == site.parameter })?.value,
                site.value,
                """
                \(site.label): '\(site.parameter)' must decode back to what was passed in — \
                that decode is what r.URL.Query().Get("\(site.parameter)") does. \
                Sent: \(url.absoluteString)
                """
            )
        }
    }

    /// Unlike `unaffectedNames` above, a plain enclosure URL is NOT byte-identical
    /// on the wire anymore: `.urlQueryAllowed` used to let `:` and `/` through raw,
    /// but the unreserved set this fix moved every query VALUE onto escapes
    /// them (`https%3A%2F%2F...`). That is expected, not a regression — the
    /// invariant that actually matters is the one the Go handler runs on:
    /// `r.URL.Query().Get("episodeUrl")` percent-decodes before comparing against
    /// the stored row key, so the decoded value — asserted below — is what
    /// determines which server row gets deleted. This pins the actual current
    /// wire bytes (not just the decode) so a future accidental change to the
    /// unreserved set still trips this test, per the file's own "pin the literal"
    /// rule at `otherQueryValueSites` above.
    func test_theOtherQueryValues_stillAddressTheSameServerRowAfterEncoding() async throws {
        MockURLProtocol.reset()
        try await client.deleteQueueItem(episodeUrl: "https://cdn.example/ep.mp3")
        let url = try capturedURL(site: "deleteQueueItem", name: "https://cdn.example/ep.mp3")
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(
            components.percentEncodedQuery, "episodeUrl=https%3A%2F%2Fcdn.example%2Fep.mp3",
            "the wire encoding of an already-safe URL changed unexpectedly. Sent: \(url.absoluteString)"
        )
        XCTAssertEqual(
            components.queryItems?.first(where: { $0.name == "episodeUrl" })?.value,
            "https://cdn.example/ep.mp3",
            "a plain enclosure URL must still decode back to the same server row key. Sent: \(url.absoluteString)"
        )
    }

    // MARK: - Helpers

    private func capturedURL(
        site: String, name: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> URL {
        XCTAssertEqual(
            MockURLProtocol.requestURLs.count, 1,
            "\(site) dispatched \(MockURLProtocol.requestURLs.count) requests for '\(name)', expected exactly 1",
            file: file, line: line
        )
        return try XCTUnwrap(
            MockURLProtocol.requestURLs.first,
            "\(site) dispatched no request for '\(name)' — every assertion after this would be vacuous",
            file: file, line: line
        )
    }
}
