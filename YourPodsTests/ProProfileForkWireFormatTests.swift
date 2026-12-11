import XCTest
@testable import YourPods

/// Wire-format pin for `POST /api/yourpods/settings/profile/fork` (found while
/// reviewing the group-sync profile scoping, not by the casing audit).
///
/// `forkProfile` encoded `["from": source, "to": destination]`. Neither key is
/// one the server has ever read:
///
/// ```go
/// var body struct {
///     SourceProfile string `json:"sourceProfile"`
///     NewProfile    string `json:"newProfile"`
/// }
/// ...
/// if body.NewProfile == "" {
///     writeJSON(w, http.StatusBadRequest, errResp("newProfile is required"))
///     return
/// }
/// ```
///
/// This is NOT a casing bug — `from` and `to` are single lowercase words, so
/// `.convertToSnakeCase` left them untouched and the wire keys really were
/// `from`/`to`. Go's decoder ignores unknown keys, so both fields arrived `""`,
/// `NewProfile == ""` tripped the required check, and the handler returned
/// **400** before `store.ForkProfile` — the call that actually copies the
/// profile's settings and per-podcast overrides to the new name — ever ran.
/// The endpoint has never executed successfully in production.
///
/// Nobody noticed because `EditProfileView.forkAndSave` catches every error and
/// continues by design (a 409 means "destination already exists", which really
/// is safe to proceed through). A 400 on 100% of calls was indistinguishable
/// from that benign 409.
///
/// These tests drive the REAL `forkProfile` through a stubbed `URLProtocol` and
/// inspect the bytes on the wire. A test that re-encodes a model with its own
/// `JSONEncoder` can never see a client-encoder bug — that anti-pattern is what
/// let this family of defects ship repeatedly.
@MainActor
final class ProProfileForkWireFormatTests: XCTestCase {

    // MARK: - Mock URLProtocol (records URL/method/body before dispatching)

    /// Recording happens before any response is produced and regardless of
    /// whether a handler is set, so assertions can live *after* the `await` in
    /// the test body rather than inside a closure that may never be invoked.
    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestURLs: [URL] = []
        nonisolated(unsafe) static var requestMethods: [String] = []
        nonisolated(unsafe) static var requestBodies: [Data] = []
        /// The real handler answers a successful fork with **201 Created**, not
        /// 200 — so that is the default here. A client that only accepts 200
        /// would fail every successful fork.
        nonisolated(unsafe) static var responseStatusCode = 201

        static func reset() {
            requestURLs = []
            requestMethods = []
            requestBodies = []
            responseStatusCode = 201
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let url = request.url { Self.requestURLs.append(url) }
            Self.requestMethods.append(request.httpMethod ?? "")
            // URLSession hands URLProtocol the body as a stream, not as
            // `httpBody`. Read both so the capture cannot silently come up empty.
            if let body = request.httpBody {
                Self.requestBodies.append(body)
            } else if let stream = request.httpBodyStream {
                stream.open()
                Self.requestBodies.append(Data(reading: stream))
                stream.close()
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: Self.responseStatusCode,
                httpVersion: nil,
                headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"message":"forked"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var session: URLSession!
    private var client: YourPodsProClient!

    // MARK: - Fixtures

    private static let forkPath = "/api/yourpods/settings/profile/fork"
    private static let source = "yourpodspro"
    private static let destination = "my-fork"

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

    // MARK: - Helpers

    /// The single captured request body, as raw bytes.
    ///
    /// Count-checked and hard-unwrapped on purpose: a request that was never
    /// sent must FAIL here, not silently skip every assertion after it.
    private func capturedBody(file: StaticString = #filePath, line: UInt = #line) throws -> Data {
        XCTAssertEqual(
            MockURLProtocol.requestBodies.count, 1,
            "expected exactly one request body to have been sent",
            file: file, line: line
        )
        return try XCTUnwrap(
            MockURLProtocol.requestBodies.first, "No request body captured",
            file: file, line: line
        )
    }

    /// The captured body decoded as a JSON object.
    private func capturedObject(
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> [String: Any] {
        let data = try capturedBody(file: file, line: line)
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any],
            """
            body was not a JSON object: \
            \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")
            """,
            file: file, line: line
        )
    }

    // MARK: - Keys the server reads

    /// Both fields the handler decodes must be on the wire under the exact
    /// names it decodes them under, carrying the values passed in.
    func test_forkProfile_emitsSourceProfileAndNewProfile_theServerReads() async throws {
        try await client.forkProfile(from: Self.source, to: Self.destination)

        let object = try capturedObject()
        let keys = object.keys.sorted().joined(separator: ", ")

        XCTAssertEqual(
            object["sourceProfile"] as? String, Self.source,
            """
            'sourceProfile' must be on the wire. The handler decodes \
            json:"sourceProfile"; under any other spelling Go zero-fills it and \
            the fork copies from whatever CanonicalProfileName("") resolves to. \
            Body keys: \(keys)
            """
        )
        XCTAssertEqual(
            object["newProfile"] as? String, Self.destination,
            """
            'newProfile' must be on the wire. The handler decodes \
            json:"newProfile" and returns 400 "newProfile is required" when it \
            is empty — which is what every fork request has done. \
            Body keys: \(keys)
            """
        )
    }

    /// The load-bearing assertion: an encoder that emits BOTH spellings passes
    /// every presence check above. The old keys must be gone.
    func test_forkProfile_omitsTheFromAndToKeys_theServerNeverRead() async throws {
        try await client.forkProfile(from: Self.source, to: Self.destination)

        let object = try capturedObject()
        let keys = object.keys.sorted().joined(separator: ", ")

        XCTAssertNil(
            object["from"],
            """
            'from' must NOT be on the wire — the server has never had a field \
            by that name and ignores it. Body keys: \(keys)
            """
        )
        XCTAssertNil(
            object["to"],
            """
            'to' must NOT be on the wire — the server has never had a field by \
            that name and ignores it. Body keys: \(keys)
            """
        )
        XCTAssertEqual(
            Set(object.keys), ["sourceProfile", "newProfile"],
            """
            the fork body carries exactly the two fields the handler decodes; \
            anything else is a key the server ignores. Body keys: \(keys)
            """
        )
    }

    /// Values travel verbatim in the JSON body — no percent-encoding, no
    /// canonicalisation, no trimming. Table-driven over the names the UI can
    /// actually produce (`EditProfileView.saveChanges` substitutes
    /// "yourpodssync" for an emptied field; everything else is free text).
    func test_forkProfile_sendsProfileNamesVerbatim() async throws {
        let cases: [(source: String, destination: String, why: String)] = [
            ("yourpodspro", "my-fork",
             "the ordinary rename: Pro default → a forked name"),
            ("yourpodssync", "my-fork",
             "the shipped default name is 'yourpodssync' — CanonicalProfileName maps it to the same partition as 'yourpodspro' server-side"),
            ("yourpodspro", "team fork",
             "a name with a space — the body is JSON, so it must NOT be percent-encoded like the query params on the groups endpoints"),
            ("yourpodspro", "team#2",
             "a name with '#' — likewise raw in a JSON body"),
            ("yourpodspro", "Hörspiele",
             "a non-ASCII name — must survive UTF-8 encoding intact"),
        ]

        for testCase in cases {
            MockURLProtocol.reset()

            try await client.forkProfile(from: testCase.source, to: testCase.destination)

            let object = try capturedObject()
            XCTAssertEqual(
                object["sourceProfile"] as? String, testCase.source,
                "sourceProfile must travel verbatim — \(testCase.why)"
            )
            XCTAssertEqual(
                object["newProfile"] as? String, testCase.destination,
                "newProfile must travel verbatim — \(testCase.why)"
            )
        }
    }

    // MARK: - Profile-name canonicalisation

    /// The server collapses `""`, `"yourpodssync"` and `"yourpodspro"` to ONE
    /// settings partition (`db.CanonicalProfileName`, with
    /// `db.DefaultProfileName == "yourpodspro"`) — but
    /// the fork handler canonicalises `sourceProfile` only, never `newProfile`.
    ///
    /// So a fork whose destination is a legacy tier name would create a real
    /// partition under a name every other endpoint canonicalises away: rows
    /// nothing reads, which `BackfillTierProfiles` (run at every server startup)
    /// later merges into the canonical partition **right-side-wins** via
    /// `MoveProfileData`, dropping a fork-time snapshot on top of whatever
    /// another device or the web player has since written.
    ///
    /// Nothing was ever written there while the request 400'd, so this hazard is
    /// newly reachable and must be closed on the client: send nothing at all
    /// when the two names land in the same partition.
    func test_forkProfile_sendsNothing_whenDestinationResolvesToTheSourcePartition() async throws {
        let cases: [(source: String, destination: String, why: String)] = [
            ("yourpodssync", "yourpodspro",
             "the shipped default renamed to the Pro-branded name — same partition, nothing to copy"),
            ("yourpodspro", "yourpodssync",
             "and the reverse, which is what clearing the Sync Profile Name field produces"),
            ("yourpodssync", "",
             "an empty destination canonicalises to the default partition too"),
            ("yourpodspro", "yourpodspro",
             "identical names: the server would answer 400 'source and new profile must differ'"),
            ("my-fork", "my-fork",
             "identical fork names — same partition, still nothing to copy"),
        ]

        for testCase in cases {
            MockURLProtocol.reset()

            // Must NOT throw: the caller commits the local rename either way.
            try await client.forkProfile(from: testCase.source, to: testCase.destination)

            XCTAssertEqual(
                MockURLProtocol.requestURLs.count, 0,
                """
                no request may be sent — \(testCase.why). Sending one either creates a \
                partition nothing reads ('\(testCase.destination)') or earns a 400 that \
                now logs as a real failure. \
                Sent: \(MockURLProtocol.requestURLs.map(\.absoluteString))
                """
            )
            XCTAssertEqual(
                MockURLProtocol.requestBodies.count, 0,
                "no body may be sent — \(testCase.why)"
            )
        }
    }

    /// Renaming a genuine fork to a legacy tier name must still fork — into the
    /// partition the device will actually read and write, i.e. the canonical one.
    /// `sourceProfile` stays raw because the server canonicalises that side.
    func test_forkProfile_canonicalisesTheDestination_whenRenamingToALegacyTierName() async throws {
        try await client.forkProfile(from: "my-fork", to: "yourpodssync")

        let object = try capturedObject()
        let raw = try XCTUnwrap(String(data: try capturedBody(), encoding: .utf8), "body was not UTF-8")

        XCTAssertEqual(
            object["newProfile"] as? String, "yourpodspro",
            """
            'newProfile' must be canonicalised client-side — the handler does NOT run \
            CanonicalProfileName over it, so 'yourpodssync' would create a partition \
            nothing reads. Body: \(raw)
            """
        )
        XCTAssertEqual(
            object["sourceProfile"] as? String, "my-fork",
            "sourceProfile stays exactly as passed — the server canonicalises that side itself"
        )
        XCTAssertFalse(
            raw.contains("yourpodssync"),
            """
            the legacy tier name must not appear anywhere in the body. This is the \
            assertion that catches a half-fix: keeping the same-partition skip while \
            dropping destination canonicalisation leaves this exact case broken. \
            Body: \(raw)
            """
        )
    }

    /// The Swift mirror must match `db.CanonicalProfileName` exactly: only the
    /// three tier-branded spellings collapse, and they collapse to
    /// `db.DefaultProfileName` — not to the client's own default. Everything
    /// else is a genuine fork and passes through untouched.
    func test_canonicalProfileName_mirrorsTheServerRule() {
        let cases: [(input: String, expected: String, why: String)] = [
            ("", "yourpodspro", "no name at all resolves to the default partition"),
            ("yourpodssync", "yourpodspro", "the legacy Sync-tier name — and this client's own default"),
            ("yourpodspro", "yourpodspro", "db.DefaultProfileName, unchanged"),
            ("my-fork", "my-fork", "a genuine fork passes through"),
            ("YourPodsSync", "YourPodsSync", "the server's switch is case-SENSITIVE — do not fold case here either"),
            (" yourpodssync", " yourpodssync", "the server does not trim, so neither may we"),
        ]

        for testCase in cases {
            XCTAssertEqual(
                YourPodsProClient.canonicalProfileName(testCase.input), testCase.expected,
                "\(testCase.why) — input '\(testCase.input)'"
            )
        }
    }

    /// The ordinary case is untouched: two genuinely different fork names still
    /// produce a request, with both values verbatim.
    func test_forkProfile_stillSends_whenBothNamesAreGenuineForks() async throws {
        try await client.forkProfile(from: "my-fork", to: "work-listening")

        XCTAssertEqual(MockURLProtocol.requestURLs.count, 1, "a genuine fork must still be sent")
        let object = try capturedObject()
        XCTAssertEqual(object["sourceProfile"] as? String, "my-fork")
        XCTAssertEqual(object["newProfile"] as? String, "work-listening")
    }

    // MARK: - Endpoint and response handling

    func test_forkProfile_postsToTheProfileForkEndpoint() async throws {
        try await client.forkProfile(from: Self.source, to: Self.destination)

        XCTAssertEqual(MockURLProtocol.requestURLs.count, 1, "expected exactly one request")
        let url = try XCTUnwrap(MockURLProtocol.requestURLs.first, "No request URL captured")
        XCTAssertEqual(url.path, Self.forkPath, "wrong endpoint")
        XCTAssertEqual(MockURLProtocol.requestMethods.first, "POST", "the fork endpoint is POST")
    }

    /// A successful fork answers **201 Created**. Treating anything but 200 as
    /// a failure would report every successful fork as an error — and, because
    /// the caller logs and continues, would leave the user believing the copy
    /// never happened.
    func test_forkProfile_doesNotThrow_whenServerReturns201Created() async throws {
        MockURLProtocol.responseStatusCode = 201

        try await client.forkProfile(from: Self.source, to: Self.destination)

        XCTAssertEqual(MockURLProtocol.requestBodies.count, 1, "the request must actually have been sent")
    }

    /// 409 means the destination profile already exists. It must surface as
    /// `.conflict` so the caller can tell it apart from a real failure.
    func test_forkProfile_throwsConflict_whenDestinationProfileExists() async {
        MockURLProtocol.responseStatusCode = 409

        do {
            try await client.forkProfile(from: Self.source, to: Self.destination)
            XCTFail("a 409 must not be reported as success")
        } catch let error as YourPodsProError {
            XCTAssertEqual(error, .conflict, "409 on the fork path is a duplicate destination profile")
        } catch {
            XCTFail("expected a YourPodsProError, got \(error)")
        }
    }

    // MARK: - Failure classification (the swallowed-error half)

    /// `EditProfileView.forkAndSave` must keep going after a fork failure —
    /// stranding the user mid-rename would be worse — but it may not treat every
    /// failure as the benign duplicate-destination case. Only 409 is benign;
    /// everything else means the new profile was NOT seeded from the old one and
    /// has to be logged as an error naming the status.
    ///
    /// Cancellation is the third class, and it is this bug pointed the other way:
    /// nothing failed, so logging it like a failure is the same category error as
    /// logging a failure like a no-op. All three shapes cancellation arrives in
    /// are covered by `Error.isCancellationError`
    /// (`Extensions/Error+Cancellation.swift:15`) — do not hand-roll a predicate.
    func test_forkFailure_classifiesOnly409AsBenignDuplicate() {
        let cases: [(error: Error, expected: ProfileForkFailure, why: String)] = [
            (YourPodsProError.conflict, .destinationAlreadyExists,
             "409: the destination profile already exists — switching to it is safe"),
            (YourPodsProError.httpError(400), .unexpected("Request failed (400)"),
             "400 is what every fork request got while the wrong key names were on the wire"),
            (YourPodsProError.serverError(500), .unexpected("Server error (500)"),
             "a server fault leaves the new profile unseeded"),
            (YourPodsProError.unauthorized, .unexpected("Session expired. Please sign in again."),
             "an expired session never reached the fork handler"),
            (YourPodsProError.connectionFailed(host: "api.yourpods.app", reason: "offline"),
             .unexpected("Could not connect to api.yourpods.app. offline"),
             "offline: nothing was copied"),
            (YourPodsProError.requestCancelled, .cancelled,
             "translateNetworkError maps URLError.cancelled to this (YourPodsProClient.swift:1166-1170) — the shape cancellation reaches forkProfile in once the request is in flight"),
            (CancellationError(), .cancelled,
             "raw structured-concurrency cancellation: performPOST calls buildRequest at :1061, OUTSIDE its do/catch (:1063-1068), so an auth-step error is never translated"),
            (URLError(.cancelled), .cancelled,
             "raw URLSession cancellation, reachable the same untranslated way through the token fetch"),
        ]

        for testCase in cases {
            XCTAssertEqual(
                ProfileForkFailure(testCase.error), testCase.expected,
                "\(testCase.why) — got \(ProfileForkFailure(testCase.error))"
            )
        }
    }
}

// MARK: - Data helper for reading InputStream

private extension Data {
    init(reading stream: InputStream) {
        self.init()
        let bufferSize = 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let bytesRead = stream.read(buffer, maxLength: bufferSize)
            if bytesRead > 0 {
                self.append(buffer, count: bytesRead)
            } else {
                break
            }
        }
    }
}
