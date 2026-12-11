import XCTest
import os
@testable import YourPods

/// The two group replaces, `POST /groups/sync` and `POST /groups/assignments/sync`,
/// against the server's own fixtures, `groups-sync-request.json` and `groups-assignments-sync-request.json`
/// (vendored byte for byte in `Fixtures/`, each with a `.provenance.json`).
///
/// Both handlers decode with `encoding/json` alone, so each body has one casing (camelCase) and `canonical` is the whole
/// body; nothing is allowed to differ from it except what is named below. The calls go through the real `YourPodsProClient`
/// held as `any GroupsSyncCapable`, the protocol that declares `syncGroups` and `syncGroupAssignments` and the one
/// `PodcastManager.syncGroupsPushThenPull` receives it as. `GroupsSyncCapable` has no default implementation of either
/// requirement, so a client whose signature drifted would not compile; what `GroupsWireRecorder`'s empty capture guards is a
/// client that returned before sending, and it fails the test rather than skipping it.
///
/// Not `CapturingURLProtocol` (the shared capture in `Support/ServerFixtures.swift`), which records the query too since
/// carry 36 but not the full URL or the headers: folding this recorder into it is carry 25, parked. Each fixture's `endpoint`
/// carries `?profileName=yourpodspro`, which these tests hold the client to.
///
/// `ServerFixtures.assertMatchesCanonical` compares by JSON type since carry 37, so a boolean never passes for the number
/// `isEqual` would have read it as. `baseVersion` and `allowEmpty` differ by exactly that, and each test still checks the
/// JSON type of the two directly, so a failure names the key.
@MainActor
final class GroupsFixtureTests: XCTestCase {

    // MARK: - Transport

    /// The profile each fixture's `endpoint` names in its query (`?profileName=yourpodspro`).
    private static let profile = "yourpodspro"

    private var client: (any GroupsSyncCapable)!

    override func setUp() async throws {
        try await super.setUp()
        GroupsWireRecorder.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GroupsWireRecorder.self]
        client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                   session: URLSession(configuration: configuration))
    }

    override func tearDown() async throws {
        GroupsWireRecorder.reset()
        client = nil
        try await super.tearDown()
    }

    // MARK: - Fixture access

    private func fixture(_ name: String) throws -> [String: Any] { try ServerFixtures.object(name) }

    /// The body the fixture `name` documents under `key` (`canonical`, or `canonicalUngroupLast`).
    private func body(_ name: String, _ key: String = "canonical") throws -> [String: Any] {
        try XCTUnwrap(fixture(name)[key] as? [String: Any], "\(name).json has no \(key) object")
    }

    private func rows(_ body: [String: Any], _ key: String) throws -> [[String: Any]] {
        try XCTUnwrap(body[key] as? [[String: Any]], "the fixture body has no \(key) array of objects")
    }

    private func string(_ row: [String: Any], _ key: String) throws -> String {
        try XCTUnwrap(row[key] as? String, "the fixture row has no string \(key)")
    }

    private func int64(_ body: [String: Any], _ key: String) throws -> Int64 {
        try XCTUnwrap((body[key] as? NSNumber)?.int64Value, "the fixture body has no number \(key)")
    }

    /// The fixture's `ProGroupAssignment` rows.
    private func assignments(_ canonical: [String: Any]) throws -> [ProGroupAssignment] {
        try rows(canonical, "assignments").map {
            ProGroupAssignment(podcastUrl: try string($0, "podcastUrl"), groupId: try string($0, "groupId"))
        }
    }

    /// The fixture's `ProGroup` rows; a `null` iconName or colorHex is a nil.
    private func groups(_ canonical: [String: Any]) throws -> [ProGroup] {
        try rows(canonical, "groups").map {
            ProGroup(id: try string($0, "id"), name: try string($0, "name"),
                     sortOrder: Int(truncating: try XCTUnwrap($0["sortOrder"] as? NSNumber, "the fixture group has no sortOrder")),
                     iconName: $0["iconName"] as? String, colorHex: $0["colorHex"] as? String)
        }
    }

    // MARK: - What was sent

    /// The one request the client sent and its body as a JSON object. An empty capture fails here, naming `method`.
    private func capture(from method: String, file: StaticString = #filePath, line: UInt = #line)
        throws -> (request: GroupsWireRecorder.Request, body: [String: Any]) {
        let requests = GroupsWireRecorder.requests
        let request = try XCTUnwrap(
            requests.first,
            "\(method) never reached the network: a signature that stopped witnessing GroupsSyncCapable, or a client that returned before sending",
            file: file, line: line)
        XCTAssertEqual(requests.count, 1, "\(method) sent more than one request", file: file, line: line)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                                   "\(method) did not send a JSON object", file: file, line: line)
        return (request, object)
    }

    /// The method, path and query the fixture's `endpoint` names ("POST /api/yourpods/groups/sync?profileName=yourpodspro")
    /// against what the real client sent. `assertMatchesCanonical` compares bodies only, so a body that matched on the wrong
    /// route, or on the right route without the profile in the query, would pass it. The query is held verbatim: both handlers
    /// read the profile from it (`db.CanonicalProfileName(r.URL.Query().Get("profileName"))`) and never from the body.
    private func assertSentToTheFixturesEndpoint(_ name: String, _ request: GroupsWireRecorder.Request,
                                                 file: StaticString = #filePath, line: UInt = #line) throws {
        let endpoint = try XCTUnwrap(fixture(name)["endpoint"] as? String, "\(name).json has no endpoint", file: file, line: line)
        let parts = endpoint.split(separator: " ", maxSplits: 1).map(String.init)
        XCTAssertEqual(parts.count, 2, "endpoint is 'METHOD /path?query': \(endpoint)", file: file, line: line)
        let target = try XCTUnwrap(URLComponents(string: parts.last ?? ""), "endpoint has no URL: \(endpoint)", file: file, line: line)
        let sentComponents = try XCTUnwrap(URLComponents(url: request.url, resolvingAgainstBaseURL: false), file: file, line: line)
        XCTAssertEqual(request.method, parts.first, "HTTP method", file: file, line: line)
        XCTAssertEqual(sentComponents.path, target.path, "path", file: file, line: line)
        XCTAssertEqual(sentComponents.query, target.query, "query", file: file, line: line)
        XCTAssertEqual(target.query, "profileName=\(Self.profile)", "the fixture names the profile this test sends",
                       file: file, line: line)
    }

    /// Compares `sent` with `expected` key by key: the scalars together, then the rows under `rowsKey` one by one against
    /// `expectedRows` (the fixture's rows, or the rows after a tolerance the caller names), so a failure names the row and key.
    private func assertBody(_ sent: [String: Any], matches expected: [String: Any], rowsKey: String, expectedRows: [[String: Any]],
                            allowedExtraKeys: Set<String> = [], file: StaticString = #filePath, line: UInt = #line) throws {
        let sentRows = try XCTUnwrap(sent[rowsKey] as? [[String: Any]], "the body has no \(rowsKey) array of objects: \(sent)",
                                     file: file, line: line)
        var sentScalars = sent
        var expectedScalars = expected
        sentScalars[rowsKey] = nil
        expectedScalars[rowsKey] = nil
        ServerFixtures.assertMatchesCanonical(sentScalars, expectedScalars, allowedExtraKeys: allowedExtraKeys, file: file, line: line)

        XCTAssertEqual(sentRows.count, expectedRows.count, "the number of \(rowsKey)", file: file, line: line)
        for (row, expectedRow) in zip(sentRows, expectedRows) {
            ServerFixtures.assertMatchesCanonical(row, expectedRow, file: file, line: line)
        }
    }

    /// Whether `value` is a JSON `true`/`false` as `JSONSerialization` parses it (a `CFBoolean`), not a number that is 0 or 1.
    private func isJSONBoolean(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return ServerFixtures.isJSONBoolean(number)
    }

    /// `baseVersion` is a JSON number: `0` and `1` are the values `isEqual` cannot tell from `false` and `true`.
    private func assertBaseVersion(_ body: [String: Any], is expected: Int64, file: StaticString = #filePath, line: UInt = #line) {
        let value = body["baseVersion"]
        XCTAssertFalse(isJSONBoolean(value), "baseVersion is a JSON number, not a boolean: \(String(describing: value))", file: file, line: line)
        XCTAssertEqual((value as? NSNumber)?.int64Value, expected, "baseVersion", file: file, line: line)
    }

    // MARK: - POST /groups/assignments/sync

    /// The server's example of a client's first push after pulling an empty partition, through the real client: both
    /// assignments, `baseVersion: 0`, and no `allowEmpty` key at all (the client sends it only when a person asked for it,
    /// as the server requires). Nothing is allowed to differ from `canonical`.
    func test_syncGroupAssignments_encodesTheFixturesCanonical() async throws {
        let name = "groups-assignments-sync-request"
        let canonical = try body(name)
        GroupsWireRecorder.reset(responseBody: Data(#"{"message":"synced","count":2,"assignmentsVersion":1}"#.utf8))

        let outcome = try await client.syncGroupAssignments(
            profileName: Self.profile, assignments: try assignments(canonical),
            baseVersion: try int64(canonical, "baseVersion"), allowEmpty: false)

        XCTAssertEqual(outcome, .success(assignmentsVersion: 1))
        let (request, sent) = try capture(from: "syncGroupAssignments(profileName:assignments:baseVersion:allowEmpty:)")
        try assertSentToTheFixturesEndpoint(name, request)
        try assertBody(sent, matches: canonical, rowsKey: "assignments", expectedRows: try rows(canonical, "assignments"))
        XCTAssertNil(sent["allowEmpty"], "a routine push carries no allowEmpty key")
        assertBaseVersion(sent, is: 0)
    }

    /// The push after a person ungroups the account's last grouped show: an empty `assignments`, `baseVersion: 1`, and
    /// `allowEmpty: true` as a JSON boolean. Nothing is allowed to differ from `canonicalUngroupLast`.
    func test_syncGroupAssignments_ungroupLast_encodesTheFixturesCanonicalUngroupLast() async throws {
        let name = "groups-assignments-sync-request"
        let canonical = try body(name, "canonicalUngroupLast")
        XCTAssertTrue(try rows(canonical, "assignments").isEmpty, "canonicalUngroupLast is the empty replace")
        XCTAssertTrue(isJSONBoolean(canonical["allowEmpty"]), "canonicalUngroupLast carries allowEmpty as a JSON boolean")
        XCTAssertEqual((canonical["allowEmpty"] as? NSNumber)?.boolValue, true, "canonicalUngroupLast carries allowEmpty: true")
        GroupsWireRecorder.reset(responseBody: Data(#"{"message":"synced","count":0,"assignmentsVersion":2}"#.utf8))

        let outcome = try await client.syncGroupAssignments(
            profileName: Self.profile, assignments: [],
            baseVersion: try int64(canonical, "baseVersion"), allowEmpty: true)

        XCTAssertEqual(outcome, .success(assignmentsVersion: 2))
        let (request, sent) = try capture(from: "syncGroupAssignments(profileName:assignments:baseVersion:allowEmpty:)")
        try assertSentToTheFixturesEndpoint(name, request)
        try assertBody(sent, matches: canonical, rowsKey: "assignments", expectedRows: [])
        XCTAssertTrue(isJSONBoolean(sent["allowEmpty"]), "allowEmpty is a JSON boolean, not a number: \(String(describing: sent["allowEmpty"]))")
        XCTAssertEqual((sent["allowEmpty"] as? NSNumber)?.boolValue, true)
        assertBaseVersion(sent, is: 1)
    }

    // MARK: - POST /groups/sync

    /// The server's example of the groups replace, through the real client: News carries an icon and a colour, Comedy carries
    /// neither, and `baseVersion` is `0`.
    ///
    /// Two differences from `canonical` are allowed, and no others.
    /// - **Extra keys `profileName` and `allowEmpty: false`** (the shipped body, which this test does not change). The
    ///   handler's wrapped form is `{groups, baseVersion, allowEmpty}` read with `encoding/json`: it takes the profile from the
    ///   query string, so `profileName` in the body is ignored, and `allowEmpty: false` is the Go zero value.
    /// - **A missing `iconName`/`colorHex` equals the fixture's `null`.** `ProGroup`'s synthesized encoding omits a nil
    ///   optional, and the server decodes both into optional strings, so an absent key and a
    ///   `null` both arrive as nil. Only those two keys, and only where the fixture says `null`: they are dropped from the
    ///   fixture's rows before the comparison, which stays exact for every other key.
    func test_syncGroups_encodesTheFixturesCanonical() async throws {
        let name = "groups-sync-request"
        let canonical = try body(name)
        let fixtureRows = try rows(canonical, "groups")
        XCTAssertEqual(fixtureRows.count, 2, "the fixture is one group with an icon and colour, and one with neither")
        GroupsWireRecorder.reset(responseBody: Data(#"{"message":"synced","count":2,"groupsVersion":1}"#.utf8))

        let outcome = try await client.syncGroups(
            profileName: Self.profile, groups: try groups(canonical),
            baseVersion: try int64(canonical, "baseVersion"), allowEmpty: false)

        XCTAssertEqual(outcome, .success(groupsVersion: 1))
        let (request, sent) = try capture(from: "syncGroups(profileName:groups:baseVersion:allowEmpty:)")
        try assertSentToTheFixturesEndpoint(name, request)
        try assertBody(sent, matches: canonical, rowsKey: "groups", expectedRows: fixtureRows.map(droppingNullIconNameAndColorHex),
                       allowedExtraKeys: ["profileName", "allowEmpty"])
        assertBaseVersion(sent, is: 0)
        // The two extras the handler ignores are still held to what they must be: the profile this test sent and a JSON `false`.
        if let profileName = sent["profileName"] {
            XCTAssertEqual(profileName as? String, Self.profile, "profileName")
        }
        if let allowEmpty = sent["allowEmpty"] {
            XCTAssertTrue(isJSONBoolean(allowEmpty), "allowEmpty is a JSON boolean, not a number: \(allowEmpty)")
            XCTAssertEqual((allowEmpty as? NSNumber)?.boolValue, false, "a routine push never asks for an empty replace")
        }
        for group in try rows(sent, "groups") {
            XCTAssertFalse(isJSONBoolean(group["sortOrder"]), "sortOrder is a JSON number: \(String(describing: group["sortOrder"]))")
        }
    }

    /// The one tolerance of `test_syncGroups_encodesTheFixturesCanonical`: a fixture group's `iconName` or `colorHex` that is
    /// `null` is dropped, because an absent key and a `null` are the same nil to the server's `*string` fields. Any other key
    /// stays, whatever its value.
    private func droppingNullIconNameAndColorHex(_ group: [String: Any]) -> [String: Any] {
        var group = group
        for key in ["iconName", "colorHex"] where group[key] is NSNull { group[key] = nil }
        return group
    }
}

/// A `URLProtocol` that records the method, full URL (query included) and body of every request the real client sends, and
/// answers each with one canned 200. Its state is process-wide because `URLSession` builds the protocol itself; call
/// `reset(...)` in `setUp`. The body is read from `httpBodyStream` as well as `httpBody`, because `URLSession` hands a
/// request's body to a protocol as a stream.
private final class GroupsWireRecorder: URLProtocol {
    struct Request: Sendable {
        let method: String
        let url: URL
        let body: Data
    }

    private struct State: Sendable {
        var requests: [Request] = []
        var responseBody = Data()
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    /// Forgets every recorded request and sets the body the next requests get.
    static func reset(responseBody: Data = Data()) {
        state.withLock { $0 = State(requests: [], responseBody: responseBody) }
    }

    /// Every request recorded since the last `reset`, in order.
    static var requests: [Request] { state.withLock { $0.requests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let sent = Request(method: request.httpMethod ?? "", url: url, body: Self.body(of: request))
        let answer = Self.state.withLock { state -> Data in
            state.requests.append(sent)
            return state.responseBody
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer)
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
