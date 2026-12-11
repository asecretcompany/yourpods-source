import Foundation
import XCTest
import YourPodsAgentKit
@testable import YourPods

@MainActor
final class MacAgentDispatcherTests: XCTestCase {
    func test_discoveryAndCallsUseTheSameIndependentGrantDefinitions() async throws {
        let context = try makeContext(grants: [.readLibrary, .editUpNext])
        var reads: [AgentToolCall] = []
        var mutations: [AgentToolCall] = []
        let dispatcher = MacAgentDispatcher(read: { call, _ in reads.append(call); return .null },
                                            mutate: { call, _ in mutations.append(call); return .null })
        let discovery = await dispatcher.dispatch(.discover, context: context)
        guard case .tools(let tools) = discovery else { return XCTFail("Expected tools") }
        XCTAssertTrue(tools.contains { $0.name == "get_now_playing" })
        XCTAssertTrue(tools.contains { $0.name == "queue_add" })
        XCTAssertFalse(tools.contains { $0.name == "play_queue" })

        let read = await dispatcher.dispatch(.call(name: "get_now_playing", arguments: [:]), context: context)
        let denied = await dispatcher.dispatch(.call(name: "play_queue", arguments: [:]), context: context)
        let edit = await dispatcher.dispatch(.call(name: "queue_add", arguments: [
            "episode_id": .string("episode"), "placement": .string("next"),
        ]), context: context)
        XCTAssertEqual(read, .success(.null))
        XCTAssertEqual(denied, .failure(.unavailable))
        XCTAssertEqual(edit, .success(.null))
        XCTAssertEqual(reads, [.getNowPlaying])
        XCTAssertEqual(mutations, [.queueAdd(episode: "episode", placement: .next)])
    }

    func test_argumentValidationAndChangedAccessDoNotReleaseData() async throws {
        var currentlyAllowed = true
        let context = try makeContext(grants: [.readLibrary], isCurrent: { currentlyAllowed })
        let dispatcher = MacAgentDispatcher(read: { _, _ in
            currentlyAllowed = false
            return .string("held")
        })
        let invalid = await dispatcher.dispatch(.call(name: "get_now_playing", arguments: ["extra": .bool(true)]),
                                                context: context)
        let stale = await dispatcher.dispatch(.call(name: "get_now_playing", arguments: [:]), context: context)
        let lost = await dispatcher.dispatch(.discover, context: context)
        XCTAssertEqual(invalid, .failure(.invalidArguments))
        XCTAssertEqual(stale, .failure(.unavailable))
        XCTAssertEqual(lost, .failure(.unavailable))
    }

    private func makeContext(grants: Set<AgentGrant>, isCurrent: @escaping () -> Bool = { true }) throws
        -> MacAgentOperationContext {
        let profile = AgentProfileBinding(scope: "vault", incarnation: UUID())
        var policy = AgentAccessPolicy()
        policy.updateAuthority(profile: profile, macUnlocked: true)
        _ = policy.setEnabled(true)
        let credential = try XCTUnwrap(policy.pair(label: "Test"))
        let deadline = ContinuousClock.now + .seconds(30)
        let admission = try XCTUnwrap(policy.authorize(credential, requiring: .readLibrary, deadline: deadline))
        return MacAgentOperationContext(connectionID: credential.connectionID, profile: profile, profileGeneration: 1,
                                        session: admission.session, deadline: deadline,
                                        checkGrant: { isCurrent() && grants.contains($0) })
    }
}
