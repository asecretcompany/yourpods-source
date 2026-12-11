import XCTest
import CoreTransferable
import UniformTypeIdentifiers
@testable import YourPods

final class EpisodeDragTokenTests: XCTestCase {
    // Additional encoded source metadata or credentials must break this boundary contract.
    func test_codec_carriesOnlyOpaqueIDAndRoundTrips() throws {
        let uuid = try XCTUnwrap(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let token = EpisodeDragToken(id: uuid)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(token)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "{\"id\":\"11111111-2222-3333-4444-555555555555\"}")
        XCTAssertEqual(try JSONDecoder().decode(EpisodeDragToken.self, from: data).id, uuid)
    }

    func test_codec_rejectsMalformedUUID() {
        for payload in ["{\"id\":\"invalid\"}", "{}", "{\"id\":null}"] {
            XCTAssertThrowsError(try JSONDecoder().decode(EpisodeDragToken.self, from: Data(payload.utf8)), payload)
        }
    }

    func test_transferType_isPrivateDataType() {
        XCTAssertEqual(UTType.episodeDrag.identifier, "com.asecretcompany.yourpods.episode-drag")
        XCTAssertTrue(UTType.episodeDrag.conforms(to: .data))
        XCTAssertFalse(UTType.episodeDrag.conforms(to: .plainText))
        XCTAssertFalse(UTType.episodeDrag.conforms(to: .url))
    }

    // Both application targets must publish the custom type rather than rely on a runtime guess.
    func test_bothApplicationPlists_exportPrivateDragType() throws {
        let root = SourceScanning.repoRoot(from: #filePath)
        for path in ["YourPods/Info.plist", "YourPods/Info-macOS.plist"] {
            let data = try Data(contentsOf: root.appendingPathComponent(path))
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            let declarations = try XCTUnwrap(plist["UTExportedTypeDeclarations"] as? [[String: Any]], path)
            let matching = declarations.filter { $0["UTTypeIdentifier"] as? String == "com.asecretcompany.yourpods.episode-drag" }
            XCTAssertEqual(matching.count, 1, path)
            let declaration = try XCTUnwrap(matching.first, path)
            XCTAssertEqual(declaration["UTTypeConformsTo"] as? [String], ["public.data"], path)
            XCTAssertNil(declaration["UTTypeTagSpecification"], "Private drag data must not advertise URL/text/file tags")
        }
    }

    // CoreTransferable's representation is opaque; source guards pin this privacy-sensitive boundary.
    func test_tokenSource_hasOneOwnProcessDataRepresentationAndOnlyID() throws {
        let path = SourceScanning.repoRoot(from: #filePath)
            .appendingPathComponent("YourPods/YourPods/Models/EpisodeDragToken.swift")
        let source = try String(contentsOf: path, encoding: .utf8)
        XCTAssertEqual(Self.privacyViolations(in: source), [])
    }

    func test_privacyGuard_detectsCredentialVisibilityAndURLProxyMutations() {
        let safe = """
        nonisolated struct EpisodeDragToken: Codable, Identifiable, Sendable, Transferable {
            let id: UUID
            static var transferRepresentation: some TransferRepresentation {
                DataRepresentation(contentType: .episodeDrag) { token in
                    try JSONEncoder().encode(token)
                } importing: { data in
                    try JSONDecoder().decode(EpisodeDragToken.self, from: data)
                }
                .visibility(.ownProcess)
            }
        }
        """
        let cases: [(name: String, source: String, expected: [String])] = [
            ("valid", safe, []),
            ("credential field", safe.replacingOccurrences(of: "let id: UUID", with: "let id: UUID\nlet credential: String"), ["payload fields"]),
            ("plain text data", safe.replacingOccurrences(of: "contentType: .episodeDrag", with: "contentType: .plainText"), ["private data type"]),
            ("visibility removed", safe.replacingOccurrences(of: ".visibility(.ownProcess)", with: ""), ["process visibility"]),
            ("URL proxy added", safe.replacingOccurrences(of: ".visibility(.ownProcess)", with: ".visibility(.ownProcess)\nProxyRepresentation { URL(string: \"https://example.com\") }"), ["alternate representation"]),
            ("visibility only in comment", safe.replacingOccurrences(of: ".visibility(.ownProcess)", with: "// .visibility(.ownProcess)"), ["process visibility"]),
            ("proxy only in comment", safe + "\n// ProxyRepresentation", [])
        ]
        for row in cases {
            XCTAssertEqual(Self.privacyViolations(in: row.source), row.expected, row.name)
        }
    }

    private static func privacyViolations(in source: String) -> [String] {
        let prepared = SourceScanning.prepared(source)
        let text = String(prepared)
        var violations: [String] = []
        let fields = text.matches(of: /(?:let|var)\s+(\w+)\s*:/).map { String($0.1) }
            .filter { $0 != "transferRepresentation" }
        if fields != ["id"] { violations.append("payload fields") }
        if text.matches(of: /DataRepresentation\s*\(/).count != 1 {
            violations.append("data representation")
        }
        if text.firstMatch(of: /DataRepresentation\s*\(\s*contentType\s*:\s*\.episodeDrag\s*\)/) == nil {
            violations.append("private data type")
        }
        if text.firstMatch(of: /\.visibility\s*\(\s*\.ownProcess\s*\)/) == nil {
            violations.append("process visibility")
        }
        if ["ProxyRepresentation", "FileRepresentation", "CodableRepresentation"].contains(where: { name in
            prepared.indices.contains { SourceScanning.wordEnd(prepared, at: $0, name) != nil }
        }) {
            violations.append("alternate representation")
        }
        return violations
    }
}
