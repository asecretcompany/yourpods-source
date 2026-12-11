// YourPodsMacTests/MacTestHostSignedOutTests.swift
import XCTest
@testable import YourPods

/// The developer's real Mac app hosts these tests. It must have launched with no sync
/// client, so no part of a test run can reach their account. Reads only.
@MainActor
final class MacTestHostSignedOutTests: XCTestCase {
    func test_theTestHostLaunchedWithNoSyncClient() throws {
        let podcast = try XCTUnwrap(BackgroundRefreshService.shared.podcastManager,
                                    "BackgroundRefreshService isn't wired on the Mac")
        XCTAssertNil(podcast.currentSyncClient, "the Mac test host attached the real sync profile at launch")
    }
}
