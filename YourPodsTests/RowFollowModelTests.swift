import XCTest
@testable import YourPods

/// The Follow button on a search result or a Top Shows card: one press follows the show once, whatever else
/// is pressed meanwhile; a show that asks for a password hands over to the import review; anything else is shown on the
/// row and a second press retries.
@MainActor
final class RowFollowModelTests: XCTestCase {

    private static let feed = "https://example.com/feed.xml"

    /// What the fake `add` saw: how often it ran and the phase the model was in while it ran.
    private final class AddLog {
        var count = 0
        var phasesDuringAdd: [RowFollowModel.Phase] = []
        var pending: CheckedContinuation<Void, Error>?
    }

    // MARK: - One follow per show

    func test_doubleTap_followsOnce() async throws {
        let log = AddLog()
        let addStarted = expectation(description: "add started")
        let model = RowFollowModel(isFollowed: false) { _ in
            log.count += 1
            addStarted.fulfill()
            try await withCheckedThrowingContinuation { log.pending = $0 }
        }

        let first = Task { await model.follow(feedUrl: Self.feed) }
        await fulfillment(of: [addStarted], timeout: 2)
        XCTAssertEqual(model.phase, .following, "the row shows its progress while the show is added")

        await model.follow(feedUrl: Self.feed)    // the second press, while the first is still adding
        XCTAssertEqual(log.count, 1, "a second press while following must not add the show again")

        log.pending?.resume()
        await first.value
        XCTAssertEqual(model.phase, .followed)
        XCTAssertEqual(log.count, 1)

        await model.follow(feedUrl: Self.feed)    // a press once followed
        XCTAssertEqual(log.count, 1, "a followed show is never added again from the row")
    }

    func test_alreadyFollowed_doesNothing() async {
        let log = AddLog()
        let model = RowFollowModel(isFollowed: true) { _ in log.count += 1 }
        XCTAssertEqual(model.phase, .followed, "a show already in the library starts as followed")

        await model.follow(feedUrl: Self.feed)

        XCTAssertEqual(log.count, 0)
        XCTAssertEqual(model.phase, .followed)
    }

    // MARK: - Failures

    func test_authRequired_becomesNeedsPassword() async {
        let log = AddLog()
        let model = RowFollowModel(isFollowed: false) { _ in
            log.count += 1
            throw RSSError.authRequired
        }

        await model.follow(feedUrl: Self.feed)

        XCTAssertEqual(log.count, 1)
        XCTAssertEqual(model.phase, .needsPassword)
    }

    func test_otherFailure_becomesFailed_andRetrySucceeds() async {
        let log = AddLog()
        weak var weakModel: RowFollowModel?
        let model = RowFollowModel(isFollowed: false) { url in
            log.count += 1
            if let phase = weakModel?.phase { log.phasesDuringAdd.append(phase) }
            XCTAssertEqual(url, Self.feed, "the row adds the address it was given")
            if log.count == 1 { throw URLError(.notConnectedToInternet) }
        }
        weakModel = model

        await model.follow(feedUrl: Self.feed)
        XCTAssertEqual(model.phase, .failed)

        await model.follow(feedUrl: Self.feed)    // the retry
        XCTAssertEqual(log.count, 2, "a press on a failed row tries again")
        XCTAssertEqual(model.phase, .followed)
        XCTAssertEqual(log.phasesDuringAdd, [.following, .following], "each attempt shows its progress")
    }

    func test_cancellation_returnsToIdle() async {
        let log = AddLog()
        weak var weakModel: RowFollowModel?
        let model = RowFollowModel(isFollowed: false) { _ in
            log.count += 1
            if let phase = weakModel?.phase { log.phasesDuringAdd.append(phase) }
            throw CancellationError()
        }
        weakModel = model

        await model.follow(feedUrl: Self.feed)

        XCTAssertEqual(log.count, 1)
        XCTAssertEqual(log.phasesDuringAdd, [.following])
        XCTAssertEqual(model.phase, .idle, "a cancelled add (the profile changed, say) leaves the row ready to follow again")
    }

    // MARK: - The library changes under the row

    /// A model brought to `phase` through `follow`, the only way the row gets there.
    private func model(in phase: RowFollowModel.Phase) async -> RowFollowModel {
        switch phase {
        case .idle: return RowFollowModel(isFollowed: false) { _ in }
        case .followed: return RowFollowModel(isFollowed: true) { _ in }
        case .failed, .needsPassword:
            let model = RowFollowModel(isFollowed: false) { _ in
                throw phase == .failed ? URLError(.notConnectedToInternet) : RSSError.authRequired
            }
            await model.follow(feedUrl: Self.feed)
            XCTAssertEqual(model.phase, phase, "setup")
            return model
        case .following:
            XCTFail("use test_libraryChange_whileFollowing_leavesTheAddToDecide")
            return RowFollowModel(isFollowed: false) { _ in }
        }
    }

    func test_libraryChange_table() async {
        let cases: [(from: RowFollowModel.Phase, isFollowed: Bool, expected: RowFollowModel.Phase, why: String)] = [
            (.failed, true, .followed, "followed by another route: the old failure is stale"),
            (.needsPassword, true, .followed, "followed by another route, password and all"),
            (.followed, false, .idle, "unfollowed elsewhere: the row can follow again"),
            (.idle, false, .idle, "nothing to change"),
            (.idle, true, .followed, "followed elsewhere"),
            (.followed, true, .followed, "nothing to change"),
            (.failed, false, .failed, "an unrelated library change keeps the failure on the row"),
        ]
        for c in cases {
            let model = await model(in: c.from)
            model.libraryChanged(isFollowed: c.isFollowed)
            XCTAssertEqual(model.phase, c.expected, "\(c.from), isFollowed \(c.isFollowed): \(c.why)")
        }
    }

    func test_failedThenFollowedElsewhereThenUnfollowed_isReadyToFollow() async {
        let model = await model(in: .failed)
        model.libraryChanged(isFollowed: true)
        model.libraryChanged(isFollowed: false)
        XCTAssertEqual(model.phase, .idle, "a row that failed must not show its old failure once the show has come and gone")
    }

    func test_libraryChange_whileFollowing_leavesTheAddToDecide() async throws {
        let log = AddLog()
        let addStarted = expectation(description: "add started")
        let model = RowFollowModel(isFollowed: false) { _ in
            addStarted.fulfill()
            try await withCheckedThrowingContinuation { log.pending = $0 }
        }
        let task = Task { await model.follow(feedUrl: Self.feed) }
        await fulfillment(of: [addStarted], timeout: 2)
        model.libraryChanged(isFollowed: true)    // the add itself put the show in the library
        XCTAssertEqual(model.phase, .following)
        log.pending?.resume()
        await task.value
        XCTAssertEqual(model.phase, .followed)
    }

    // MARK: - What the row shows and takes

    func test_shownPhase_table() {
        let all: [RowFollowModel.Phase?] = [nil, .idle, .following, .followed, .needsPassword, .failed]
        for modelPhase in all {
            XCTAssertEqual(RowFollowModel.shownPhase(isFollowed: true, modelPhase: modelPhase), .followed,
                           "the library wins over a model in \(String(describing: modelPhase))")
            XCTAssertEqual(RowFollowModel.shownPhase(isFollowed: false, modelPhase: modelPhase), modelPhase ?? .idle,
                           "not in the library: the model's phase, or ready to follow")
        }
    }

    func test_isPressable_table() {
        let cases: [(RowFollowModel.Phase, hasImporter: Bool, expected: Bool)] = [
            (.idle, true, true), (.idle, false, true),
            (.failed, true, true), (.failed, false, true),
            (.needsPassword, true, true),
            (.needsPassword, false, false),    // nowhere to enter the password: dimmed, never a dead press
            (.following, true, false), (.following, false, false),
            (.followed, true, false), (.followed, false, false),
        ]
        for c in cases {
            XCTAssertEqual(RowFollowModel.isPressable(c.0, hasImporter: c.hasImporter), c.expected, "\(c.0), importer \(c.hasImporter)")
        }
    }

    // MARK: - VoiceOver hint

    func test_hint_saysWhereThePasswordGoes_onlyWhenItCanBeEntered() {
        XCTAssertEqual(FollowCopy.hint(phase: .needsPassword, hasImporter: true), FollowCopy.passwordHint)
        XCTAssertFalse(FollowCopy.passwordHint.isEmpty)
        XCTAssertEqual(FollowCopy.hint(phase: .needsPassword, hasImporter: false), "", "disabled without an importer: no hint")
        for phase in [RowFollowModel.Phase.idle, .following, .followed, .failed] {
            XCTAssertEqual(FollowCopy.hint(phase: phase, hasImporter: true), "", "\(phase) needs no hint")
        }
    }
}
