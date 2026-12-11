import XCTest
@testable import YourPods

@MainActor
final class SiriIntentBridgeTests: XCTestCase {

    override func tearDown() async throws {
        SiriIntentBridge.shared.handler = nil
        SiriIntentBridge.shared.authorizedHandler = nil
        try await super.tearDown()
    }

    // MARK: - Unwired bridge

    func test_returnsFailure_whenNoHandlerWired() async {
        SiriIntentBridge.shared.handler = nil
        let outcome = await SiriIntentBridge.shared.perform(.pause)
        XCTAssertTrue(outcome.isFailure)
        XCTAssertEqual(outcome.spokenDialog, "YourPods isn't ready yet. Try again in a moment.")
    }

    // MARK: - Routing

    func test_forwardsCommandToHandler_andReturnsItsOutcome() async {
        var received: [SiriIntentCommand] = []
        SiriIntentBridge.shared.handler = { command in
            received.append(command)
            return .success(dialog: "ok")
        }
        let outcome = await SiriIntentBridge.shared.perform(.setSleepTimer(minutes: 30))
        XCTAssertEqual(received, [.setSleepTimer(minutes: 30)])
        XCTAssertEqual(outcome.spokenDialog, "ok")
        XCTAssertFalse(outcome.isFailure)
    }

    func test_agentAuthorizationDoesNotFollowNativeContinuation() async {
        let authority = TestAuthority()
        let bridge = SiriIntentBridge.shared
        let authorization = AgentCommandAuthorization { authority.permitted }
        bridge.handler = { command in
            authority.nativeCalls.append(command)
            return .success(dialog: "native")
        }
        bridge.authorizedHandler = { command, permission in
            authority.agentCalls.append(command)
            authority.permissionAtDispatch = permission.isCurrent
            // Native follow-up work can outlive the initiating agent request.
            authority.permitted = false
            let followUp = Task { await bridge.perform(.playQueue) }
            let outcome = await followUp.value
            authority.nativeContinuationSucceeded = !outcome.isFailure
            return .success(dialog: "agent")
        }

        let original = await bridge.perform(.pause, authorization: authorization)
        let expired = await bridge.perform(.pause, authorization: authorization)
        XCTAssertFalse(original.isFailure)
        XCTAssertTrue(expired.isFailure)
        XCTAssertEqual(authority.permissionAtDispatch, true)
        XCTAssertEqual(authority.nativeContinuationSucceeded, true)
        XCTAssertEqual(authority.agentCalls, [.pause])
        XCTAssertEqual(authority.nativeCalls, [.playQueue])
    }

    @MainActor private final class TestAuthority {
        var permitted = true
        var permissionAtDispatch: Bool?
        var nativeContinuationSucceeded: Bool?
        var agentCalls: [SiriIntentCommand] = []
        var nativeCalls: [SiriIntentCommand] = []
    }

    // MARK: - Privacy

    func test_caseName_omitsAssociatedValues() {
        XCTAssertEqual(SiriIntentCommand.bookmarkCurrentMoment(note: "secret text").caseName,
                       "bookmarkCurrentMoment")
        XCTAssertEqual(SiriIntentCommand.pause.caseName, "pause")
    }

    // MARK: - Snapshot mapping

    func test_episodeSnapshot_mapsQueueItemFields() {
        let item = QueueItem(
            id: "guid-1", title: "Ep Title", podcastTitle: "Pod",
            audioUrl: "https://a/1.mp3", artworkUrl: "https://a/art.jpg",
            durationSeconds: 3600, positionSeconds: 90,
            podcastUrl: "https://feed", pubDate: Date(timeIntervalSince1970: 1000))
        let snap = EpisodeSnapshot(item: item)
        XCTAssertEqual(snap.guid, "guid-1")
        XCTAssertEqual(snap.podcastUrl, "https://feed")
        XCTAssertEqual(snap.title, "Ep Title")
        XCTAssertEqual(snap.durationSeconds, 3600)
        XCTAssertEqual(snap.positionSeconds, 90)
    }
}
