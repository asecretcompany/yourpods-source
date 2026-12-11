import XCTest
@testable import YourPods

/// What the vote tests share: an outbox over an isolated defaults suite with
/// votes already owed, and the one target they are about.
enum UltraVoteTestSupport {

    /// The account the outbox below belongs to.
    static let account = "listener@example.com"

    /// The one episode the tests vote on: addressed by its guid, never by its audio address as well.
    static func target(_ kind: UltraRatingKind, generation: Int = 1) -> UltraVoteTarget {
        UltraVoteTarget(feedUrl: "https://feeds.example.com/show.xml", guid: "ep-412", enclosureUrl: nil,
                        generation: generation, kind: kind)
    }

    /// An outbox over a book whose store is an isolated `UserDefaults` suite (removed at teardown, so nothing reaches
    /// `UserDefaults.standard`), with `.up` chosen on each of `kinds` in order, so every one is owed. The signed-in account is
    /// read from `liveAccount` at every use, so a test can switch it; the votes are written under whatever it answers when this
    /// is called, which a later account switch (the done-mark twin's `UltraAccountBox(laterAccount)`) makes differ from `account`.
    @MainActor
    static func makeOutbox(_ test: XCTestCase, pending kinds: [UltraRatingKind], liveAccount: @escaping () -> String? = { account },
                           isEnabled: @escaping () -> Bool = { true }, now: @escaping () -> Date = Date.init) throws -> UltraVoteOutbox {
        let name = "UltraVoteTestSupport.\(UUID().uuidString)"
        test.addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let book = UltraVoteBook(defaults: defaults, account: liveAccount, now: now, locale: { "en" })
        let outbox = UltraVoteOutbox(book: book, now: now, isEnabled: isEnabled)
        for kind in kinds { book.chooseUp(on: target(kind), shownLanguage: nil) }
        let writtenUnder = try XCTUnwrap(liveAccount(), "precondition: an account to write the votes under")
        XCTAssertEqual(outbox.book.pendingVotes(account: writtenUnder).map(\.target.kind), kinds, "precondition: the votes are owed")
        return outbox
    }
}
