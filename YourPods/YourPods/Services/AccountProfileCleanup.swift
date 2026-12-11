import Observation

/// Process-local recovery after observed remote success, not a journal or an exactly-once server claim.
/// The owning view serializes its buttons with its existing busy state.
@MainActor
@Observable
final class AccountProfileCleanup {
    private enum Phase: Equatable { case awaitingRemote, pendingLocal, complete }
    private enum Failure: Error { case remoteNotCompleted }
    private var phase: Phase = .awaitingRemote

    var needsLocalCleanup: Bool { phase == .pendingLocal }
    var isComplete: Bool { phase == .complete }

    func performRemote(_ operation: @MainActor () async throws -> Void) async throws {
        guard phase == .awaitingRemote else { return }
        try Task.checkCancellation()
        try await operation()
        // A returned success is known even if cancellation arrived while the server ignored it.
        // A thrown/unknown outcome leaves awaitingRemote; do not claim a receipt we never received.
        phase = .pendingLocal
        try Task.checkCancellation()
    }

    func finishLocal(_ operation: @MainActor () async throws -> Void) async throws {
        guard phase != .complete else { return }
        guard phase == .pendingLocal else { throw Failure.remoteNotCompleted }
        try Task.checkCancellation()
        try await operation()
        phase = .complete
    }
}
