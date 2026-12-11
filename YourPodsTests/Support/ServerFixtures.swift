// YourPodsTests/Support/ServerFixtures.swift
import Foundation
import os
import XCTest
@testable import YourPods

/// Loads the server's vendored request fixtures (`YourPodsTests/Fixtures/*.json`, copied from the
/// server's sync-contract fixtures) and compares what the real client sent with the body the server documents.
///
/// A fixture is hand-written by the server side from the contract, never a snapshot of what this app emits: asserting
/// against it is what catches a body the handler reads differently from how the client meant it (the snake_case
/// `/sync-conflicts/resolve` that was refused for three and a half months, with both suites green). Each file carries
/// the whole fixture (`endpoint`, `contract`, `note`, `canonical`, and where the endpoint also reads another spelling,
/// `legacySnake`), so a test picks the body its client is meant to produce: `expected` is whichever one that is.
/// Each fixture's `.provenance.json` names the server commit it was vendored from.
enum ServerFixtures {
    /// `YourPodsTests/Fixtures` in the source tree, found from this file's own path (`YourPodsTests/Support`). The tests run on
    /// the host's file system, as `RecentRowBaselineTests` already relies on, so every vendored file is readable here whether or
    /// not the last `xcodegen generate` bundled it.
    static let fixturesDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures", isDirectory: true)

    /// The bytes of fixture file `name` (without extension): what a test serves to the real client as a response. Read from the
    /// test bundle, and from `fixturesDirectory` when the bundle has no copy: a fixture added since the last `xcodegen generate`
    /// is not a bundle resource yet, and a file read from the source tree is the same vendored bytes.
    static func data(_ name: String) throws -> Data {
        if let url = Bundle(for: ServerFixturesBundleToken.self).url(forResource: name, withExtension: "json") {
            return try Data(contentsOf: url)
        }
        guard let sourceCopy = try? Data(contentsOf: fixturesDirectory.appendingPathComponent("\(name).json")) else {
            throw ServerFixtureError.missing(name)
        }
        return sourceCopy
    }

    /// The whole fixture file `name` (without extension) as a dictionary, read from the test bundle.
    static func object(_ name: String) throws -> [String: Any] {
        guard let parsed = try JSONSerialization.jsonObject(with: data(name)) as? [String: Any] else {
            throw ServerFixtureError.notAnObject(name)
        }
        return parsed
    }

    /// Asserts `sent` (a request body the real client encoded, parsed with `JSONSerialization`) carries exactly the keys of
    /// `expected` with equal values, key order aside. Values are compared by JSON type (`jsonValuesEqual`): a boolean is
    /// never a number.
    /// - Parameters:
    ///   - instantKeys: keys holding an RFC 3339 instant. They are compared as instants, because the client writes
    ///     fractional seconds and the fixture does not.
    ///   - allowedExtraKeys: keys `sent` may carry that `expected` does not (a key the handler ignores).
    ///   - allowedMissingKeys: keys `expected` has that `sent` may leave out.
    static func assertMatchesCanonical(
        _ sent: [String: Any], _ expected: [String: Any],
        instantKeys: Set<String> = [], allowedExtraKeys: Set<String> = [], allowedMissingKeys: Set<String> = [],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let extra = Set(sent.keys).subtracting(expected.keys).subtracting(allowedExtraKeys)
        let missing = Set(expected.keys).subtracting(sent.keys).subtracting(allowedMissingKeys)
        XCTAssertTrue(extra.isEmpty, "the client sent keys the fixture does not have: \(extra.sorted())", file: file, line: line)
        XCTAssertTrue(missing.isEmpty, "the client left out keys the fixture has: \(missing.sorted())", file: file, line: line)

        for key in Set(sent.keys).intersection(expected.keys).sorted() {
            guard let sentValue = sent[key], let expectedValue = expected[key] else { continue }
            if instantKeys.contains(key) {
                let sentInstant = (sentValue as? String).flatMap(instant)
                let expectedInstant = (expectedValue as? String).flatMap(instant)
                XCTAssertNotNil(sentInstant, "\(key): \(sentValue) is not an RFC 3339 instant", file: file, line: line)
                XCTAssertEqual(sentInstant, expectedInstant, "\(key): the same instant as the fixture's", file: file, line: line)
            } else {
                XCTAssertTrue(jsonValuesEqual(sentValue, expectedValue),
                              "\(key): sent \(sentValue), the fixture has \(expectedValue)", file: file, line: line)
            }
        }
    }

    /// Whether two parsed JSON values are the same value, with JSON's types held apart: a boolean never equals a number
    /// (`NSNumber.isEqual` reads `true` as `1` and `false` as `0`, and the server decodes a Go `bool` from a boolean only), a
    /// string never equals a number, and containers compare by key and by position, element by element, under the same rule.
    /// Numbers compare as numbers: JSON has one number type, so `1` and `1.0` are the same value.
    static func jsonValuesEqual(_ sent: Any, _ expected: Any) -> Bool {
        switch (sent, expected) {
        case (let sent as [String: Any], let expected as [String: Any]):
            return Set(sent.keys) == Set(expected.keys) && sent.allSatisfy { key, value in
                expected[key].map { jsonValuesEqual(value, $0) } ?? false
            }
        case (let sent as [Any], let expected as [Any]):
            return sent.count == expected.count && zip(sent, expected).allSatisfy { jsonValuesEqual($0, $1) }
        case (let sent as NSNumber, let expected as NSNumber):
            return isJSONBoolean(sent) == isJSONBoolean(expected) && sent.isEqual(expected)
        case (let sent as String, let expected as String):
            return sent == expected
        case (is NSNull, is NSNull):
            return true
        default:
            return false
        }
    }

    /// Whether a parsed JSON number is a JSON boolean (`true` / `false`), not a number.
    static func isJSONBoolean(_ value: NSNumber) -> Bool {
        CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
    }

    /// Why a request did not go where the fixture `name` says (`endpoint`: "METHOD /path" or "METHOD /path?query"), or nil
    /// when it did. `assertMatchesCanonical` compares bodies only, so a body that matched on the wrong route, or on the right
    /// route without the query the handler reads, would pass it. The query is held as a set of name/value items, so its
    /// order does not matter, and a query the fixture does not have is a mismatch too. A fixture with no `endpoint` (a response
    /// fixture) is a mismatch: asking it about one is a mistake in the test, not a pass.
    static func endpointMismatch(fixture name: String, method: String, path: String, query: String?) -> String? {
        guard let endpoint = (try? object(name))?["endpoint"] as? String else { return "\(name).json has no endpoint" }
        let parts = endpoint.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, let target = URLComponents(string: parts[1]) else { return "\(name).json endpoint is not 'METHOD /path': \(endpoint)" }
        func items(_ query: String?) -> [String] {
            guard let query, let components = URLComponents(string: "?\(query)") else { return [] }
            return (components.queryItems ?? []).map { "\($0.name)=\($0.value ?? "")" }.sorted()
        }
        var problems: [String] = []
        if parts[0] != method { problems.append("method \(method), the fixture has \(parts[0])") }
        if target.path != path { problems.append("path \(path), the fixture has \(target.path)") }
        if items(target.percentEncodedQuery) != items(query) {
            problems.append("query \(query ?? "(none)"), the fixture has \(target.percentEncodedQuery ?? "(none)")")
        }
        return problems.isEmpty ? nil : "sent to another endpoint than \(name).json's \(endpoint): " + problems.joined(separator: "; ")
    }

    private static func instant(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

/// A `URLProtocol` that records what the real client sends and answers every request with one canned response, so a test
/// can hold the request body the real client encoded against a server fixture (`ServerFixtures.assertMatchesCanonical`).
///
/// Install it with `session()` and call `reset(...)` in `setUp`: its state is process-wide, because `URLSession` builds the
/// protocol itself. The body is read from `httpBodyStream` as well as `httpBody`, because `URLSession` hands a request's
/// body to a protocol as a stream. A request that never happened is not an empty body: `sentBody` fails the test naming the
/// method that should have sent it (a signature that stopped witnessing `SyncClient` dispatches to the protocol's no-op
/// default and sends nothing, and the test must not pass for it).
final class CapturingURLProtocol: URLProtocol {
    /// One request the client sent.
    struct Request: Sendable {
        let method: String
        let path: String
        /// The URL's query as sent, or nil when it has none.
        let query: String?
        let body: Data
    }

    /// The answer when `reset` is given none: valid for every POST the fixture tests make (`ProQueueResponse.queue` is
    /// defaulted; the other calls ignore the body).
    static let defaultResponseBody = Data(#"{"queue":[],"version":1}"#.utf8)

    private struct State: Sendable {
        var requests: [Request] = []
        var statusCode = 200
        var responseBody = CapturingURLProtocol.defaultResponseBody
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    /// Forgets every recorded request and sets the answer the next requests get.
    static func reset(responseBody: Data = defaultResponseBody, statusCode: Int = 200) {
        state.withLock { $0 = State(requests: [], statusCode: statusCode, responseBody: responseBody) }
    }

    /// An ephemeral session whose every request goes through this protocol, for `YourPodsProClient(session:)`.
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CapturingURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    /// Every request recorded since the last `reset`, in order.
    static var requests: [Request] { state.withLock { $0.requests } }

    /// The body of request `index`; fails the test, naming `method`, when the client sent no such request.
    static func sentBody(_ index: Int = 0, from method: String,
                         file: StaticString = #filePath, line: UInt = #line) throws -> Data {
        let captured = requests
        return try XCTUnwrap(
            captured.indices.contains(index) ? captured[index].body : nil,
            "\(method) never reached the network (\(captured.count) request(s) captured): a signature that stopped witnessing SyncClient, or a client that returned before sending",
            file: file, line: line)
    }

    /// Fails the test unless request `index` went to the endpoint the fixture `name` documents (method, path and query:
    /// `ServerFixtures.endpointMismatch`), naming `method` when the client sent no such request.
    static func assertSentToFixtureEndpoint(_ name: String, _ index: Int = 0, from method: String,
                                            file: StaticString = #filePath, line: UInt = #line) throws {
        let captured = requests
        let request = try XCTUnwrap(
            captured.indices.contains(index) ? captured[index] : nil,
            "\(method) never reached the network (\(captured.count) request(s) captured)", file: file, line: line)
        if let mismatch = ServerFixtures.endpointMismatch(fixture: name, method: request.method, path: request.path, query: request.query) {
            XCTFail("\(method): \(mismatch)", file: file, line: line)
        }
    }

    /// Request `index`'s body as a JSON object.
    static func sentObject(_ index: Int = 0, from method: String,
                           file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let body = try sentBody(index, from: method, file: file, line: line)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any],
                             "\(method) did not send a JSON object", file: file, line: line)
    }

    /// Request `index`'s body as a JSON array of objects.
    static func sentArray(_ index: Int = 0, from method: String,
                          file: StaticString = #filePath, line: UInt = #line) throws -> [[String: Any]] {
        let body = try sentBody(index, from: method, file: file, line: line)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [[String: Any]],
                             "\(method) did not send a JSON array of objects", file: file, line: line)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let sent = Request(method: request.httpMethod ?? "", path: request.url?.path ?? "",
                           query: request.url?.query, body: Self.body(of: request))
        let answer = Self.state.withLock { state -> (Int, Data) in
            state.requests.append(sent)
            return (state.statusCode, state.responseBody)
        }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: answer.0, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.1)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

/// A fixture that cannot be loaded. The description names the file, so a failing test says which.
private enum ServerFixtureError: Error, CustomStringConvertible {
    case missing(String)
    case notAnObject(String)

    var description: String {
        switch self {
        case .missing(let name):
            return "\(name).json is in neither the test bundle nor YourPodsTests/Fixtures (vendor it from the server's sync-contract fixtures)"
        case .notAnObject(let name):
            return "\(name).json does not hold a JSON object at its top level"
        }
    }
}

private final class ServerFixturesBundleToken {}

/// An `AuthProvider` that is always signed in as `test@example.com` and hands out `"stub-token"` without
/// touching Firebase. Shared by the wire and orchestrator tests that build a real `YourPodsProClient`.
struct StubAuthProvider: AuthProvider {
    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { "test@example.com" }
    func signIn(email: String, password: String) async throws -> String { "stub-token" }
    func createUser(email: String, password: String) async throws -> String { "stub-token" }
    func getValidToken() async throws -> String { "stub-token" }
    func signOut() async {}
}
