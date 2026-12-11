import XCTest

/// The Library's "Reorder" toggles flip `isEditing`, which only the iOS-only `editMode` environment
/// reads. Compiled on the Mac they are buttons that do nothing. The Mac reorders by drag and by Move
/// Up and Move Down (`RowMove`).
final class MacLibraryRowGuardTests: XCTestCase {

    private func libraryView() throws -> String {
        let files = try SourceScanning.swiftSources(under: ["YourPods/YourPods/Views"])
        let library = try XCTUnwrap(files.first { $0.path.hasSuffix("/Views/LibraryView.swift") }, "LibraryView.swift not found")
        return library.text
    }

    func test_theReorderToggles_areNotCompiledOnTheMac() throws {
        let source = try libraryView()
        let toggle = "isEditing.toggle()"
        let everywhere = SourceScanning.indices(of: toggle, in: SourceScanning.masked(source)).count
        let onTheMac = SourceScanning.indices(of: toggle, in: SourceScanning.prepared(source)).count
        XCTAssertGreaterThanOrEqual(everywhere, 2, "the scan no longer sees the Reorder toggles at all — it is blind")
        XCTAssertEqual(onTheMac, 0, "a Reorder toggle is compiled on the Mac, where nothing reads isEditing — wrap it in #if os(iOS)")
    }
}
