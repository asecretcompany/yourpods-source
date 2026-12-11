import XCTest
@testable import YourPods

/// Wire-format pin for `POST /api/yourpods/groups/sync` and
/// `/groups/assignments/sync` (key casing).
///
/// Two defects, both push-only:
///
/// **1. Casing.** Both methods encoded their payload with the client's shared
/// `encoder`, whose `keyEncodingStrategy` is `.convertToSnakeCase`. Both
/// handlers decode strict **camelCase**:
///
/// ```go
/// type PodcastGroup struct {
///     ID        string  `json:"id"`
///     Name      string  `json:"name"`
///     SortOrder int     `json:"sortOrder"`
///     IconName  *string `json:"iconName"`
///     ColorHex  *string `json:"colorHex"`
/// }
///
/// type GroupAssignment struct {
///     PodcastURL string  `json:"podcastUrl"`
///     GroupID    *string `json:"groupId"`
/// }
/// ```
///
/// `id` and `name` have no camel hump and survived; everything else did not.
/// Go's `encoding/json` silently zero-fills unknown keys, so every pushed group
/// landed with `sort_order → SortOrder = 0`, `icon_name → IconName = nil`,
/// `color_hex → ColorHex = nil`. For assignments it is worse: `store.SyncGroupAssignments`
/// DELETEs the whole partition and then skips every row with `if a.GroupID == nil`,
/// so a single call with `group_id` on the wire wipes all server assignments and
/// inserts nothing.
///
/// Nobody noticed because `PodcastManager.applyServerGroups` opens with a
/// first-pull guard (`guard local.isEmpty else { return }`), so the device that
/// pushed the scrambled rows never pulls them back. The damage surfaces on a
/// *second* device's first pull, which adopts `sortOrder: 0` for every group and
/// loses every icon and colour — then persists that as its local truth.
///
/// **2. Missing `?profileName=` query.** Both handlers partition on
/// `db.CanonicalProfileName(r.URL.Query().Get("profileName"))`, and both POSTs
/// carried no query at all. `CanonicalProfileName` collapses `""`, `"yourpodssync"` and
/// `"yourpodspro"` to the same default partition, so
/// ordinary profiles were unharmed — but `syncGroups` is a full replace
/// (DELETE-then-INSERT for `user_id AND profile_name`), so a **forked** profile
/// deleted the *default* profile's server groups and overwrote them with the
/// fork's, while the fork's own partition — which `getGroups(profileName:)` reads
/// from, since the GET has always sent the query — never received the push.
/// Forking is reachable from the iOS UI (`ProfileSelectionView.swift:999` edits
/// the Sync Profile Name; `:1076` forks on the server; `:1095` persists it as
/// the `proProfileName` the orchestrator then passes to `syncGroups`).
///
/// The outer `profileName` key in a request body is read by nothing — both
/// handlers take the profile from the query string only. `syncGroups` still sends one; `syncGroupAssignments` does not.
///
/// These tests drive the REAL `syncGroups` / `syncGroupAssignments` through a
/// stubbed `URLProtocol` and inspect the bytes and URL on the wire. A test that
/// re-encodes `ProGroup` with its own `JSONEncoder` can never see this bug —
/// that anti-pattern is what let this and two sibling casing defects all ship.
@MainActor
final class ProGroupsWireFormatTests: XCTestCase {

    // MARK: - Mock URLProtocol (records URL/method/body before dispatching)

    /// Recording happens before any response is produced and regardless of
    /// whether a handler is set, so assertions can live *after* the `await` in
    /// the test body rather than inside a closure that may never be invoked.
    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestURLs: [URL] = []
        nonisolated(unsafe) static var requestMethods: [String] = []
        nonisolated(unsafe) static var requestBodies: [Data] = []
        /// Configurable per-test — defaults preserve every existing test's
        /// "200 with an empty body" expectations. The groups-sync wire-contract tests
        /// override these to drive the 409 branches and the success `groupsVersion`.
        nonisolated(unsafe) static var stubStatusCode = 200
        nonisolated(unsafe) static var stubResponseBody = Data()

        static func reset() {
            requestURLs = []
            requestMethods = []
            requestBodies = []
            stubStatusCode = 200
            stubResponseBody = Data()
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
                url: request.url!, statusCode: Self.stubStatusCode, httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.stubResponseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var session: URLSession!
    private var client: YourPodsProClient!

    // MARK: - Fixtures

    private static let groupsPath = "/api/yourpods/groups/sync"
    private static let assignmentsPath = "/api/yourpods/groups/assignments/sync"

    /// A group whose every optional field is populated — the fields
    /// `.convertToSnakeCase` destroyed are exactly the ones that must be present.
    private let group = ProGroup(
        id: "5C7B0E9A-1111-4222-8333-444455556666",
        name: "Tech",
        sortOrder: 3,
        iconName: "cpu",
        colorHex: "#FF8800"
    )

    private let assignment = ProGroupAssignment(
        podcastUrl: "https://feeds.example.com/podcast.xml",
        groupId: "5C7B0E9A-1111-4222-8333-444455556666"
    )

    /// Profile names the query param has to carry, paired with the exact
    /// percent-encoded form the client must produce.
    ///
    /// The forked names are the point: a fork is the only case where the missing
    /// query param changed which partition the server wrote to.
    ///
    /// The last two rows are a follow-up defect, the same bug one layer
    /// down: having *added* the query param, the client encoded it with
    /// `.urlQueryAllowed` — the set of characters legal anywhere in a query
    /// string, which necessarily includes the separators. `&` went on the wire
    /// raw, so `Work & Home` arrived as `Work ` and a leading `&` arrived as
    /// `""` — back to the default partition this full replace then deletes.
    /// `ProfileNameQueryEncodingTests` covers all six `?profileName=` call
    /// sites; these two rows keep the *destructive* pair pinned in the file
    /// that explains why they are destructive.
    private static let profileNameCases: [(name: String, encoded: String, why: String)] = [
        ("yourpodssync", "yourpodssync",
         "the shipped default — canonicalises to the same partition either way"),
        ("yourpodspro", "yourpodspro",
         "the Pro-branded name — also canonicalises to the default partition"),
        ("my-fork", "my-fork",
         "a genuinely forked profile: the case where the missing query param wrote to the WRONG partition"),
        ("team fork", "team%20fork",
         "a fork name with a space — must be percent-encoded, not sent raw"),
        ("team#2", "team%232",
         "a fork name with '#', which unencoded would truncate the URL into a fragment"),
        ("Work & Home", "Work%20%26%20Home",
         "'&' opens the next query parameter: unencoded the server reads profileName='Work ' and this full replace erases a partition nobody can address"),
        ("&shared", "%26shared",
         "a LEADING '&' leaves profileName empty, CanonicalProfileName maps '' to the DEFAULT partition, and the DELETE-then-INSERT wipes the default profile's groups"),
    ]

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
    /// Count-checked and hard-unwrapped on purpose: a request that was never sent
    /// must FAIL here, not silently skip every assertion after it. The `if let
    /// body { … }` shape this replaces let `ChangePasswordTests` pass while zero
    /// requests were dispatched.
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

    /// The single captured request URL.
    private func capturedURL(file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        XCTAssertEqual(
            MockURLProtocol.requestURLs.count, 1,
            "expected exactly one request to have been sent",
            file: file, line: line
        )
        return try XCTUnwrap(
            MockURLProtocol.requestURLs.first, "No request URL captured",
            file: file, line: line
        )
    }

    /// The rows under `key` in the captured body's `{profileName, <key>: [...]}`
    /// wrapper — the shape both handlers fall back to after the bare-array attempt.
    private func capturedRows(
        underKey key: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> [[String: Any]] {
        let data = try capturedBody(file: file, line: line)
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any],
            """
            body was not a JSON object: \
            \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")
            """,
            file: file, line: line
        )
        return try XCTUnwrap(
            object[key] as? [[String: Any]],
            """
            body has no '\(key)' array of objects — top-level keys: \
            \(object.keys.sorted().joined(separator: ", ")). Body: \
            \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")
            """,
            file: file, line: line
        )
    }

    /// Asserts the request went to `path` by POST and carried
    /// `?profileName=<encoded>` — the only thing either handler partitions on.
    private func assertProfilePartition(
        path: String,
        encoded: String,
        decoded: String,
        why: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let url = try capturedURL(file: file, line: line)
        XCTAssertEqual(url.path, path, "wrong endpoint", file: file, line: line)
        XCTAssertEqual(
            MockURLProtocol.requestMethods.first, "POST",
            "both sync endpoints are POST", file: file, line: line
        )

        let components = try XCTUnwrap(
            URLComponents(url: url, resolvingAgainstBaseURL: false),
            "could not parse \(url.absoluteString)", file: file, line: line
        )
        XCTAssertEqual(
            components.percentEncodedQuery, "profileName=\(encoded)",
            """
            '\(path)' must carry ?profileName=\(encoded) — \(why). The handler reads \
            db.CanonicalProfileName(r.URL.Query().Get("profileName")); with no query it \
            sees "" and writes the DEFAULT partition, and because the sync is a full \
            DELETE-then-INSERT that destroys the default profile's rows. \
            Sent: \(url.absoluteString)
            """,
            file: file, line: line
        )
        XCTAssertEqual(
            components.queryItems?.first(where: { $0.name == "profileName" })?.value, decoded,
            "the query param must decode back to the profile name passed in",
            file: file, line: line
        )
    }

    // MARK: - syncGroups: casing

    /// Every field the server reads must be on the wire in camelCase, carrying
    /// the value passed in. `sortOrder`, `iconName` and `colorHex` are the three
    /// `.convertToSnakeCase` mangled; `id` and `name` survived it and are pinned
    /// so a future encoder change cannot break them either.
    func test_syncGroups_emitsCamelCaseKeys_theServerReads() async throws {
        try await client.syncGroups(profileName: "yourpodssync", groups: [group], baseVersion: nil, allowEmpty: false)

        let row = try XCTUnwrap(try capturedRows(underKey: "groups").first, "expected one group row")
        let keys = row.keys.sorted().joined(separator: ", ")

        XCTAssertEqual(row["id"] as? String, group.id, "'id' must be on the wire. Row keys: \(keys)")
        XCTAssertEqual(row["name"] as? String, group.name, "'name' must be on the wire. Row keys: \(keys)")
        XCTAssertEqual(
            row["sortOrder"] as? Int, group.sortOrder,
            """
            'sortOrder' must be on the wire. db.PodcastGroup decodes json:"sortOrder"; under \
            any other spelling Go zero-fills SortOrder to 0 and every group on the server \
            sorts identically. Row keys: \(keys)
            """
        )
        XCTAssertEqual(
            row["iconName"] as? String, group.iconName,
            """
            'iconName' must be on the wire. db.PodcastGroup decodes json:"iconName" into a \
            *string; under any other spelling it stores NULL and the folder loses its icon \
            on every other device. Row keys: \(keys)
            """
        )
        XCTAssertEqual(
            row["colorHex"] as? String, group.colorHex,
            """
            'colorHex' must be on the wire. Same as iconName — the wrong spelling stores \
            NULL and the folder loses its colour. Row keys: \(keys)
            """
        )
    }

    /// The other half of the pin: the snake_case spellings must be GONE.
    /// A presence-only test passes on an encoder that emits BOTH spellings, and
    /// that is precisely the mutation reviewers have used against the sibling wire suites.
    func test_syncGroups_emitsNoSnakeCaseKeys() async throws {
        try await client.syncGroups(profileName: "yourpodssync", groups: [group], baseVersion: nil, allowEmpty: false)

        let row = try XCTUnwrap(try capturedRows(underKey: "groups").first, "expected one group row")

        for key in ["sort_order", "icon_name", "color_hex"] {
            XCTAssertNil(
                row[key],
                """
                '\(key)' is on the wire — the shared `.convertToSnakeCase` encoder is back on \
                /groups/sync. The server reads camelCase only and zero-fills everything else. \
                Row keys: \(row.keys.sorted().joined(separator: ", "))
                """
            )
        }
    }

    /// Shape pin: one row per group, each carrying its own fields. The handler
    /// re-inserts the array verbatim after deleting the partition, so a collapsed
    /// or reordered batch is data loss.
    func test_syncGroups_sendsOneRowPerGroup_eachWithItsOwnSortOrder() async throws {
        let groups = (0..<3).map { index in
            ProGroup(
                id: "group-\(index)",
                name: "Group \(index)",
                sortOrder: index * 10,
                iconName: "icon-\(index)",
                colorHex: "#00000\(index)"
            )
        }

        try await client.syncGroups(profileName: "yourpodssync", groups: groups, baseVersion: nil, allowEmpty: false)

        let rows = try capturedRows(underKey: "groups")
        XCTAssertEqual(rows.count, groups.count, "one row per group")
        for (index, expected) in groups.enumerated() {
            XCTAssertEqual(rows[index]["id"] as? String, expected.id, "row \(index) id")
            XCTAssertEqual(
                rows[index]["sortOrder"] as? Int, expected.sortOrder,
                "row \(index) must carry its own sortOrder — the server stores it verbatim"
            )
        }
    }

    // MARK: - syncGroups: profile partition

    /// The query param is the ONLY thing the handler partitions on. Table-driven
    /// over the default names (harmless either way) and forked names (where the
    /// missing param destroyed the default profile's groups).
    func test_syncGroups_sendsPercentEncodedProfileNameQuery() async throws {
        for testCase in Self.profileNameCases {
            MockURLProtocol.reset()

            try await client.syncGroups(profileName: testCase.name, groups: [group], baseVersion: nil, allowEmpty: false)

            try assertProfilePartition(
                path: Self.groupsPath,
                encoded: testCase.encoded,
                decoded: testCase.name,
                why: testCase.why
            )
        }
    }

    // MARK: - syncGroups: {groups, baseVersion, allowEmpty} wire contract
    //
    // These drive the REAL `YourPodsProClient.syncGroups` through the stubbed
    // transport and assert on the ENCODED BYTES — never against a spy's recorded
    // parameter, which can pass even when nothing was actually put on the wire.

    /// A non-nil `baseVersion` must be on the wire as a bare JSON number under
    /// the exact key the server reads.
    func test_syncGroups_encodesBaseVersion_whenProvided() async throws {
        try await client.syncGroups(profileName: "yourpodssync", groups: [group], baseVersion: 42, allowEmpty: false)

        let data = try capturedBody()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(
            object["baseVersion"] as? Int64, 42,
            "baseVersion must be on the wire as a bare number under this exact key. Body: \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")"
        )
    }

    /// `baseVersion: nil` (the legacy/versionless push) must OMIT the key
    /// entirely, not send it as JSON `null` — the contract says "omit for
    /// legacy/versionless", and Optional's synthesized encoding already does
    /// this, but that is exactly the kind of behavior a future refactor could
    /// silently change without a compile error.
    func test_syncGroups_omitsBaseVersion_whenNil() async throws {
        try await client.syncGroups(profileName: "yourpodssync", groups: [group], baseVersion: nil, allowEmpty: false)

        let data = try capturedBody()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(
            object["baseVersion"],
            "baseVersion must be OMITTED (not sent as null) when this device has no known version. Body: \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")"
        )
    }

    /// `allowEmpty` is always sent explicitly — table-driven over both literal
    /// values, since a presence-only check can't catch an encoder that always
    /// emits `true` or always emits `false`.
    func test_syncGroups_encodesAllowEmpty_explicitlyTrueAndFalse() async throws {
        for value in [true, false] {
            MockURLProtocol.reset()
            try await client.syncGroups(profileName: "yourpodssync", groups: [group], baseVersion: nil, allowEmpty: value)

            let data = try capturedBody()
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(
                object["allowEmpty"] as? Bool, value,
                "allowEmpty must be sent as the literal \(value) the caller passed. Body: \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")"
            )
        }
    }

    /// 200 success body `{"message":"synced","count":3,"groupsVersion":8}` — the
    /// version must come back out so the next push can carry it as `baseVersion`.
    func test_syncGroups_decodesGroupsVersionFromSuccessBody() async throws {
        MockURLProtocol.stubResponseBody = Data(#"{"message":"synced","count":1,"groupsVersion":8}"#.utf8)

        let outcome = try await client.syncGroups(profileName: "yourpodssync", groups: [group], baseVersion: nil, allowEmpty: false)

        XCTAssertEqual(outcome, .success(groupsVersion: 8))
    }

    /// A 200 with a body this build can't parse (older/newer server) must still
    /// read as success — the version is simply unknown, not an error.
    func test_syncGroups_toleratesUnparsableSuccessBody() async throws {
        MockURLProtocol.stubResponseBody = Data()

        let outcome = try await client.syncGroups(profileName: "yourpodssync", groups: [group], baseVersion: nil, allowEmpty: false)

        XCTAssertEqual(outcome, .success(groupsVersion: nil))
    }

    /// 409 `{"code":"version_conflict","groupsVersion":9,"groups":[...]}` must
    /// come back as `.versionConflict` carrying the server's CURRENT groups — the
    /// contract is explicit that a second GET must not be issued for the same data.
    func test_syncGroups_decodesVersionConflict_carriesServerGroupsForReMerge() async throws {
        MockURLProtocol.stubStatusCode = 409
        MockURLProtocol.stubResponseBody = Data("""
        {"error":"version conflict","code":"version_conflict","groupsVersion":9,"groups":[\
        {"id":"aaa","name":"News","sortOrder":0,"iconName":null,"colorHex":null}]}
        """.utf8)

        let outcome = try await client.syncGroups(profileName: "yourpodssync", groups: [group], baseVersion: 7, allowEmpty: false)

        XCTAssertEqual(outcome, .versionConflict(
            groupsVersion: 9,
            serverGroups: [ProGroup(id: "aaa", name: "News", sortOrder: 0, iconName: nil, colorHex: nil)]
        ))
    }

    /// A `version_conflict` whose `groups` is empty, null or absent is still that conflict, never an unknown 409 thrown as
    /// `.conflict` (which repeated the same 409 every sync). Whether it is a read is the caller's decision: only a non-empty
    /// list is one, and the caller confirms anything else with a `GET /groups`.
    func test_syncGroups_versionConflictWithAnEmptyNullOrAbsentList_isStillAVersionConflict() async throws {
        let rows: [(body: String, expected: [ProGroup]?)] = [
            (#"{"error":"version conflict","code":"version_conflict","groupsVersion":9,"groups":[]}"#, []),
            (#"{"error":"version conflict","code":"version_conflict","groupsVersion":9,"groups":null}"#, nil),
            (#"{"error":"version conflict","code":"version_conflict","groupsVersion":9}"#, nil),
        ]
        for row in rows {
            MockURLProtocol.stubStatusCode = 409
            MockURLProtocol.stubResponseBody = Data(row.body.utf8)
            do {
                let outcome = try await client.syncGroups(profileName: "yourpodssync", groups: [group], baseVersion: 7,
                                                          allowEmpty: false)
                XCTAssertEqual(outcome, .versionConflict(groupsVersion: 9, serverGroups: row.expected), row.body)
            } catch {
                XCTFail("\(row.body): a version_conflict must not throw (\(error))")
            }
        }
    }

    /// 409 `{"code":"empty_replace_refused","groupsVersion":7,"count":4}` must
    /// come back as `.emptyReplaceRefused` — never thrown as a generic conflict,
    /// or the caller loses the `count` it needs to decide whether to pull.
    func test_syncGroups_decodesEmptyReplaceRefused() async throws {
        MockURLProtocol.stubStatusCode = 409
        MockURLProtocol.stubResponseBody = Data(#"{"error":"refused empty replace","code":"empty_replace_refused","groupsVersion":7,"count":4}"#.utf8)

        let outcome = try await client.syncGroups(profileName: "yourpodssync", groups: [], baseVersion: 7, allowEmpty: false)

        XCTAssertEqual(outcome, .emptyReplaceRefused(groupsVersion: 7, count: 4))
    }

    /// A 409 that doesn't match either known `code` must still classify as a
    /// generic conflict through the shared error path — never silently drop the
    /// failure.
    func test_syncGroups_unrecognized409_throwsGenericConflict() async throws {
        MockURLProtocol.stubStatusCode = 409
        MockURLProtocol.stubResponseBody = Data(#"{"error":"something else","code":"some_future_code"}"#.utf8)

        do {
            _ = try await client.syncGroups(profileName: "yourpodssync", groups: [group], baseVersion: nil, allowEmpty: false)
            XCTFail("An unrecognized 409 must throw, not silently succeed")
        } catch let error as YourPodsProError {
            XCTAssertEqual(error, .conflict)
        }
    }

    // MARK: - syncGroupAssignments: casing

    /// `podcastUrl` and `groupId` are the whole record. With `group_id` on the
    /// wire every `GroupID` decodes nil, `store.SyncGroupAssignments` skips every
    /// row on `if a.GroupID == nil { continue }` — and the DELETE that opened the
    /// transaction stands. One call wipes all server assignments.
    func test_syncGroupAssignments_emitsCamelCaseKeys_theServerReads() async throws {
        _ = try await client.syncGroupAssignments(profileName: "yourpodssync", assignments: [assignment], baseVersion: 0, allowEmpty: false)

        let row = try XCTUnwrap(
            try capturedRows(underKey: "assignments").first, "expected one assignment row"
        )
        let keys = row.keys.sorted().joined(separator: ", ")

        XCTAssertEqual(
            row["podcastUrl"] as? String, assignment.podcastUrl,
            """
            'podcastUrl' must be on the wire. db.GroupAssignment decodes json:"podcastUrl"; \
            any other spelling stores an empty podcast URL. Row keys: \(keys)
            """
        )
        XCTAssertEqual(
            row["groupId"] as? String, assignment.groupId,
            """
            'groupId' must be on the wire. db.GroupAssignment decodes json:"groupId" into a \
            *string; under any other spelling GroupID is nil, the insert loop skips the row, \
            and the transaction's opening DELETE wipes the partition. Row keys: \(keys)
            """
        )
    }

    /// Absence half of the assignments pin — catches an encoder emitting both spellings.
    func test_syncGroupAssignments_emitsNoSnakeCaseKeys() async throws {
        _ = try await client.syncGroupAssignments(profileName: "yourpodssync", assignments: [assignment], baseVersion: 3, allowEmpty: true)

        let row = try XCTUnwrap(
            try capturedRows(underKey: "assignments").first, "expected one assignment row"
        )
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: try capturedBody()) as? [String: Any])

        for key in ["podcast_url", "group_id"] {
            XCTAssertNil(
                row[key],
                """
                '\(key)' is on the wire — the shared `.convertToSnakeCase` encoder is back on \
                /groups/assignments/sync. Every GroupID decodes nil, the insert loop skips \
                every row, and the opening DELETE wipes the partition. \
                Row keys: \(row.keys.sorted().joined(separator: ", "))
                """
            )
        }
        for key in ["base_version", "allow_empty"] {
            XCTAssertNil(object[key], "'\(key)' is on the wire: the handler reads only the camelCase key and would ignore it")
        }
    }

    /// Shape pin: one row per assignment, each with its own pair.
    func test_syncGroupAssignments_sendsOneRowPerAssignment() async throws {
        let assignments = (0..<3).map { index in
            ProGroupAssignment(
                podcastUrl: "https://feeds.example.com/\(index).xml",
                groupId: "group-\(index)"
            )
        }

        _ = try await client.syncGroupAssignments(profileName: "yourpodssync", assignments: assignments, baseVersion: 0, allowEmpty: false)

        let rows = try capturedRows(underKey: "assignments")
        XCTAssertEqual(rows.count, assignments.count, "one row per assignment")
        for (index, expected) in assignments.enumerated() {
            XCTAssertEqual(rows[index]["podcastUrl"] as? String, expected.podcastUrl, "row \(index) podcastUrl")
            XCTAssertEqual(rows[index]["groupId"] as? String, expected.groupId, "row \(index) groupId")
        }
    }

    // MARK: - syncGroupAssignments: {assignments, baseVersion, allowEmpty}

    /// The body is `{assignments, baseVersion}` plus `allowEmpty: true` only when a person asked for the empty replace
    /// (client rule 2): `allowEmpty: false` is the server's default and is never sent. The profile travels in the query
    /// string, not the body, and no snake_case twin is sent.
    func test_syncGroupAssignments_sendsBaseVersionAndAllowEmpty_inCamelCase() async throws {
        let rows: [(baseVersion: Int64, allowEmpty: Bool, expectedKeys: [String])] = [
            (0, false, ["assignments", "baseVersion"]),
            (42, false, ["assignments", "baseVersion"]),
            (7, true, ["allowEmpty", "assignments", "baseVersion"]),
        ]
        for row in rows {
            MockURLProtocol.reset()

            _ = try await client.syncGroupAssignments(profileName: "yourpodssync", assignments: [assignment],
                                                      baseVersion: row.baseVersion, allowEmpty: row.allowEmpty)

            let data = try capturedBody()
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(object.keys.sorted(), row.expectedKeys,
                           "baseVersion \(row.baseVersion), allowEmpty \(row.allowEmpty): \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")")
            XCTAssertEqual(object["baseVersion"] as? Int64, row.baseVersion)
            if row.allowEmpty { XCTAssertEqual(object["allowEmpty"] as? Bool, true) }
        }
    }

    // The server's `groups-assignments-sync-request.json` is held against the real client by `GroupsFixtureTests`
    // (`test_syncGroupAssignments_encodesTheFixturesCanonical` and `…_ungroupLast_encodesTheFixturesCanonicalUngroupLast`), which
    // also checks the method, path and query and compares by JSON type. A test here compared the same two bodies with
    // `NSDictionary.isEqual`, which reads `true` as `1`, and was retired in its favour (carry 47).

    /// Both ends of the protocol: the witness a `some GroupsSyncCapable` caller reaches is the real method, not a
    /// default conformance that sends nothing.
    func test_syncGroupAssignments_throughTheProtocolWitness_reachesTheWire() async throws {
        func push(through capable: some GroupsSyncCapable) async throws -> GroupAssignmentsSyncOutcome {
            try await capable.syncGroupAssignments(profileName: "yourpodssync", assignments: [assignment], baseVersion: 5, allowEmpty: false)
        }
        func pull(through capable: some GroupsSyncCapable) async throws -> ProGroupAssignmentsResponse? {
            try await capable.getGroupAssignments(profileName: "yourpodssync")
        }

        MockURLProtocol.stubResponseBody = Data(#"{"message":"synced","count":1,"assignmentsVersion":6}"#.utf8)
        let outcome = try await push(through: client)
        XCTAssertEqual(outcome, .success(assignmentsVersion: 6))
        XCTAssertEqual(try capturedURL().path, Self.assignmentsPath)

        MockURLProtocol.reset()
        MockURLProtocol.stubResponseBody = Data(#"{"profileName":"yourpodssync","assignments":[],"assignmentsVersion":6}"#.utf8)
        let pulled = try await pull(through: client)
        XCTAssertEqual(pulled?.assignmentsVersion, 6)
        XCTAssertEqual(MockURLProtocol.requestURLs.last?.path, "/api/yourpods/groups/assignments")
    }

    func test_getGroupAssignments_decodesAssignmentsVersion() async throws {
        let rows: [(name: String, body: String, version: Int64?, count: Int)] = [
            ("a body with a version",
             #"{"profileName":"yourpodssync","assignments":[{"podcastUrl":"https://feeds.example.com/a.xml","groupId":"g1"},{"podcastUrl":"https://feeds.example.com/b.xml","groupId":null}],"assignmentsVersion":12,"timestamp":"2026-10-23T00:00:00Z"}"#,
             12, 2),
            ("a body that predates the version",
             #"{"profileName":"yourpodssync","assignments":[],"timestamp":"2026-10-23T00:00:00Z"}"#,
             nil, 0),
        ]
        for row in rows {
            MockURLProtocol.reset()
            MockURLProtocol.stubResponseBody = Data(row.body.utf8)

            let response = try await client.getGroupAssignments(profileName: "yourpodssync")

            XCTAssertEqual(response?.assignmentsVersion, row.version, row.name)
            XCTAssertEqual(response?.assignments.count, row.count, row.name)
        }
    }

    /// 200 `{"message":"synced","count":1,"assignmentsVersion":8}`: the version must come back so the next push can echo it.
    func test_syncGroupAssignments_decodesAssignmentsVersionFromSuccessBody() async throws {
        let rows: [(name: String, body: String, expected: Int64?)] = [
            ("the server's body", #"{"message":"synced","count":1,"assignmentsVersion":8}"#, 8),
            ("a body this build cannot parse", "", nil),
        ]
        for row in rows {
            MockURLProtocol.reset()
            MockURLProtocol.stubResponseBody = Data(row.body.utf8)

            let outcome = try await client.syncGroupAssignments(profileName: "yourpodssync", assignments: [assignment], baseVersion: 7, allowEmpty: false)

            XCTAssertEqual(outcome, .success(assignmentsVersion: row.expected), row.name)
        }
    }

    /// 409 `{"code":"version_conflict","assignmentsVersion":9,"assignments":[...]}` comes back as an outcome carrying the
    /// server's CURRENT rows, so the caller re-merges without a second GET.
    func test_syncGroupAssignments_409VersionConflict_returnsTheBodysAssignments() async throws {
        MockURLProtocol.stubStatusCode = 409
        MockURLProtocol.stubResponseBody = Data("""
        {"error":"version conflict","code":"version_conflict","assignmentsVersion":9,"assignments":[\
        {"podcastUrl":"https://feeds.example.com/a.xml","groupId":"g1"}]}
        """.utf8)

        let outcome = try await client.syncGroupAssignments(profileName: "yourpodssync", assignments: [assignment], baseVersion: 7, allowEmpty: false)

        XCTAssertEqual(outcome, .versionConflict(
            assignmentsVersion: 9,
            serverAssignments: [ProGroupAssignment(podcastUrl: "https://feeds.example.com/a.xml", groupId: "g1")]
        ))
    }

    /// 409 `{"code":"empty_replace_refused","assignmentsVersion":7,"count":4}` is an answer, not a thrown conflict: the
    /// caller needs `count` to log what the guard protected.
    func test_syncGroupAssignments_409EmptyReplaceRefused_returnsTheCount() async throws {
        MockURLProtocol.stubStatusCode = 409
        MockURLProtocol.stubResponseBody = Data(#"{"error":"refused empty replace","code":"empty_replace_refused","assignmentsVersion":7,"count":4}"#.utf8)

        let outcome = try await client.syncGroupAssignments(profileName: "yourpodssync", assignments: [], baseVersion: 7, allowEmpty: false)

        XCTAssertEqual(outcome, .emptyReplaceRefused(assignmentsVersion: 7, count: 4))
    }

    /// A 409 whose code is neither known one goes through the shared classification, never guessed at.
    func test_syncGroupAssignments_unrecognized409_throwsGenericConflict() async throws {
        MockURLProtocol.stubStatusCode = 409
        MockURLProtocol.stubResponseBody = Data(#"{"error":"something else","code":"some_future_code"}"#.utf8)

        do {
            _ = try await client.syncGroupAssignments(profileName: "yourpodssync", assignments: [assignment], baseVersion: 7, allowEmpty: false)
            XCTFail("An unrecognized 409 must throw, not silently succeed")
        } catch let error as YourPodsProError {
            XCTAssertEqual(error, .conflict)
        }
    }

    /// A 402 is thrown (the caller records the verdict elsewhere), not read as an outcome.
    func test_syncGroupAssignments_402_throwsSubscriptionRequired() async throws {
        MockURLProtocol.stubStatusCode = 402
        MockURLProtocol.stubResponseBody = Data(#"{"error":"pro required"}"#.utf8)

        do {
            _ = try await client.syncGroupAssignments(profileName: "yourpodssync", assignments: [assignment], baseVersion: 7, allowEmpty: false)
            XCTFail("A 402 must throw")
        } catch let error as YourPodsProError {
            XCTAssertTrue(error.isSubscriptionRequired)
        }
    }

    /// The server caps this full replace at 1 MB and answers `400` over it. A full replace cannot be split, so the client
    /// sends nothing.
    func test_syncGroupAssignments_overOneMiB_isNotSent() async throws {
        let assignments = (0..<8_000).map { index in
            ProGroupAssignment(podcastUrl: "https://feeds.example.com/" + String(repeating: "x", count: 160) + "/\(index).xml",
                               groupId: "5C7B0E9A-1111-4222-8333-444455556666")
        }

        let outcome = try await client.syncGroupAssignments(profileName: "yourpodssync", assignments: assignments, baseVersion: 7, allowEmpty: false)

        guard case .notSentBodyTooLarge(let bytes) = outcome else {
            return XCTFail("expected .notSentBodyTooLarge, got \(outcome)")
        }
        XCTAssertGreaterThan(bytes, YourPodsProClient.groupAssignmentsMaxBodyBytes)
        XCTAssertEqual(MockURLProtocol.requestURLs.count, 0, "no request was made")
    }

    // MARK: - syncGroupAssignments: profile partition

    func test_syncGroupAssignments_sendsPercentEncodedProfileNameQuery() async throws {
        for testCase in Self.profileNameCases {
            MockURLProtocol.reset()

            _ = try await client.syncGroupAssignments(
                profileName: testCase.name, assignments: [assignment], baseVersion: 0, allowEmpty: false
            )

            try assertProfilePartition(
                path: Self.assignmentsPath,
                encoded: testCase.encoded,
                decoded: testCase.name,
                why: testCase.why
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
