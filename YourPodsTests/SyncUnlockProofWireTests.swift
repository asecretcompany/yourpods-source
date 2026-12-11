import XCTest
@testable import YourPods

/// The wire for `POST /auth/sync-unlock`.
///
/// Prove a wire shape against the server's shared fixture, not against our own expectation. The
/// fixtures are vendored byte for byte from the server. The request tests run the REAL `syncUnlockRequestBody(_:)`
/// against each fixture's `canonical` body; the answer tests run every response in
/// `sync-unlock-response.json` through the real `submitSyncUnlockProof(_:)`.
///
/// The JWS strings in the fixtures are signed by the server's TEST chain. That does not matter here:
/// the client never verifies the JWS it sends.
@MainActor
final class SyncUnlockProofWireTests: XCTestCase {

    // MARK: - Mock URLProtocol

    private final class MockURLProtocol: URLProtocol {
        // Concurrency-safety: written on the main actor in setUp/tearDown and in the test body before
        // the request starts; read by URLSession's loading thread only while that request is in
        // flight. The captured request fields are written by that loading thread and read by the test
        // only after `await` returns. Tests in this class run serially.
        nonisolated(unsafe) static var statusCode = 200
        nonisolated(unsafe) static var responseBody = Data()
        nonisolated(unsafe) static var failure: Error?
        nonisolated(unsafe) static var capturedMethod: String?
        nonisolated(unsafe) static var capturedPath: String?
        nonisolated(unsafe) static var capturedAuthorization: String?
        nonisolated(unsafe) static var capturedBody = Data()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.capturedMethod = request.httpMethod
            Self.capturedPath = request.url?.path
            Self.capturedAuthorization = request.value(forHTTPHeaderField: "Authorization")
            Self.capturedBody = Self.bodyData(of: request)
            if let failure = Self.failure {
                client?.urlProtocol(self, didFailWithError: failure)
                return
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: Self.statusCode, httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        /// `URLSession` moves `httpBody` into a stream before the protocol sees the request.
        private static func bodyData(of request: URLRequest) -> Data {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            return data
        }
    }

    private var client: YourPodsProClient!

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.statusCode = 200
        MockURLProtocol.responseBody = Data()
        MockURLProtocol.failure = nil
        MockURLProtocol.capturedMethod = nil
        MockURLProtocol.capturedPath = nil
        MockURLProtocol.capturedAuthorization = nil
        MockURLProtocol.capturedBody = Data()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: URLSession(configuration: config)
        )
    }

    override func tearDown() async throws {
        MockURLProtocol.failure = nil
        client = nil
        try await super.tearDown()
    }

    // MARK: - Fixtures

    /// A fixture, read from the repo root: this file's directory is `YourPodsTests`, so two
    /// `deletingLastPathComponent()` calls reach the root.
    private func fixture(_ name: String) throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPodsTests/ContractFixtures/\(name)")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], name)
    }

    /// The fixture's `canonical` request body: one camelCase key and its JWS.
    private func canonicalBody(_ name: String) throws -> [String: String] {
        let canonical = try XCTUnwrap(try fixture(name)["canonical"] as? [String: String], name)
        XCTAssertEqual(canonical.count, 1, "\(name): a proof carries exactly one field")
        return canonical
    }

    private func parse(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - The request body against the server's fixtures

    func test_requestBody_equalsEachFixturesCanonicalBody() throws {
        let cases: [(file: String, proof: (String) -> SyncUnlockProof)] = [
            ("sync-unlock-request.json", { .transaction(jws: $0) }),
            ("sync-unlock-request-app-transaction.json", { .appTransaction(jws: $0) }),
            // The courtesy revoke is the same `transactionJWS` field; its payload carries `revocationDate`.
            ("sync-unlock-request-revoke.json", { .transaction(jws: $0) }),
        ]
        for c in cases {
            let canonical = try canonicalBody(c.file)
            let jws = try XCTUnwrap(canonical.values.first)
            let body = try YourPodsProClient.syncUnlockRequestBody(c.proof(jws))
            // Parsed and compared as dictionaries, so key order does not matter. One entry on each side
            // also proves nothing else (no snake_case twin, no null field) is sent.
            XCTAssertEqual(try parse(body) as NSDictionary, canonical as NSDictionary, c.file)
        }
    }

    /// The server also accepts the fixture's `legacySnake` twin. The client never sends it.
    func test_requestBody_neverCarriesTheLegacySnakeKeys() throws {
        let proofs: [SyncUnlockProof] = [.transaction(jws: "t"), .appTransaction(jws: "a")]
        for proof in proofs {
            let body = try parse(try YourPodsProClient.syncUnlockRequestBody(proof))
            XCTAssertEqual(body.count, 1, "\(proof)")
            XCTAssertTrue(body.keys.allSatisfy { !$0.contains("_") }, "\(proof): \(body.keys)")
        }
    }

    func test_submit_postsTheCanonicalBodyToTheRoute_withTheBearerToken() async throws {
        let canonical = try canonicalBody("sync-unlock-request.json")
        let jws = try XCTUnwrap(canonical.values.first)
        MockURLProtocol.responseBody = Data(#"{"accountTier":"sync"}"#.utf8)

        _ = try await client.submitSyncUnlockProof(.transaction(jws: jws))

        XCTAssertEqual(MockURLProtocol.capturedMethod, "POST")
        XCTAssertEqual(MockURLProtocol.capturedPath, "/auth/sync-unlock")
        XCTAssertEqual(MockURLProtocol.capturedAuthorization, "Bearer stub-token")
        XCTAssertEqual(try parse(MockURLProtocol.capturedBody) as NSDictionary, canonical as NSDictionary)
    }

    // MARK: - The server's answers (sync-unlock-response.json)

    /// Every response in the fixture, through the real client method. A status the table does not
    /// know fails the test, so a response added to the fixture cannot go unmapped.
    func test_everyFixtureResponse_mapsToItsResult() async throws {
        let responses = try XCTUnwrap(try fixture("sync-unlock-response.json")["responses"] as? [String: [String: Any]])
        XCTAssertFalse(responses.isEmpty)
        for (name, response) in responses.sorted(by: { $0.key < $1.key }) {
            let status = try XCTUnwrap(response["status"] as? Int, name)
            let body = try XCTUnwrap(response["body"] as? [String: Any], name)
            MockURLProtocol.statusCode = status
            MockURLProtocol.responseBody = try JSONSerialization.data(withJSONObject: body)
            let actual: Result<SyncUnlockProofResult, YourPodsProError>
            do {
                actual = .success(try await client.submitSyncUnlockProof(.transaction(jws: "jws")))
            } catch let error as YourPodsProError {
                actual = .failure(error)
            }
            switch status {
            case 200:
                XCTAssertEqual(try? actual.get(), .tier(try XCTUnwrap(body["accountTier"] as? String)), name)
            case 409:
                XCTAssertEqual(try? actual.get(), .limitReached(limit: body["limit"] as? Int), name)
                XCTAssertEqual(body["limit"] as? Int, 3, "\(name): the fixture's limit")
            case 422:
                XCTAssertEqual(try? actual.get(), .rejected(reason: body["reason"] as? String), name)
                XCTAssertNotNil(body["reason"] as? String, name)
            case 400:
                // A malformed body is a bug in the client, not an answer: it throws.
                XCTAssertEqual(actual.failureValue, .httpError(400), name)
            default:
                XCTFail("\(name): the fixture has a status (\(status)) this test does not map")
            }
        }
    }

    func test_theLockedAnswerOfAnySyncRoute_throwsAccountLocked() async throws {
        let locked = try XCTUnwrap(try fixture("sync-unlock-response.json")["syncRouteLocked"] as? [String: Any])
        MockURLProtocol.statusCode = try XCTUnwrap(locked["status"] as? Int)
        MockURLProtocol.responseBody = try JSONSerialization.data(withJSONObject: try XCTUnwrap(locked["body"]))
        do {
            _ = try await client.submitSyncUnlockProof(.transaction(jws: "jws"))
            XCTFail("expected a throw")
        } catch let error as YourPodsProError {
            XCTAssertEqual(error, .accountLocked)
        }
    }

    /// The route is not deployed yet: `POST /auth/sync-unlock` answers 404. Anything that is not an answer
    /// (200, 409, 422) throws, so the caller can degrade to a no-op.
    func test_aStatusThatIsNotAnAnswer_throws() async throws {
        let cases: [(status: Int, expected: YourPodsProError)] = [
            (404, .httpError(404)),
            (401, .unauthorized),
            (403, .forbidden),
            (429, .rateLimited(retryAfterSec: 10)),
            (500, .serverError(500)),
            (503, .serverError(503)),
        ]
        for c in cases {
            MockURLProtocol.statusCode = c.status
            MockURLProtocol.responseBody = Data("<html>not found</html>".utf8)
            do {
                _ = try await client.submitSyncUnlockProof(.appTransaction(jws: "jws"))
                XCTFail("expected a throw for status \(c.status)")
            } catch let error as YourPodsProError {
                XCTAssertEqual(error, c.expected, "status \(c.status)")
            }
        }
    }

    /// EDGE: a 200 without a tier is not a verdict.
    func test_a200WithoutAnAccountTier_throwsInvalidResponse() async {
        for body in ["", "not json", "{}", #"{"accountTier":null}"#, #"{"tier":"sync"}"#] {
            MockURLProtocol.statusCode = 200
            MockURLProtocol.responseBody = Data(body.utf8)
            do {
                _ = try await client.submitSyncUnlockProof(.transaction(jws: "jws"))
                XCTFail("expected a throw for body \(body)")
            } catch let error as YourPodsProError {
                XCTAssertEqual(error, .invalidResponse, "body \(body)")
            } catch {
                XCTFail("body \(body): \(error)")
            }
        }
    }

    /// EDGE: 409 and 422 are answers even when the body is unreadable; the detail is for the log only.
    func test_unreadableRefusalBodies_stillAnswer() async throws {
        for body in ["", "not json", "{}"] {
            MockURLProtocol.statusCode = 409
            MockURLProtocol.responseBody = Data(body.utf8)
            var result = try await client.submitSyncUnlockProof(.transaction(jws: "jws"))
            XCTAssertEqual(result, .limitReached(limit: nil), "409 body \(body)")

            MockURLProtocol.statusCode = 422
            result = try await client.submitSyncUnlockProof(.transaction(jws: "jws"))
            XCTAssertEqual(result, .rejected(reason: nil), "422 body \(body)")
        }
    }

    /// A transport failure is translated like every other Pro call, so the caller never sees a raw `URLError`.
    func test_aTransportFailure_throwsConnectionFailed() async {
        MockURLProtocol.failure = URLError(.notConnectedToInternet)
        do {
            _ = try await client.submitSyncUnlockProof(.transaction(jws: "jws"))
            XCTFail("expected a throw")
        } catch let error as YourPodsProError {
            guard case .connectionFailed(let host, _) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(host, "api.yourpods.app")
        } catch {
            XCTFail("\(error)")
        }
    }

    // MARK: - Logging

    /// A proof is a credential our server accepts, and descriptions end up in logs.
    func test_aProofsDescriptions_neverContainTheJWS() {
        let secret = "eyJhbGciOiJFUzI1NiJ9.SECRET-PAYLOAD.SECRET-SIGNATURE"
        let proofs: [SyncUnlockProof] = [.transaction(jws: secret), .appTransaction(jws: secret)]
        for proof in proofs {
            let renderings = [proof.description, proof.debugDescription, "\(proof)",
                              String(describing: proof), String(reflecting: proof)]
            for text in renderings {
                XCTAssertFalse(text.contains("SECRET"), text)
                XCTAssertFalse(text.contains("eyJ"), text)
            }
            XCTAssertTrue(proof.description.contains("redacted"), proof.description)
        }
        XCTAssertNotEqual(SyncUnlockProof.transaction(jws: secret).description,
                          SyncUnlockProof.appTransaction(jws: secret).description,
                          "the log still says which proof was sent")
    }
}

private extension Result {
    /// The error, or nil on success.
    var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
