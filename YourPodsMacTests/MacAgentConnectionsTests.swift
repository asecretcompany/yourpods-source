import Foundation
import XCTest
import YourPodsAgentKit
@testable import YourPods

/// No live bundle, account, container, listener, or purchase service.
@MainActor
final class MacAgentConnectionsTests: XCTestCase {
    /// A library move or "Use YourPods for Ultra only" that is refused closes the listener's discovery lease (the agent hears
    /// it and withdraws) and then puts the same lease back. The agent must hear the restore too, or Local Agent Access stays
    /// withdrawn until a relaunch. Each change is heard once, reading the lease it left; a publication
    /// that restores nothing is heard only at its close. In memory only: no store, defaults or files.
    func test_aRefusedPublication_tellsTheAgentWhenTheLeaseIsClosedAndWhenItIsPutBack() async throws {
        struct Refused: Error {}
        for restoring in [true, false] {
            let coordinator = EpisodeDiscoveryCoordinator()
            let original = try XCTUnwrap(coordinator.capture(ownerKey: "A"))
            var heard: [EpisodeDiscoveryLease?] = []
            coordinator.onMacAgentBindingChange = { [weak coordinator] in heard.append(coordinator?.capture(ownerKey: "A")) }
            do {
                try await coordinator.publish(to: "B", restoringLeaseOnRefusal: restoring) { throw Refused() }
                XCTFail("the publication was refused")
            } catch is Refused {}
            XCTAssertEqual(heard, restoring ? [nil, original] : [nil], "restoring: \(restoring)")
            XCTAssertEqual(coordinator.capture(ownerKey: "A"), restoring ? original : nil, "restoring: \(restoring)")
        }
    }

    /// A publication that lands is heard as before: once at the close, once when the new owner's lease is in place.
    func test_aPublicationThatLands_isHeardAtTheCloseAndAtTheNewLease() async throws {
        let coordinator = EpisodeDiscoveryCoordinator()
        _ = try XCTUnwrap(coordinator.capture(ownerKey: "A"))
        var heard: [EpisodeDiscoveryLease?] = []
        coordinator.onMacAgentBindingChange = { [weak coordinator] in heard.append(coordinator?.capture(ownerKey: "B")) }
        let published = try await coordinator.publish(to: "B", restoringLeaseOnRefusal: true) {}
        XCTAssertEqual(heard, [nil, published])
        XCTAssertNotNil(published)
    }

    func test_defaultOffDoesNotResolveTransportAndDisableWithdrawsBeforeSaving() throws {
        let harness = Harness()
        let connections = try harness.connections()
        connections.start()
        defer { connections.stop() }

        XCTAssertEqual(harness.configurationCalls, 0)
        XCTAssertFalse(connections.isEnabled)
        try connections.setEnabled(true)
        let issued = try connections.createConnection(label: "Local client")
        let credential = try harness.credential(issued)
        XCTAssertTrue(harness.permits(credential))
        XCTAssertFalse(harness.lastSavedJSON.contains(credential.bearerToken))

        harness.events.removeAll()
        try connections.setEnabled(false)
        XCTAssertEqual(harness.events, ["withdraw", "save", "stop"])
        XCTAssertFalse(harness.permits(credential))
        XCTAssertFalse(harness.document.policy.isEnabled)
    }

    func test_failedCredentialPublicationRollsBackBeforeShowingAConfig() throws {
        let harness = Harness()
        let connections = try harness.connections()
        connections.start()
        defer { connections.stop() }
        try connections.setEnabled(true)
        harness.failPublication = true
        XCTAssertThrowsError(try connections.createConnection(label: "Undeliverable"))
        XCTAssertNil(harness.snapshot)
        XCTAssertTrue(connections.connections.isEmpty)
        XCTAssertTrue(harness.document.policy.connections.isEmpty)
        harness.failPublication = false
        let issued = try connections.createConnection(label: "Recovered")
        let credential = try harness.credential(issued)
        XCTAssertTrue(harness.permits(credential))
    }

    func test_revokeAWithBPreservedAndDeletedProfileCannotReuseBinding() throws {
        let harness = Harness()
        let connections = try harness.connections()
        connections.start()
        defer { connections.stop() }
        try connections.setEnabled(true)
        let first = try harness.credential(connections.createConnection(label: "First"))
        let second = try harness.credential(connections.createConnection(label: "Second"))

        try connections.revokeConnection(id: first.connectionID)
        XCTAssertFalse(harness.permits(first))
        XCTAssertTrue(harness.permits(second))

        harness.authority = .init(profile: nil, macUnlocked: true, macUnlockRevision: 0)
        connections.refreshAuthority()
        XCTAssertFalse(harness.permits(second))
        connections.retireProfile(id: "old-profile")
        harness.authority = .init(profile: .init(localKey: "profile:old-profile", ownerKey: "stable", generation: 3),
                                  macUnlocked: true, macUnlockRevision: 0)
        connections.refreshAuthority()
        XCTAssertFalse(harness.permits(second))
        XCTAssertEqual(connections.connections.count, 0)
    }

    func test_knownMacExtrasLossWithdrawsWakeAndDiscardsSuspendedResponse() async throws {
        let harness = Harness()
        let response = HeldResponse()
        let connections = try harness.connections(respond: { _, _, _ in await response.hold() })
        connections.start()
        defer { connections.stop() }
        try connections.setEnabled(true)
        let credential = try harness.credential(connections.createConnection(label: "Local client"))
        let callback = try XCTUnwrap(harness.handler)
        let request = Task {
            await callback(.discover, credential, .now + .seconds(5))
        }
        await response.waitUntilHeld()
        harness.authority = .init(profile: harness.authority.profile, macUnlocked: false, macUnlockRevision: 1)
        connections.refreshAuthority()
        XCTAssertFalse(harness.permits(credential))
        response.finish()
        guard case .failure(.unavailable) = await request.value else {
            return XCTFail("A response already in flight must be withheld after Mac Extras loss")
        }
    }

    @MainActor private final class Harness {
        var document = MacAgentConsentDocument()
        var authority = MacAgentConnections.Authority(
            profile: .init(localKey: "profile:old-profile", ownerKey: "stable", generation: 1),
            macUnlocked: true, macUnlockRevision: 0)
        var handler: (@Sendable (AgentOperation, AgentCredential, ContinuousClock.Instant) async -> AgentOperationResult)?
        var snapshot: AgentLaunchSnapshot?
        var events: [String] = []
        var configurationCalls = 0
        var failPublication = false
        var lastSavedJSON = ""

        func connections(respond: @escaping (AgentOperation, MacAgentOperationContext, Bool) async -> AgentOperationResult = { _, _, _ in .tools([]) }) throws
            -> MacAgentConnections {
            try MacAgentConnections(storage: .init(load: { self.document }, save: { document in
                self.events.append("save")
                self.document = document
                self.lastSavedJSON = String(decoding: try JSONEncoder().encode(document), as: UTF8.self)
            }), makeEndpoint: {
                self.configurationCalls += 1
                return .init(buildIdentity: "test-build", helperURL: URL(fileURLWithPath: "/fixture/yourpods-mcp"),
                             isAuthorizationFixture: false, consumeBackgroundLaunch: { false }, publish: { snapshot in
                    self.events.append("publish")
                    if self.failPublication { throw MacAgentConnectionError.storageUnavailable }
                    self.snapshot = snapshot
                }, withdraw: {
                    self.events.append("withdraw")
                    self.snapshot = nil
                }, listen: { handler in
                    self.events.append("listen")
                    self.handler = handler
                    return { self.events.append("stop"); self.handler = nil }
                })
            }, readAuthority: { self.authority }, respond: respond, monitorRefunds: {})
        }

        func permits(_ credential: AgentCredential) -> Bool {
            snapshot?.permits(credential, currentBuild: "test-build") == true
        }

        func credential(_ issued: MacAgentIssuedConnection) throws -> AgentCredential {
            let object = try JSONSerialization.jsonObject(with: Data(issued.configurationJSON.utf8))
            let config = try XCTUnwrap(object as? [String: Any])
            let env = try XCTUnwrap(config["env"] as? [String: String])
            let id = try XCTUnwrap(env["YOURPODS_MCP_CONNECTION"].flatMap(UUID.init(uuidString:)))
            XCTAssertEqual(id, issued.id)
            return try XCTUnwrap(AgentCredential(connectionID: id, bearerToken: env["YOURPODS_MCP_TOKEN"] ?? ""))
        }
    }

    @MainActor private final class HeldResponse {
        private var release: CheckedContinuation<AgentOperationResult, Never>?
        private var entered: CheckedContinuation<Void, Never>?

        func hold() async -> AgentOperationResult {
            await withCheckedContinuation { continuation in
                release = continuation
                entered?.resume()
                entered = nil
            }
        }
        func waitUntilHeld() async {
            if release != nil { return }
            await withCheckedContinuation { entered = $0 }
        }
        func finish() { release?.resume(returning: .tools([])); release = nil }
    }
}
