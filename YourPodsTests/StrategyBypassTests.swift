import XCTest
@testable import YourPods

/// Tests for strategy-bypass cleanup.
///
/// Ensures:
/// - No call site can silently bypass the user's conflict strategy
/// - Conflict thresholds are consistent between pull and apply phases
@MainActor
final class StrategyBypassTests: XCTestCase {

    /// SyncThresholds.applyConflictGapSeconds must equal pullConflictGapSeconds.
    /// If they differ, some conflicts are caught in pull but not apply, or vice versa.
    func test_conflictThresholds_consistentBetweenPullAndApply() {
        XCTAssertEqual(
            SyncThresholds.pullConflictGapSeconds,
            SyncThresholds.applyConflictGapSeconds,
            "Pull and apply conflict thresholds must be identical to prevent inconsistent conflict detection"
        )
    }

    /// Default conflict strategy in SettingsManager is .ask.
    ///
    /// Reads through an isolated suite, not `UserDefaults.standard`. As written
    /// against the shared defaults this asserted "no other test has set a
    /// strategy yet" rather than "the default is `.ask`": roughly twenty test
    /// files write `syncConflictStrategy`, so it passed only while it happened
    /// to run before all of them, and adding tests anywhere in the suite could
    /// turn it red with nothing about the product having changed. It did — twice
    /// running, reporting `serverWins`, while `SettingsManager.swift:128` plainly
    /// returns `.ask` for an unset key.
    func test_defaultConflictStrategy_isAsk() {
        let suite = "StrategyBypassTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = SettingsManager(defaults: defaults)

        XCTAssertEqual(settings.syncConflictStrategy, .ask,
                       "Default strategy must be .ask to ensure user is prompted for conflicts")
    }
}
