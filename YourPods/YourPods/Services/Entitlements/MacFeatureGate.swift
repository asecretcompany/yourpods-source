import Observation

/// Paid Mac capabilities, independent of local playback and universal Sync access.
/// Testing capabilities never manufacture ownership in the purchase provider.
@MainActor @Observable
final class MacFeatureGate {
    private let provider: any MacUnlockStateProviding
    private let debugOverride: Bool
    private let isRunningTests: Bool
    var macUnlockRevision: UInt64 { provider.macUnlockRevision }

    init(provider: any MacUnlockStateProviding, debugOverride: Bool, isRunningTests: Bool) {
        self.provider = provider
        self.debugOverride = debugOverride
        self.isRunningTests = isRunningTests
    }

    /// Reads live provider state, including a same-build verified TestFlight channel.
    var isMacUnlocked: Bool {
        guard !isRunningTests else { return false }
        return debugOverride || provider.channel == .testFlight || provider.macUnlocked
    }
}
