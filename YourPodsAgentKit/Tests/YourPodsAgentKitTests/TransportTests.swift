import Darwin
import Foundation
import Testing
@testable import YourPodsAgentKit

struct TransportTests {
    @Test(arguments: ["Fixture", nil] as [String?])
    func returnsFixtureAndEmptyValuesOverTheSocket(fixture: String?) async throws {
        let endpoint = try SocketEndpoint(path: "/tmp/yp-" + UUID().uuidString + ".sock")
        let listener = AgentSocketListener(endpoint: endpoint) { request in
            switch request {
            case .readiness:
                .ready
            case .getNowPlaying:
                .nowPlaying(AgentNowPlaying(episode: fixture))
            }
        }
        try listener.start()
        defer { listener.stop() }
        let client = SocketClient(endpoint: endpoint)
        let ready = try await client.request(.readiness)
        #expect(ready == .ready)
        let episode = try await client.request(.getNowPlaying)
        #expect(episode == .nowPlaying(AgentNowPlaying(episode: fixture)))
    }

    @Test func aSecondListenerCannotReplaceTheLiveListener() async throws {
        let endpoint = try SocketEndpoint(path: "/tmp/yp-" + UUID().uuidString + ".sock")
        let first = AgentSocketListener(endpoint: endpoint) { _ in .ready }
        let second = AgentSocketListener(endpoint: endpoint) { _ in .unavailable }
        try first.start()
        defer { first.stop() }
        #expect(throws: (any Error).self) {
            try second.start()
        }
        second.stop()
        let response = try await SocketClient(endpoint: endpoint).request(.readiness)
        #expect(response == .ready)
    }

    @Test func rejectsPathsThatCannotFitInSunPath() {
        #expect(throws: (any Error).self) {
            _ = try SocketEndpoint(path: "/" + String(repeating: "é", count: 80))
        }
    }
    @Test func recoversAnAbandonedSocket() async throws {
        let endpoint = try SocketEndpoint(path: "/tmp/yp-" + UUID().uuidString + ".sock")
        let abandoned = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(abandoned >= 0)
        let bound = endpoint.address { bind(abandoned, $0, $1) }
        close(abandoned)
        try #require(bound == 0)

        let listener = AgentSocketListener(endpoint: endpoint) { _ in .ready }
        try listener.start()
        defer { listener.stop() }
        let response = try await SocketClient(endpoint: endpoint).request(.readiness)
        #expect(response == .ready)
    }

    @Test func rejectsAnUnauthenticatedPeerBeforeDispatch() async throws {
        let path = "/tmp/yp-" + UUID().uuidString + ".sock"
        let listeningEndpoint = try SocketEndpoint(path: path) { _ in
            throw AgentTransportError.peerRejected
        }
        let calls = Calls()
        let listener = AgentSocketListener(endpoint: listeningEndpoint) { _ in
            await calls.add()
            return .ready
        }
        try listener.start()
        defer { listener.stop() }
        let connectingEndpoint = try SocketEndpoint(path: path)
        await #expect(throws: (any Error).self) {
            _ = try await SocketClient(endpoint: connectingEndpoint).request(.readiness)
        }
        #expect(await calls.count == 0)
    }

    @Test func timesOutWithoutDispatchingAgain() async throws {
        let endpoint = try SocketEndpoint(path: "/tmp/yp-" + UUID().uuidString + ".sock")
        let calls = Calls()
        let listener = AgentSocketListener(endpoint: endpoint) { _ in
            await calls.add()
            try? await Task.sleep(for: .seconds(1))
            return .ready
        }
        try listener.start()
        defer { listener.stop() }
        await #expect(throws: AgentTransportError.timeout) {
            _ = try await SocketClient(endpoint: endpoint).request(.readiness, timeout: .milliseconds(150))
        }
        #expect(await calls.count == 1)
    }

    @Test func aLaterConnectionCanProceedAfterThePreviousHandlerStalls() async throws {
        let endpoint = try SocketEndpoint(path: "/tmp/yp-" + UUID().uuidString + ".sock")
        let gate = SuspendedHandler()
        let listener = AgentSocketListener(endpoint: endpoint) { request in
            if request == .getNowPlaying {
                await gate.suspend()
                return .nowPlaying(AgentNowPlaying(episode: nil))
            }
            return .ready
        }
        try listener.start()
        defer { listener.stop() }
        let client = SocketClient(endpoint: endpoint)
        await #expect(throws: AgentTransportError.timeout) {
            _ = try await client.request(.getNowPlaying, timeout: .milliseconds(150))
        }
        #expect(await gate.invocations == 1)
        let ready = try? await client.request(.readiness, timeout: .milliseconds(300))
        #expect(ready == .ready)
        #expect(await gate.invocations == 1)
        await gate.release()
    }

    @Test func stoppingAnActiveConnectionReleasesTheSocketForImmediateRestart() async throws {
        let endpoint = try SocketEndpoint(path: "/tmp/yp-" + UUID().uuidString + ".sock")
        let gate = SuspendedHandler()
        let listener = AgentSocketListener(endpoint: endpoint) { request in
            if request == .getNowPlaying {
                await gate.suspend()
            }
            return .ready
        }
        try listener.start()
        defer { listener.stop() }
        let client = SocketClient(endpoint: endpoint)
        let connection = Task {
            try await client.request(.getNowPlaying)
        }
        let deadline = ContinuousClock.now + .milliseconds(500)
        while await gate.invocations == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gate.invocations == 1)
        listener.stop()
        try listener.start()
        let response = try await client.request(.readiness)
        #expect(response == .ready)
        await #expect(throws: (any Error).self) {
            _ = try await connection.value
        }
        await gate.release()
    }

    private actor SuspendedHandler {
        private var pending: CheckedContinuation<Void, Never>?
        private(set) var invocations = 0

        func suspend() async {
            invocations += 1
            await withCheckedContinuation { pending = $0 }
        }

        func release() {
            pending?.resume()
            pending = nil
        }
    }

    private actor Calls {
        private(set) var count = 0

        func add() {
            count += 1
        }
    }
}
