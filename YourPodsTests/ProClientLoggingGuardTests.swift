import XCTest
@testable import YourPods

/// The `/auth/session` body carries the account email and a server-issued app password.
final class ProClientLoggingGuardTests: XCTestCase {
    func test_validateSession_neverLogsTheRawResponseBody() throws {
        let url = LocalizationCatalogFixture.repositoryRoot
            .appendingPathComponent("YourPods/YourPods/Networking/YourPodsProClient.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let body = try XCTUnwrap(MainActorLibraryTraversalGuardTests.functionBody(named: "validateSession", in: source),
                                 "validateSession not found: a rename must update this guard")
        XCTAssertFalse(body.contains("String(data:"),
                       "the /auth/session body carries the email and an app password; log its key names, never the body")
    }
}
