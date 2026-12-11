import Darwin
import Foundation
import Synchronization
import Testing
@testable import YourPodsAgentKit

struct AgentAdmissionClientTests {
    private let credential = AgentCredential(connectionID: UUID(), secret: Data(repeating: 101, count: 32))!

    @Test func revokedAccessThenKnownWrongPeerNeverDeliversCredentials() async throws {
        let listeners = Counters()
        let path = "/tmp/yp-" + UUID().uuidString
        defer { unlink(path + ".lock") }
        let endpoint = try SocketEndpoint(path: path)
        let server = AgentSocketListener(endpoint: endpoint, wireHandler: { request, _ in
            if case .authorized = request { listeners.noteDispatch() }
            return .operation(.tools([]))
        })
        try server.start()
        defer { server.stop() }

        let permitted = AgentAdmissionClient(endpoint: endpoint, wakePath: path + ".wake", credential: credential,
                                             permitted: { true }, launch: { _, _ in listeners.noteLaunch() })
        let success = await permitted.perform(.discover, deadline: .now + .seconds(1))
        #expect(success == .tools([]))
        #expect(listeners.dispatched == 1)

        let never = AgentAdmissionClient(endpoint: endpoint, wakePath: path + ".wake", credential: credential,
                                         permitted: { false }, launch: { _, _ in listeners.noteLaunch() })
        let denied = await never.perform(.discover, deadline: .now + .seconds(1))
        #expect(denied == .failure(.unavailable))

        let rejectedEndpoint = try SocketEndpoint(path: path) { _ in throw AgentTransportError.peerRejected }
        let wrong = AgentAdmissionClient(endpoint: rejectedEndpoint, wakePath: path + ".wake", credential: credential,
                                         permitted: { true }, launch: { _, _ in listeners.noteLaunch() })
        let rejected = await wrong.perform(.discover, deadline: .now + .seconds(1))
        #expect(rejected == .failure(.unavailable))
        #expect(listeners.dispatched == 1)
        #expect(listeners.launched == 0)
    }

    @Test func rechecksPermissionAfterAuthenticatedPeerValidation() async throws {
        let counters = Counters()
        let allow = Mutex(true)
        let path = "/tmp/yp-" + UUID().uuidString
        defer { unlink(path + ".lock") }
        let listenerEndpoint = try SocketEndpoint(path: path)
        let endpoint = try SocketEndpoint(path: path) { _ in allow.withLock { $0 = false } }
        let listener = AgentSocketListener(endpoint: listenerEndpoint, wireHandler: { _, _ in
            counters.noteDispatch()
            return .operation(.tools([]))
        })
        try listener.start()
        defer { listener.stop() }
        let client = AgentAdmissionClient(endpoint: endpoint, wakePath: path + ".wake", credential: credential,
                                          permitted: { allow.withLock { $0 } }, launch: { _, _ in counters.noteLaunch() })
        let result = await client.perform(.discover, deadline: .now + .seconds(1))
        #expect(result == .failure(.unavailable))
        #expect(!allow.withLock { $0 })
        #expect(counters.dispatched == 0)
        #expect(counters.launched == 0)
    }

    @Test func rechecksAfterElectingTheColdLauncher() async throws {
        let path = "/tmp/yp-" + UUID().uuidString
        let wake = path + ".wake"
        defer { unlink(wake) }
        let endpoint = try SocketEndpoint(path: path)
        let consent = Mutex(true)
        let counters = Counters()
        let client = AgentAdmissionClient(endpoint: endpoint, wakePath: wake, credential: credential,
                                          permitted: { consent.withLock { $0 } }, launch: { _, recheck in
            consent.withLock { $0 = false }
            try recheck()
            counters.noteLaunch()
        })
        let result = await client.perform(.discover, deadline: .now + .seconds(1))
        #expect(result == .failure(.unavailable))
        #expect(!consent.withLock { $0 })
        #expect(counters.launched == 0)
        let released = try FixtureWakeLease.acquire(path: wake)
        #expect(released != nil)
        released?.release()
    }

    @Test func lostAcknowledgementReportsIndeterminateWithoutReplay() async throws {
        let counters = Counters()
        let path = "/tmp/yp-" + UUID().uuidString
        defer { unlink(path + ".lock") }
        let endpoint = try SocketEndpoint(path: path)
        let listener = AgentSocketListener(endpoint: endpoint, wireHandler: { request, _ in
            if case .authorized = request { counters.noteDispatch() }
            try? await Task.sleep(for: .seconds(1))
            return .operation(.success(.null))
        })
        try listener.start()
        defer { listener.stop() }
        let client = AgentAdmissionClient(endpoint: endpoint, wakePath: path + ".wake", credential: credential,
                                          permitted: { true }, launch: { _, _ in counters.noteLaunch() })
        let result = await client.perform(.call(name: "fixture_mutation", arguments: [:]),
                                          deadline: .now + .milliseconds(200))
        #expect(result == .failure(.indeterminate))
        #expect(counters.dispatched == 1)
        #expect(counters.launched == 0)
    }

    @Test func boundedLargeResponsesFitButOversizeRequestsNeverDispatch() async throws {
        let counters = Counters()
        let path = "/tmp/yp-" + UUID().uuidString
        defer { unlink(path + ".lock") }
        let endpoint = try SocketEndpoint(path: path)
        let large = AgentJSONValue.string(String(repeating: "x", count: 40_000))
        let listener = AgentSocketListener(endpoint: endpoint, wireHandler: { _, _ in
            counters.noteDispatch()
            return .operation(.success(large))
        })
        try listener.start()
        defer { listener.stop() }

        let client = AgentAdmissionClient(endpoint: endpoint, wakePath: path + ".wake", credential: credential,
                                          permitted: { true }, launch: { _, _ in counters.noteLaunch() })
        let valid = await client.perform(.call(name: "get_fixture", arguments: [:]),
                                         deadline: .now + .seconds(1))
        #expect(valid == .success(large))
        let oversized = await client.perform(.call(name: "get_fixture", arguments: ["large": large]),
                                             deadline: .now + .seconds(1))
        #expect(oversized == .failure(.invalidArguments))
        #expect(counters.dispatched == 1)
        #expect(counters.launched == 0)
    }

    private final class Counters: Sendable {
        private let state = Mutex((dispatches: 0, launches: 0))

        var launched: Int { state.withLock { $0.launches } }
        var dispatched: Int { state.withLock { $0.dispatches } }
        func noteLaunch() { state.withLock { $0.launches += 1 } }
        func noteDispatch() { state.withLock { $0.dispatches += 1 } }
    }
}
