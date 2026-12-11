import CryptoKit
import XCTest
@testable import YourPods

/// The shared fixture helper's own contract (`Support/ServerFixtures.swift`). Every "canonical exactly" row in the fixture
/// wire tests is only as strict as the helper behind it, so the helper is tested directly.
final class ServerFixturesHelperTests: XCTestCase {

    private func json(_ text: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
    }

    // MARK: - JSON types compare strictly

    /// `NSNumber.isEqual` reads `true` as `1` and `false` as `0`. The server decodes `addToTop` and `accept` into a Go `bool`
    /// and answers 400 to a number, so a retyped field must not pass a "canonical exactly" row.
    func test_aBoolNeverEqualsANumber_andNumbersCompareAsNumbers() throws {
        let rows: [(sent: String, expected: String, equal: Bool)] = [
            ("true", "1", false), ("1", "true", false), ("false", "0", false), ("0", "false", false),
            ("true", "true", true), ("false", "false", true), ("true", "false", false),
            ("1", "1", true), ("1", "1.0", true), ("1.5", "1.5", true), ("1", "2", false), ("0", "0", true),
            (#""1""#, "1", false), (#""true""#, "true", false), ("null", "0", false), ("null", "null", true),
            (#""a""#, #""a""#, true), (#""a""#, #""b""#, false),
            // Inside containers, where `NSDictionary.isEqual` would be just as loose.
            (#"{"addToTop":true}"#, #"{"addToTop":1}"#, false), (#"{"addToTop":true}"#, #"{"addToTop":true}"#, true),
            (#"[true,1]"#, #"[1,1]"#, false), (#"[true,1]"#, #"[true,1]"#, true),
            (#"{"a":{"b":false}}"#, #"{"a":{"b":0}}"#, false),
            (#"{"a":1}"#, #"{"a":1,"b":2}"#, false), (#"[1,2]"#, #"[1,2,3]"#, false),
        ]
        for row in rows {
            XCTAssertEqual(ServerFixtures.jsonValuesEqual(try json(row.sent), try json(row.expected)), row.equal,
                           "\(row.sent) vs \(row.expected)")
        }
    }

    /// A retyped key makes the assertion helper fail, not just the pure comparison.
    func test_assertMatchesCanonical_isStrictAboutBooleans() throws {
        let sentAsNumber = try XCTUnwrap(json(#"{"addToTop":1}"#) as? [String: Any])
        let canonical = try XCTUnwrap(json(#"{"addToTop":true}"#) as? [String: Any])
        let expectation = XCTExpectedFailure.Options()
        expectation.isStrict = true
        XCTExpectFailure("a number where the fixture has a boolean is a wire mismatch", options: expectation) {
            ServerFixtures.assertMatchesCanonical(sentAsNumber, canonical)
        }
    }

    // MARK: - The endpoint is held to the fixture's

    func test_endpointMismatch_comparesMethodPathAndQuery() {
        let rows: [(name: String, method: String, path: String, query: String?, mismatch: Bool)] = [
            ("the same", "POST", "/api/yourpods/queue/sync", nil, false),
            ("another method", "PATCH", "/api/yourpods/queue/sync", nil, true),
            ("another path", "POST", "/api/yourpods/queue/add", nil, true),
            ("a query the fixture does not have", "POST", "/api/yourpods/queue/sync", "profileName=x", true),
        ]
        for row in rows {
            let mismatch = ServerFixtures.endpointMismatch(fixture: "queue-sync-request", method: row.method, path: row.path, query: row.query)
            XCTAssertEqual(mismatch != nil, row.mismatch, "\(row.name): \(mismatch ?? "no mismatch")")
        }
    }

    func test_endpointMismatch_holdsTheFixturesQuery() {
        let groups: [(name: String, query: String?, mismatch: Bool)] = [
            ("the same query", "profileName=yourpodspro", false),
            ("no query", nil, true),
            ("another profile", "profileName=other", true),
            ("an extra item", "profileName=yourpodspro&x=1", true),
        ]
        for row in groups {
            let mismatch = ServerFixtures.endpointMismatch(fixture: "groups-sync-request", method: "POST",
                                                           path: "/api/yourpods/groups/sync", query: row.query)
            XCTAssertEqual(mismatch != nil, row.mismatch, "\(row.name): \(mismatch ?? "no mismatch")")
        }
    }

    func test_endpointMismatch_aFixtureWithNoEndpoint_isAMismatch_notAPass() {
        // A response fixture has no `endpoint`; asking it about one is a mistake in the test, and says so.
        XCTAssertNotNil(ServerFixtures.endpointMismatch(fixture: "playback-recent-response", method: "GET", path: "/x", query: nil))
    }

    // MARK: - The vendored fixtures are the server's, byte for byte (MANIFEST.json, format 1)

    /// Every file under `YourPodsTests/Fixtures` that the server's `MANIFEST.json` lists has the byte count and SHA-256 the
    /// manifest records for it. The manifest is the server's, at a pinned commit, vendored
    /// next to the fixtures. A vendored copy edited, re-saved, line-ending-converted or corrupted on this side fails here, and
    /// so do files and a manifest taken from different commits. It cannot see a fixture that changed on the server after the
    /// pinned commit: that is a comparison of this manifest with the server's current one.
    ///
    /// It fails rather than passes when the manifest cannot be read, is not format 1, or lists no file that is vendored here
    /// (`VendoredFixtures.check`; the next test pins that). It also names the fixtures other tests here lean on, so dropping one
    /// from the vendored set, or from the manifest, is a failure too.
    func test_everyVendoredFixtureTheManifestListsMatchesItsBytesAndHash() {
        let directory = ServerFixtures.fixturesDirectory
        let result = VendoredFixtures.check(manifest: try? Data(contentsOf: directory.appendingPathComponent("MANIFEST.json")),
                                            directory: directory)

        XCTAssertEqual(result.problems, [], "re-vendor the fixture from the server's fixtures folder at the pinned commit")
        let relied: Set<String> = [
            "playback-sync-request.json", "playback-sync-request-position-absent.json",
            "playback-sync-request-stamped-stop.json", "playback-sync-request-positionless-claim.json",
            "playback-sync-response.json", "playback-current-response.json", "queue-sync-response.json",
        ]
        XCTAssertEqual(relied.subtracting(result.compared), [], "fixtures the wire tests read that the manifest pin did not check")
    }

    /// The check's own contract, on a scratch folder: each way a vendored copy can drift is reported, and each way the check
    /// could pass without having checked anything is a problem. (Demonstrated on a real vendored file too, by flipping one
    /// byte of it locally: the test above fails naming it.)
    func test_theVendoredFixtureCheck_reportsDriftAndNeverPassesVacuously_table() throws {
        let alpha = Data(#"{"a":1}"#.utf8)
        let beta = Data(#"{"b":2}"#.utf8)
        func listing(_ files: [(String, Data)], format: Int = 1) -> Data {
            let entries = files.map { #"{"path":"\#($0.0)","kind":"other","endpoint":null,"contract":null,"bytes":\#($0.1.count),"sha256":"\#(VendoredFixtures.sha256($0.1))"}"# }
            return Data(#"{"format":\#(format),"files":[\#(entries.joined(separator: ","))]}"#.utf8)
        }
        let rows: [(name: String, vendored: [String: Data], manifest: Data?, compared: Set<String>, problems: Int)] = [
            ("a clean copy, and one found by file name in a renamed folder", ["a.json": alpha, "OPML/b.json": beta],
             listing([("a.json", alpha), ("opml-import/b.json", beta)]), ["a.json", "opml-import/b.json"], 0),
            ("a flipped byte", ["a.json": Data(#"{"a":2}"#.utf8)], listing([("a.json", alpha)]), ["a.json"], 1),
            ("a truncated copy", ["a.json": Data(alpha.dropLast())], listing([("a.json", alpha)]), ["a.json"], 2),
            ("a manifest that cannot be read", ["a.json": alpha], nil, [], 1),
            ("a manifest of another format", ["a.json": alpha], listing([("a.json", alpha)], format: 2), [], 1),
            ("a manifest that lists nothing vendored here", ["a.json": alpha], listing([("other.json", alpha)]), [], 1),
            ("EDGE: a root file is not matched to a subfolder's entry of the same name", ["a.json": alpha, "b.json": beta],
             listing([("a.json", alpha), ("sub/b.json", Data(#"{"b":3}"#.utf8))]), ["a.json"], 0),
        ]
        for row in rows {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vendored-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            for (path, data) in row.vendored {
                let url = directory.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url)
            }

            let result = VendoredFixtures.check(manifest: row.manifest, directory: directory)

            XCTAssertEqual(result.compared, row.compared, row.name)
            XCTAssertEqual(result.problems.count, row.problems, "\(row.name): \(result.problems)")
        }
    }

    /// A provenance record that says a fixture came from the server's fixtures folder is a claim the manifest can check: the
    /// folder's manifest lists every file in it but itself, so a fixture it does not list did not come from there at that
    /// commit (a file renamed, or a record left behind). Records for iOS-authored or third-party files name another source and
    /// are not held to it. Fails when the manifest cannot be read, and when no record names the folder.
    func test_everyProvenanceRecordThatNamesTheServersFixturesFolder_hasItsFixtureInTheManifest() {
        let directory = ServerFixtures.fixturesDirectory
        let result = VendoredFixtures.checkProvenance(manifest: try? Data(contentsOf: directory.appendingPathComponent("MANIFEST.json")),
                                                      directory: directory)

        XCTAssertEqual(result.problems, [])
        XCTAssertGreaterThan(result.recordsChecked, 0, "no provenance record names the server's fixtures folder: the check matched nothing")
    }

    func test_theProvenanceCheck_holdsOnlyRecordsThatNameTheServersFolder_table() throws {
        let manifest = Data(#"{"format":1,"files":[{"path":"listed.json","kind":"other","endpoint":null,"contract":null,"bytes":1,"sha256":"00"}]}"#.utf8)
        let server = "yourpods-pro origin/main docs/sync-contract/fixtures/"
        let rows: [(name: String, fixture: String, source: String, checked: Int, problems: Int)] = [
            ("a record whose fixture the manifest lists", "listed.json", server + "listed.json", 1, 0),
            ("a record whose fixture the manifest does not list", "gone.json", server + "gone.json", 1, 1),
            ("a record for a file from somewhere else", "gone.json", "owner-relayed response fixture", 0, 0),
            ("the manifest's own record: it lists everything but itself", "MANIFEST.json", server + "MANIFEST.json", 0, 0),
        ]
        for row in rows {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("provenance-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let record = try JSONSerialization.data(withJSONObject: ["fixture": row.fixture, "source": row.source])
            try record.write(to: directory.appendingPathComponent("x.provenance.json"))

            let result = VendoredFixtures.checkProvenance(manifest: manifest, directory: directory)

            XCTAssertEqual(result.recordsChecked, row.checked, row.name)
            XCTAssertEqual(result.problems.count, row.problems, "\(row.name): \(result.problems)")
        }
        XCTAssertEqual(VendoredFixtures.checkProvenance(manifest: nil, directory: FileManager.default.temporaryDirectory).problems.count, 1,
                       "an unreadable manifest is a problem, not a pass")
    }

    // MARK: - The vendored fixtures are in the test bundle, not only in the source tree

    /// `ServerFixtures.data` falls back to the source tree when the test bundle has no copy, so a fixture vendored without
    /// `xcodegen generate` still loads and nothing else fails. This holds the bundle itself, with no fallback: every vendored file
    /// the manifest lists, the manifest, and every provenance record resolves from `Bundle(for:)`. A group's resources are copied
    /// to the bundle's root, so each is looked up by its file name. A file vendored without regenerating and committing
    /// `YourPods.xcodeproj` fails here.
    func test_everyVendoredFixtureTheManifestLists_resolvesFromTheTestBundle() {
        let directory = ServerFixtures.fixturesDirectory
        let result = VendoredFixtures.missingFromBundle(
            manifest: try? Data(contentsOf: directory.appendingPathComponent("MANIFEST.json")),
            directory: directory, bundle: Bundle(for: ServerFixturesHelperTests.self))

        XCTAssertGreaterThan(result.checked, 0, "the bundle check looked nothing up")
        XCTAssertEqual(result.missing, [],
                       "vendored files the test bundle does not carry: run `xcodegen generate` and commit YourPods.xcodeproj")
    }
}

/// Holds the vendored fixtures against the server's `MANIFEST.json` (the server's fixtures folder, format 1: a
/// `files` array of `{path, kind, endpoint, contract, bytes, sha256}`, sorted by path, listing every file in the folder but the
/// manifest itself). `path` is relative to the server's folder; this app keeps two of its subfolders under other names
/// (`ultra/` holds the server's top-level `ultra-*` files, `OPML/` its `opml-import/`), so a vendored file in a subfolder is
/// matched by its path, else by its file name when exactly one manifest entry has that name.
private enum VendoredFixtures {
    struct Manifest: Decodable {
        struct File: Decodable {
            let path: String
            let bytes: Int
            let sha256: String
        }
        let format: Int
        let files: [File]
    }

    /// The manifest, or nil when it cannot be read or is not a format this check understands.
    static func manifest(_ data: Data?) -> Manifest? {
        guard let data, let manifest = try? JSONDecoder().decode(Manifest.self, from: data), manifest.format == 1 else { return nil }
        return manifest
    }

    /// The manifest entry for the vendored file at `relativePath` (relative to `Fixtures/`), or nil when the server has no such
    /// fixture. A file at the root matches only the same path, so a root file never takes the entry of a subfolder's file.
    static func entry(for relativePath: String, in manifest: Manifest) -> Manifest.File? {
        if let exact = manifest.files.first(where: { $0.path == relativePath }) { return exact }
        guard relativePath.contains("/") else { return nil }
        let name = (relativePath as NSString).lastPathComponent
        let sameName = manifest.files.filter { ($0.path as NSString).lastPathComponent == name }
        return sameName.count == 1 ? sameName[0] : nil
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The regular files under `directory`, as paths relative to it, hidden files (`.DS_Store`) left out.
    private static func files(under directory: URL) -> [(relative: String, url: URL)] {
        let root = directory.resolvingSymlinksInPath().path
        let urls = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                                                  options: [.skipsHiddenFiles])?.compactMap { $0 as? URL } ?? []
        return urls.compactMap { url in
            let resolved = url.resolvingSymlinksInPath()
            guard (try? resolved.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  resolved.path.hasPrefix(root + "/") else { return nil }
            return (String(resolved.path.dropFirst(root.count + 1)), resolved)
        }.sorted { $0.relative < $1.relative }
    }

    /// Compares every vendored file the manifest lists with its entry. `compared` holds the manifest paths that were compared,
    /// whether or not they matched: a mismatch is in `problems`.
    /// The manifest file itself and the `.provenance.json` records beside the fixtures are this app's, not the server's.
    static func check(manifest data: Data?, directory: URL) -> (compared: Set<String>, problems: [String]) {
        guard let manifest = manifest(data) else {
            return ([], ["MANIFEST.json cannot be read, or is not format 1: nothing was checked"])
        }
        var compared: Set<String> = []
        var problems: [String] = []
        for file in files(under: directory) where file.relative != "MANIFEST.json" && !file.relative.hasSuffix(".provenance.json") {
            guard let entry = entry(for: file.relative, in: manifest) else { continue }
            guard let bytes = try? Data(contentsOf: file.url) else {
                problems.append("\(file.relative): cannot be read")
                continue
            }
            if bytes.count != entry.bytes {
                problems.append("\(file.relative): \(bytes.count) bytes, the manifest's \(entry.path) has \(entry.bytes)")
            }
            if sha256(bytes) != entry.sha256 {
                problems.append("\(file.relative): sha256 \(sha256(bytes)), the manifest's \(entry.path) has \(entry.sha256)")
            }
            compared.insert(entry.path)
        }
        if compared.isEmpty { problems.append("no vendored file is listed in the manifest: the pin matched nothing") }
        return (compared, problems)
    }

    /// The vendored files the test bundle must carry and does not: every file the manifest lists, the manifest itself and every
    /// `.provenance.json` record, each looked up in `bundle` by its file name. `checked` counts the files looked up; an unreadable
    /// manifest checks nothing and is reported as missing.
    static func missingFromBundle(manifest data: Data?, directory: URL, bundle: Bundle) -> (checked: Int, missing: [String]) {
        guard let manifest = manifest(data) else {
            return (0, ["MANIFEST.json cannot be read, or is not format 1: nothing was checked"])
        }
        let expected = files(under: directory).map(\.relative).filter { relative in
            relative == "MANIFEST.json" || relative.hasSuffix(".provenance.json") || entry(for: relative, in: manifest) != nil
        }
        let missing = expected.filter { relative in
            let name = (relative as NSString).lastPathComponent as NSString
            return bundle.url(forResource: name.deletingPathExtension, withExtension: name.pathExtension) == nil
        }
        return (expected.count, missing)
    }

    /// Every `.provenance.json` record whose `source` names the server's fixtures folder must have its `fixture`
    /// listed in the manifest. `recordsChecked` counts the records held to it.
    static func checkProvenance(manifest data: Data?, directory: URL) -> (recordsChecked: Int, problems: [String]) {
        guard let manifest = manifest(data) else {
            return (0, ["MANIFEST.json cannot be read, or is not format 1: nothing was checked"])
        }
        var checked = 0
        var problems: [String] = []
        for file in files(under: directory) where file.relative.hasSuffix(".provenance.json") {
            guard let record = (try? Data(contentsOf: file.url)).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any],
                  let source = record["source"] as? String, source.contains("yourpods-pro"), source.contains("docs/sync-contract/fixtures"),
                  let fixture = record["fixture"] as? String, fixture != "MANIFEST.json" else { continue }
            checked += 1
            if entry(for: fixture, in: manifest) == nil {
                problems.append("\(file.relative): says \(fixture) came from the server's fixtures folder, and the manifest does not list it")
            }
        }
        return (checked, problems)
    }
}
