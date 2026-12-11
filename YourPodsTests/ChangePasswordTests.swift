import XCTest
@testable import YourPods

/// Tests for the in-app password change feature.
///
/// `YourPodsProClient.changePassword(currentPassword:newPassword:)` calls
/// `POST /account/change-password`. The server verifies the current password
/// and returns mapped HTTP status codes:
///   200 → success, 400 → validation, 403 → wrong password, 401 → expired.
///
/// **Wire format (found in an audit).** The handler decodes strict camelCase:
///
/// ```go
/// var body struct {
///     CurrentPassword string `json:"currentPassword"`
///     NewPassword     string `json:"newPassword"`
/// }
/// ```
///
/// The client encoded the body with its shared `encoder`, whose
/// `keyEncodingStrategy` is `.convertToSnakeCase`. Go's `encoding/json` silently
/// zero-fills unknown keys, so `current_password` / `new_password` left both
/// fields `""` and the very first validation gate — `body.CurrentPassword == ""`
/// — 400'd with "currentPassword is required". Every password change
/// attempted from the app failed, and `ChangePasswordView` surfaced the 400 as
/// "Password must be at least 6 characters" regardless of what was typed.
///
/// This file is the audit's canonical example of a wire test written from the
/// client's behaviour instead of the server's contract: it asserted the
/// snake_case keys and so stayed green for the whole outage. Both defects are
/// fixed below — see `capturedBody()` for the second, worse one.
@MainActor
final class ChangePasswordTests: XCTestCase {

    // MARK: - Mock URLProtocol for HTTP-level testing

    /// Intercepts URLSession requests, records what was actually sent, and
    /// returns a preconfigured response.
    ///
    /// Recording happens before `handler` runs and regardless of whether one is
    /// set, so assertions can live *after* the `await` in the test body rather
    /// than inside a closure that may never be invoked.
    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var handler: ((URLRequest) -> (Data, HTTPURLResponse))?
        nonisolated(unsafe) static var requestBodies: [Data] = []
        nonisolated(unsafe) static var requestPaths: [String] = []
        nonisolated(unsafe) static var requestMethods: [String] = []

        static func reset() {
            handler = nil
            requestBodies = []
            requestPaths = []
            requestMethods = []
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.requestPaths.append(request.url?.path ?? "")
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

            let (data, response) = Self.handler?(request) ?? (
                Data(),
                HTTPURLResponse(
                    url: request.url!, statusCode: 200,
                    httpVersion: nil, headerFields: nil
                )!
            )
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var session: URLSession!
    private var client: YourPodsProClient!

    private let currentPassword = "oldPass123"
    private let newPassword = "newPass456"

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
    /// Count-checked and hard-unwrapped on purpose. The version of this helper's
    /// job that shipped with the casing bug was an `if let body = …` *inside* the
    /// `MockURLProtocol` handler closure, which is vacuous twice over: a nil body
    /// ran zero assertions, and a handler that was never invoked ran none at all.
    /// The test passed in both cases. A request that was never sent must FAIL
    /// here, not skip the checks.
    private func capturedBody(file: StaticString = #filePath, line: UInt = #line) throws -> Data {
        XCTAssertEqual(
            MockURLProtocol.requestBodies.count, 1,
            "expected exactly one request body to have been sent",
            file: file, line: line
        )
        return try XCTUnwrap(
            MockURLProtocol.requestBodies.first,
            "No request body captured — the client sent nothing",
            file: file, line: line
        )
    }

    /// The captured body decoded as the single JSON object the handler decodes into.
    private func capturedObject(file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let data = try capturedBody(file: file, line: line)
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any],
            """
            /account/change-password body was not a JSON object: \
            \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")
            """,
            file: file, line: line
        )
    }

    // MARK: - Wire format

    /// Both keys the server reads must be on the wire in camelCase, carrying the
    /// values passed in. Under any other spelling `CurrentPassword` decodes as
    /// `""` and the request 400s before Firebase is ever consulted.
    func test_changePassword_emitsCamelCaseKeys_theServerReads() async throws {
        try await client.changePassword(
            currentPassword: currentPassword, newPassword: newPassword
        )

        XCTAssertEqual(
            MockURLProtocol.requestPaths.first, "/account/change-password",
            "the captured body must be the one that reached the change-password endpoint"
        )
        XCTAssertEqual(MockURLProtocol.requestMethods.first, "POST", "change-password is a POST")

        let body = try capturedObject()

        XCTAssertEqual(
            body["currentPassword"] as? String, currentPassword,
            """
            'currentPassword' must be on the wire with the password the user typed. The \
            server's body struct decodes strict camelCase; any other spelling leaves \
            CurrentPassword == "" and the request 400s with "currentPassword is required" \
            before the password is ever verified. Body keys: \
            \(body.keys.sorted().joined(separator: ", "))
            """
        )
        XCTAssertEqual(
            body["newPassword"] as? String, newPassword,
            """
            'newPassword' must be on the wire. It is the second validation gate \
            ("newPassword is required") and, once reached, the value Firebase is updated to. \
            Body keys: \(body.keys.sorted().joined(separator: ", "))
            """
        )
    }

    /// The other half of the pin: the snake_case spellings must be GONE.
    /// Asserting only that the camelCase keys exist would pass on an encoder that
    /// emitted BOTH spellings — the mutation that survives a presence-only test.
    func test_changePassword_emitsNoSnakeCaseKeys() async throws {
        try await client.changePassword(
            currentPassword: currentPassword, newPassword: newPassword
        )

        let body = try capturedObject()

        for key in ["current_password", "new_password"] {
            XCTAssertNil(
                body[key],
                """
                '\(key)' is on the wire — the shared `.convertToSnakeCase` encoder is back on \
                the change-password endpoint. The server reads camelCase only and rejects \
                every request. Body keys: \(body.keys.sorted().joined(separator: ", "))
                """
            )
        }
    }

    // MARK: - Status code mapping

    /// 200 OK — password changed successfully.
    func test_changePassword_success() async throws {
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200,
                httpVersion: nil, headerFields: nil
            )!
            let data = #"{"message":"password updated"}"#.data(using: .utf8)!
            return (data, response)
        }

        // Should not throw
        try await client.changePassword(
            currentPassword: currentPassword, newPassword: newPassword
        )

        // …and must not pass by having sent nothing at all.
        XCTAssertEqual(
            MockURLProtocol.requestPaths, ["/account/change-password"],
            "exactly one POST to /account/change-password must have been sent"
        )
    }

    /// 403 Forbidden — wrong current password.
    func test_changePassword_wrongCurrentPassword_throws403() async {
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 403,
                httpVersion: nil, headerFields: nil
            )!
            let data = #"{"error":"current password is incorrect"}"#.data(using: .utf8)!
            return (data, response)
        }

        do {
            try await client.changePassword(currentPassword: "wrongPass", newPassword: newPassword)
            XCTFail("Should have thrown for 403")
        } catch let error as YourPodsProError {
            XCTAssertEqual(error, .forbidden,
                           "403 should map to .forbidden — wrong current password")
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    /// 400 Bad Request — password too short.
    func test_changePassword_passwordTooShort_throws400() async {
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 400,
                httpVersion: nil, headerFields: nil
            )!
            let data = #"{"error":"password must be at least 6 characters"}"#.data(using: .utf8)!
            return (data, response)
        }

        do {
            try await client.changePassword(currentPassword: currentPassword, newPassword: "ab")
            XCTFail("Should have thrown for 400")
        } catch let error as YourPodsProError {
            XCTAssertEqual(error, .httpError(400),
                           "400 should map to .httpError(400)")
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    /// 401 Unauthorized — expired session token.
    func test_changePassword_expiredSession_throws401() async {
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 401,
                httpVersion: nil, headerFields: nil
            )!
            let data = #"{"error":"invalid or expired token"}"#.data(using: .utf8)!
            return (data, response)
        }

        do {
            try await client.changePassword(
                currentPassword: currentPassword, newPassword: newPassword
            )
            XCTFail("Should have thrown for 401")
        } catch let error as YourPodsProError {
            XCTAssertEqual(error, .unauthorized,
                           "401 should map to .unauthorized")
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    /// 500 Internal Server Error — server-side failure.
    func test_changePassword_serverError_throws500() async {
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 500,
                httpVersion: nil, headerFields: nil
            )!
            let data = #"{"error":"failed to update password"}"#.data(using: .utf8)!
            return (data, response)
        }

        do {
            try await client.changePassword(
                currentPassword: currentPassword, newPassword: newPassword
            )
            XCTFail("Should have thrown for 500")
        } catch let error as YourPodsProError {
            XCTAssertEqual(error, .serverError(500),
                           "500 should map to .serverError(500)")
        } catch {
            XCTFail("Unexpected error type: \(error)")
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
