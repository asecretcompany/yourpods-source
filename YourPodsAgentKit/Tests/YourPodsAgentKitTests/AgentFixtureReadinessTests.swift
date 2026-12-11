import Testing
@testable import YourPodsAgentKit

struct AgentFixtureReadinessTests {
    @Test func transientReadinessClosesAndUnavailableCanRecoverWithoutReopening() async throws {
        var attempts = 0
        var launches = 0
        try await waitForFixtureReadiness(until: .now + .seconds(1)) { _ in
            attempts += 1
            switch attempts {
            case 1: throw AgentTransportError.noListener
            case 2: throw AgentTransportError.disconnected
            case 3: return .unavailable
            default: return .ready
            }
        } onMissing: {
            launches += 1
        }
        #expect(attempts == 4)
        #expect(launches == 1)
    }

    @Test func readinessPeerRejectionIsNeverRetried() async {
        var attempts = 0
        await #expect(throws: AgentTransportError.peerRejected) {
            try await waitForFixtureReadiness(until: .now + .seconds(1)) { _ in
                attempts += 1
                throw AgentTransportError.peerRejected
            } onMissing: {
                Issue.record("Peer rejection must never launch")
            }
        }
        #expect(attempts == 1)
    }

    @Test func perpetualTransientReadinessDoesNotResetTheOverallDeadline() async {
        let start = ContinuousClock.now
        let deadline = start + .milliseconds(180)
        var attempts = 0
        await #expect(throws: AgentTransportError.timeout) {
            try await waitForFixtureReadiness(until: deadline) { attemptDeadline in
                #expect(attemptDeadline <= deadline)
                attempts += 1
                return .unavailable
            } onMissing: {
                Issue.record("A connected listener must not be reopened")
            }
        }
        #expect(attempts > 1)
        #expect(start.duration(to: .now) < .seconds(1))
    }
}
