import Foundation

/// One operation per socket. There is no authenticated session to cache after discovery.
public struct AgentPairedClient: Sendable {
    private let client: AgentAdmissionClient

    public init(configuration: AgentTransportConfiguration, credential: AgentCredential) {
        client = AgentAdmissionClient(
            endpoint: configuration.endpoint,
            wakePath: configuration.wakePath,
            credential: credential,
            permitted: {
                configuration.launchSnapshotFile.permits(credential, currentBuild: configuration.buildIdentity)
            },
            launch: { lease, recheck in
                try await configuration.launchIfNeeded(lease: lease, recheck: recheck)
            }
        )
    }

    public func perform(_ operation: AgentOperation) async -> AgentOperationResult {
        await client.perform(operation, deadline: .now + .seconds(10))
    }
}

struct AgentAdmissionClient: Sendable {
    let endpoint: SocketEndpoint
    let wakePath: String
    let credential: AgentCredential
    let permitted: @Sendable () -> Bool
    let launch: @Sendable (FixtureWakeLease, @Sendable () throws -> Void) async throws -> Void

    func perform(_ operation: AgentOperation, deadline: ContinuousClock.Instant) async -> AgentOperationResult {
        guard operation.hasValidToolName,
              let encoded = try? JSONEncoder().encode(operation), encoded.count <= 15_360 else {
            return .failure(.invalidArguments)
        }
        let socket = SocketClient(endpoint: endpoint)
        var wakeLease: FixtureWakeLease?
        defer { wakeLease?.release() }
        do {
            try checkAdmission()
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                do {
                    let response = try await socket.exchange(deadline: deadline) {
                        // The actual peer has been authenticated. Only now create and
                        // serialize the request that contains the bearer credential.
                        try checkAdmission()
                        return .authorized(AgentWireOperation(operation, credential: credential))
                    }
                    guard case .operation(let result) = response else {
                        return .failure(operation.isCall ? .indeterminate : .unavailable)
                    }
                    return result
                } catch AgentTransportError.noListener {
                    try checkAdmission()
                    if wakeLease == nil, let lease = try FixtureWakeLease.acquire(path: wakePath) {
                        wakeLease = lease
                        try await launch(lease) {
                            try checkAdmission()
                            guard ContinuousClock.now < deadline else { throw AgentTransportError.timeout }
                        }
                    }
                    try await Task.sleep(until: min(deadline, .now + .milliseconds(80)), clock: .continuous)
                }
            }
            return .failure(.unavailable)
        } catch AgentTransportError.handoffUncertain {
            // A lost acknowledgement is not evidence that a call failed.
            return .failure(operation.isCall ? .indeterminate : .unavailable)
        } catch {
            return .failure(.unavailable)
        }
    }

    private func checkAdmission() throws {
        guard permitted() else { throw AgentTransportError.invalidConfiguration }
    }
}
