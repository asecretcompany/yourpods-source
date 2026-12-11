import XCTest
@testable import YourPods

/// Source guards for Manage Profiles (`Views/ProfileSelectionView.swift`).
final class ManageProfilesRemovalGuardTests: XCTestCase {
    /// A file under YourPods/YourPods, read from disk.
    private func appSource(_ relative: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/\(relative)"),
                   encoding: .utf8)
    }

    // MARK: - Legacy Sync Profile name migration (audit 11.41)

    func test_loadProfiles_showsTheSavedListBeforePublishing() throws {
        let body = try XCTUnwrap(MainActorLibraryTraversalGuardTests.functionBody(
            named: "loadProfiles", in: try appSource("Views/ProfileSelectionView.swift")))
        let early = try XCTUnwrap(body.range(of: "guard !retired.isEmpty else"))
        let publish = try XCTUnwrap(body.range(of: "withDiscoveryBindingPublication"))
        XCTAssertTrue(body[early.upperBound..<publish.lowerBound].contains("profiles = original"),
                      "a failed publication must not leave Manage Profiles empty")
    }
}
