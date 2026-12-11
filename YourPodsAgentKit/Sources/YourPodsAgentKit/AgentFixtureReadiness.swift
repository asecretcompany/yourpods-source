import Darwin

/// Applies the one absolute launch deadline only to pre-dispatch readiness.
func waitForFixtureReadiness(
    until deadline: ContinuousClock.Instant,
    request: (ContinuousClock.Instant) async throws -> AgentResponse,
    onMissing: () async throws -> Void
) async throws {
    while ContinuousClock.now < deadline {
        try Task.checkCancellation()
        do {
            switch try await request(min(deadline, .now + .seconds(2))) {
            case .ready: return
            case .unavailable: break
            default: throw AgentTransportError.invalidConfiguration
            }
        } catch AgentTransportError.noListener {
            try await onMissing()
        } catch AgentTransportError.disconnected, AgentTransportError.timeout,
                AgentTransportError.system(ECONNRESET), AgentTransportError.system(EPIPE) {
            // An authenticated listener can spend this attempt restoring its fixture.
        }
        try await Task.sleep(until: min(deadline, .now + .milliseconds(80)), clock: .continuous)
    }
    throw AgentTransportError.timeout
}
