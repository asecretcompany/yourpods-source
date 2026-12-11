// YourPodsTests/WatchTargetResourcesTests.swift
import XCTest

/// The Watch app ships the P3 tracker lists.
///
/// `TrackingURLStripper` loads both JSON files from `Bundle(for: TrackingURLStripperBundleToken.self)`, which in
/// the Watch app is the Watch app's own bundle. A Watch target that compiles the stripper but does not copy the
/// lists strips nothing and logs only an error, so this reads the generated project, as `UltraChimeProjectTests`
/// does for the chime, without a simulator.
final class WatchTargetResourcesTests: XCTestCase {

    func test_watchTarget_copiesTheTrackerListsAsResources() throws {
        let pbxproj = try String(
            contentsOf: UltraChimeProjectTests.repoRoot().appendingPathComponent("YourPods.xcodeproj/project.pbxproj"),
            encoding: .utf8)
        let files = try XCTUnwrap(UltraChimeProjectTests.resourceFiles(ofTarget: "YourPodsWatch", inPbxproj: pbxproj),
                                  "YourPodsWatch has no Resources build phase in project.pbxproj")
        for name in ["opawg-prefixes.snapshot.json", "trackers-supplemental.json"] {
            XCTAssertEqual(files.filter { $0.name == name }.count, 1,
                           "YourPodsWatch must copy \(name) exactly once; its Resources phase holds \(files.map(\.name))")
        }
    }
}
