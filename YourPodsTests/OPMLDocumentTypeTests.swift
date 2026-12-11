// YourPodsTests/OPMLDocumentTypeTests.swift
import XCTest

/// "Open in YourPods": both apps import the OPML type, which they don't own, and open it as an
/// Alternate viewer, so YourPods is offered for .opml files and never becomes their default app.
final class OPMLDocumentTypeTests: XCTestCase {
    private static let plists = ["YourPods/Info.plist", "YourPods/Info-macOS.plist"]

    private func plist(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: SourceScanning.repoRoot(from: #filePath).appendingPathComponent(path))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any], path)
    }

    func test_bothApplicationPlists_importTheOPMLType() throws {
        for path in Self.plists {
            let declarations = try XCTUnwrap(try plist(path)["UTImportedTypeDeclarations"] as? [[String: Any]], path)
            let matching = declarations.filter { $0["UTTypeIdentifier"] as? String == "org.opml.opml" }
            XCTAssertEqual(matching.count, 1, path)
            let declaration = try XCTUnwrap(matching.first, path)
            XCTAssertEqual(declaration["UTTypeConformsTo"] as? [String], ["public.xml"], path)
            let tags = try XCTUnwrap(declaration["UTTypeTagSpecification"] as? [String: Any], path)
            XCTAssertEqual(tags["public.filename-extension"] as? [String], ["opml"], path)
            XCTAssertEqual(tags["public.mime-type"] as? [String], ["text/x-opml"], path)
        }
    }

    func test_bothApplicationPlists_openOPMLAsTheDefaultViewer() throws {
        for path in Self.plists {
            let types = try XCTUnwrap(try plist(path)["CFBundleDocumentTypes"] as? [[String: Any]], path)
            XCTAssertEqual(types.count, 1, path)
            let type = try XCTUnwrap(types.first, path)
            XCTAssertEqual(type["LSItemContentTypes"] as? [String], ["org.opml.opml"], path)
            XCTAssertEqual(type["CFBundleTypeRole"] as? String, "Viewer", path)
            XCTAssertEqual(type["LSHandlerRank"] as? String, "Default", path)
        }
    }

    /// iOS copies an opened file into Documents/Inbox, and the importer deletes the copy once read. The key is iOS-only.
    func test_iOSCopiesTheFile_andTheMacPlistHasNoInPlaceKey() throws {
        XCTAssertEqual(try plist("YourPods/Info.plist")["LSSupportsOpeningDocumentsInPlace"] as? Bool, false)
        XCTAssertNil(try plist("YourPods/Info-macOS.plist")["LSSupportsOpeningDocumentsInPlace"])
    }

    /// The built app carries the declaration, not only the source plist.
    func test_theBuiltApp_declaresTheDocumentType() {
        let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]]
        XCTAssertEqual(types?.first?["LSItemContentTypes"] as? [String], ["org.opml.opml"])
    }
}
