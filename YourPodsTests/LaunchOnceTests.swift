import XCTest
@testable import YourPods

final class LaunchOnceTests: XCTestCase {
    func test_claim_succeedsOnce_thenRefuses() {
        let once = LaunchOnce()
        XCTAssertTrue(once.claim())
        XCTAssertFalse(once.claim())
        XCTAssertFalse(once.claim())
    }

    func test_claim_isIndependentPerInstance() {
        let first = LaunchOnce()
        XCTAssertTrue(first.claim())
        XCTAssertTrue(LaunchOnce().claim())
    }

    /// The claim must be the root `.task`'s first statement, ahead of every startup step.
    func test_startupTask_claimsTheProcessWideSlotFirst() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        let call = try XCTUnwrap(source.range(of: "await performStartupSave()"))
        let task = try XCTUnwrap(source.range(of: ".task {", options: .backwards, range: source.startIndex..<call.lowerBound))
        let body = String(source[task.upperBound..<call.lowerBound])
        let claim = try XCTUnwrap(body.range(of: "guard LaunchOnce.startup.claim() else {"),
                                  "the startup task claims the process-wide slot")
        let migrate = try XCTUnwrap(body.range(of: "migrateAnnotationIdCasingIfNeeded()"))
        XCTAssertLessThan(claim.lowerBound, migrate.lowerBound, "the claim comes before every startup step")
    }
}
