import XCTest
@testable import YourPods

/// What the orchestrator tests share about the Ultra done-mark outbox: an outbox over an isolated defaults
/// suite with marks already pending, and the error the spies' unused `UltraAPI` methods throw.
enum UltraDoneMarkTestSupport {

    /// The account the outbox below belongs to.
    static let account = "listener@example.com"

    /// An outbox whose store is an isolated `UserDefaults` suite (removed at teardown, so nothing reaches
    /// `UserDefaults.standard`), signed in as `account`, with `clipIds` already recorded. `isEnabled` is on: this is the
    /// Ultra account whose marks a Pro sync replays.
    @MainActor
    static func makeOutbox(_ test: XCTestCase, pending clipIds: [String]) throws -> UltraPlayedOutbox {
        try makeOutbox(test, pending: clipIds, liveAccount: { account })
    }

    /// The same with the signed-in account read from `liveAccount` at every use, so a test can switch it. The marks are recorded
    /// under `account` (the closure is read once for each, before the test changes anything).
    @MainActor
    static func makeOutbox(_ test: XCTestCase, pending clipIds: [String], liveAccount: @escaping () -> String?) throws -> UltraPlayedOutbox {
        let name = "UltraDoneMarkTestSupport.\(UUID().uuidString)"
        test.addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let outbox = UltraPlayedOutbox(defaults: defaults, account: liveAccount, isEnabled: { true })
        for id in clipIds { outbox.record(clipId: id) }
        XCTAssertEqual(outbox.pending.map(\.clipId), clipIds, "precondition: the marks are pending")
        return outbox
    }
}

/// The signed-in account of a test, readable from the closures an outbox and a spy hold.
// Concurrency-safety: the tests that use it are main-actor, the only writes are theirs and the spy's single hook call, and the
// sync under test never runs a read at the same time as that write (the hook fires between two awaits of one sync, and nothing
// else reads the box then).
final class UltraAccountBox: @unchecked Sendable {
    private var current: String?
    init(_ account: String?) { current = account }
    var value: String? {
        get { current }
        set { current = newValue }
    }
}

/// Thrown by an `UltraAPI` method a spy does not script.
struct UltraSpyUnusedCall: Error {}
