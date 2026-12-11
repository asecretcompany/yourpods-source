import XCTest
import os
@testable import YourPods

/// The listener's own Ultra ratings: a thumbs up or down per section
/// (summary, topics, moments) of one result generation, an optional reason, kept per account in `UserDefaults`.
///
/// Pure logic over an isolated defaults suite and injected `account`, `now` and `locale` closures: no network, no sleeping.
@MainActor
final class UltraVoteBookTests: XCTestCase {

    // MARK: Fixtures and harness

    private static let account = "listener@example.com"
    private static let otherAccount = "someone.else@example.com"
    private static let start = Date(timeIntervalSince1970: 1_791_241_262)

    /// What the book sees of the world: who is signed in, what time it is, the app's language.
    @MainActor
    private final class World {
        var account: String? = UltraVoteBookTests.account
        var now = UltraVoteBookTests.start
        var locale = "de"
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "UltraVoteBookTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    private func makeBook(_ defaults: UserDefaults, _ world: World) -> UltraVoteBook {
        UltraVoteBook(defaults: defaults, account: { world.account }, now: { world.now }, locale: { world.locale })
    }

    /// The canonical target: the guid, never the audio address as well.
    private func target(_ kind: UltraRatingKind = .summary, generation: Int = 1) -> UltraVoteTarget {
        UltraVoteTarget(feedUrl: "https://feeds.example.com/show", guid: "ep-1",
                        enclosureUrl: nil, generation: generation, kind: kind)
    }

    private func subject() throws -> UltraSubject {
        try XCTUnwrap(UltraSubject(podcastUrl: "https://feeds.example.com/show", guid: "ep-1", audioUrl: "https://cdn.example.com/ep-1.mp3"))
    }

    // MARK: - A tap

    func test_aTap_setsTheRating_withTheTimeTheLocaleAndTheShownLanguage() throws {
        let world = World()
        let book = makeBook(try makeDefaults(), world)

        book.cast(.down, comment: "Wrong", on: target(), shownLanguage: "fr")

        XCTAssertEqual(book.vote(for: target()),
                       UltraVote(target: target(), rating: .down, comment: "Wrong", locale: "de", shownLanguage: "fr",
                                 updatedAt: Self.start, pending: true))
        XCTAssertEqual(book.rating(for: target()), .down)
    }

    /// The chosen thumb again clears the vote, and the clear is kept as a dated entry (a later write must win over a late
    /// drain of the older vote), with its reason gone.
    func test_tappingTheChosenThumbAgain_clearsIt_asADatedEntry_withoutTheReason() throws {
        let world = World()
        let book = makeBook(try makeDefaults(), world)
        book.chooseUp(on: target(), shownLanguage: nil)
        book.setReason("Spot on", for: target())

        world.now = Self.start.addingTimeInterval(5)
        book.chooseUp(on: target(), shownLanguage: nil)

        XCTAssertNil(book.rating(for: target()))
        let entry = try XCTUnwrap(book.vote(for: target()))
        XCTAssertNil(entry.rating)
        XCTAssertNil(entry.comment)
        XCTAssertEqual(entry.updatedAt, Self.start.addingTimeInterval(5))
        XCTAssertEqual(book.entries.count, 1)
    }

    /// Up ↔ down replaces the rating and drops the reason written for the other direction.
    func test_switchingThumb_replacesTheRating_andDropsTheReason() throws {
        let world = World()
        let book = makeBook(try makeDefaults(), world)
        book.cast(.down, comment: "Missed the main point", on: target(), shownLanguage: nil)

        world.now = Self.start.addingTimeInterval(9)
        book.chooseUp(on: target(), shownLanguage: "es")

        let entry = try XCTUnwrap(book.vote(for: target()))
        XCTAssertEqual(entry.rating, .up)
        XCTAssertNil(entry.comment)
        XCTAssertEqual(entry.shownLanguage, "es")
        XCTAssertEqual(entry.updatedAt, Self.start.addingTimeInterval(9))
    }

    /// A clear followed by a tap is a new vote, not a toggle of the cleared one.
    func test_aTapAfterAClear_votesAgain() throws {
        let book = makeBook(try makeDefaults(), World())
        book.chooseUp(on: target(), shownLanguage: nil)
        book.chooseUp(on: target(), shownLanguage: nil)
        book.chooseUp(on: target(), shownLanguage: nil)
        XCTAssertEqual(book.rating(for: target()), .up)
    }

    // MARK: - The reason

    func test_aReason_isTrimmed_aBlankOneIsNone_andItUpdatesTheTime() throws {
        let rows: [(String, String?)] = [
            ("  Slow start  ", "Slow start"), ("Line one\n", "Line one"), ("   ", nil), ("", nil), ("\n\t", nil),
        ]
        for (typed, expected) in rows {
            let world = World()
            let book = makeBook(try makeDefaults(), world)
            book.chooseUp(on: target(), shownLanguage: nil)
            world.now = Self.start.addingTimeInterval(3)

            book.setReason(typed, for: target())

            let entry = try XCTUnwrap(book.vote(for: target()))
            XCTAssertEqual(entry.comment, expected, "typed \(typed.debugDescription)")
            XCTAssertEqual(entry.updatedAt, Self.start.addingTimeInterval(3), "typed \(typed.debugDescription)")
            XCTAssertEqual(entry.rating, .up)
        }
    }

    // MARK: - A thumbs-down asks for its reason

    /// Send: the thumbs-down and its reason are one write at one stamp, so the outbox never holds a down without its reason.
    func test_aDown_isCastWithItsReason_inOneWrite() throws {
        let book = makeBook(try makeDefaults(), World())
        var fired = 0
        book.onWrite = { fired += 1 }

        book.cast(.down, comment: "  Missed the point \n", on: target(), shownLanguage: "fr")

        XCTAssertEqual(book.vote(for: target()),
                       UltraVote(target: target(), rating: .down, comment: "Missed the point", locale: "de", shownLanguage: "fr",
                                 updatedAt: Self.start, pending: true))
        XCTAssertEqual(book.pendingVotes(account: Self.account).count, 1)
        XCTAssertEqual(fired, 1, "one owed write")
    }

    /// A thumbs-down without a reason is never written, so nothing can send it.
    func test_aDownWithoutAReason_isNeverWritten() throws {
        for blank in ["", "   ", "\n\t", "\u{0}"] {
            let book = makeBook(try makeDefaults(), World())
            var fired = 0
            book.onWrite = { fired += 1 }

            book.cast(.down, comment: blank, on: target(), shownLanguage: nil)

            XCTAssertNil(book.vote(for: target()), "reason \(blank.debugDescription)")
            XCTAssertTrue(book.pendingVotes(account: Self.account).isEmpty, "reason \(blank.debugDescription)")
            XCTAssertEqual(fired, 0, "reason \(blank.debugDescription)")
        }
    }

    /// A thumbs-up is cast on the tap, its reason optional; over a stored thumbs-down it replaces it, reason and all.
    func test_anUp_isCastWithoutAReason_andReplacesAStoredDown() throws {
        let world = World()
        let book = makeBook(try makeDefaults(), world)
        book.cast(.down, comment: "Wrong host", on: target(), shownLanguage: nil)
        world.now = Self.start.addingTimeInterval(5)

        book.cast(.up, comment: nil, on: target(), shownLanguage: nil)

        let entry = try XCTUnwrap(book.vote(for: target()))
        XCTAssertEqual(entry.rating, .up)
        XCTAssertNil(entry.comment)
        XCTAssertEqual(entry.updatedAt, Self.start.addingTimeInterval(5))
        XCTAssertTrue(entry.pending)
    }

    /// A clear is a dated, owed entry with no rating (the DELETE): what a 👎 tap over a stored 👍 sends at once.
    func test_clear_writesADatedOwedClear() throws {
        let world = World()
        let book = makeBook(try makeDefaults(), world)
        book.cast(.up, comment: nil, on: target(), shownLanguage: nil)
        world.now = Self.start.addingTimeInterval(2)
        var fired = 0
        book.onWrite = { fired += 1 }

        book.clear(target())

        let entry = try XCTUnwrap(book.vote(for: target()))
        XCTAssertNil(entry.rating)
        XCTAssertNil(entry.comment)
        XCTAssertEqual(entry.updatedAt, Self.start.addingTimeInterval(2))
        XCTAssertTrue(entry.pending)
        XCTAssertEqual(fired, 1)
    }

    /// A thumbs-down's reason cannot be emptied: a blank reason leaves the reason as it was and writes nothing. A new reason
    /// replaces it as before.
    func test_aDownsReason_cannotBeEmptied() throws {
        let world = World()
        let book = makeBook(try makeDefaults(), world)
        book.cast(.down, comment: "Wrong host", on: target(), shownLanguage: nil)
        world.now = Self.start.addingTimeInterval(3)
        var fired = 0
        book.onWrite = { fired += 1 }

        book.setReason("   ", for: target())

        var entry = try XCTUnwrap(book.vote(for: target()))
        XCTAssertEqual(entry.comment, "Wrong host")
        XCTAssertEqual(entry.updatedAt, Self.start, "nothing new is owed")
        XCTAssertEqual(fired, 0)

        book.setReason("Wrong guest", for: target())
        entry = try XCTUnwrap(book.vote(for: target()))
        XCTAssertEqual(entry.comment, "Wrong guest")
        XCTAssertEqual(entry.updatedAt, Self.start.addingTimeInterval(3))
        XCTAssertEqual(fired, 1)
    }

    func test_aReason_withoutAVote_isIgnored() throws {
        let book = makeBook(try makeDefaults(), World())
        book.setReason("Never rated", for: target())
        XCTAssertNil(book.vote(for: target()))

        book.chooseUp(on: target(), shownLanguage: nil)
        book.chooseUp(on: target(), shownLanguage: nil)   // cleared
        book.setReason("After a clear", for: target())
        XCTAssertNil(try XCTUnwrap(book.vote(for: target())).comment)
    }

    /// The cap is 280 Unicode code points (agreed with the server), never `String.count`: a flag is one character and two code
    /// points. A cut drops a whole character rather than leave half a flag.
    func test_aReason_isCutAt280CodePoints_neverInsideACharacter() {
        XCTAssertEqual(UltraVote.commentLimit, 280)
        XCTAssertEqual(UltraVote.codePoints("🇩🇪"), 2)
        XCTAssertEqual(UltraVote.codePoints("é"), 1)

        let rows: [(String, String)] = [
            (String(repeating: "a", count: 280), String(repeating: "a", count: 280)),
            (String(repeating: "a", count: 281), String(repeating: "a", count: 280)),
            (String(repeating: "a", count: 279) + "🇩🇪", String(repeating: "a", count: 279)),
            (String(repeating: "a", count: 278) + "🇩🇪", String(repeating: "a", count: 278) + "🇩🇪"),
            (String(repeating: "🇳🇱", count: 141), String(repeating: "🇳🇱", count: 140)),
        ]
        for (typed, expected) in rows {
            XCTAssertEqual(UltraVote.cleanedComment(typed), expected, "\(UltraVote.codePoints(typed)) code points")
        }
    }

    // MARK: - Scope

    func test_aVote_belongsToItsGenerationAndItsKind() throws {
        let book = makeBook(try makeDefaults(), World())
        book.chooseUp(on: target(.summary, generation: 1), shownLanguage: nil)

        XCTAssertEqual(book.rating(for: target(.summary, generation: 1)), .up)
        XCTAssertNil(book.rating(for: target(.summary, generation: 2)), "a reprocessed result shows no vote")
        XCTAssertNil(book.rating(for: target(.topics, generation: 1)))
        XCTAssertNil(book.rating(for: target(.moments, generation: 1)))
    }

    /// A result with no generation cannot be rated (there is nothing to bind the vote to), and an empty guid goes as none, as
    /// on every other Ultra route (`YourPodsProClient.nonEmpty`).
    func test_aTarget_needsAGeneration_andAnEmptyGuidIsNone() {
        XCTAssertNil(UltraVoteTarget.make(feedUrl: "https://feeds.example.com/show", guid: "ep-1", enclosureUrl: nil,
                                          generation: nil, kind: .summary))
        let blank = UltraVoteTarget.make(feedUrl: "https://feeds.example.com/show", guid: "", enclosureUrl: "https://cdn.example.com/a.mp3",
                                         generation: 3, kind: .topics)
        XCTAssertEqual(blank, UltraVoteTarget(feedUrl: "https://feeds.example.com/show", guid: nil,
                                              enclosureUrl: "https://cdn.example.com/a.mp3", generation: 3, kind: .topics))
        XCTAssertNil(UltraVoteTarget.make(feedUrl: "https://feeds.example.com/show", guid: nil, enclosureUrl: nil,
                                          generation: 1, kind: .moments), "no guid and no audio address: no episode to name")
    }

    // MARK: - Targets and the wire's reason

    /// The web keys a vote the same way (`ultraVoteKey`): the guid when there is one, else the audio address, never both. The results
    /// (built from an `Episode`) and the player's chapters (built from a `QueueItem` snapshot, whose audio token can be stale) then name
    /// one vote.
    func test_aTarget_namesTheEpisodeByItsGuid_elseByItsAudio_soEveryScreenFindsTheSameVote() throws {
        let feed = "https://feeds.example.com/show.xml"
        let fromEpisode = try XCTUnwrap(UltraSubject(podcastUrl: feed, guid: "ep-412", audioUrl: "https://cdn.example.com/412.mp3?token=a"))
        let fromQueue = try XCTUnwrap(UltraSubject(podcastUrl: feed, guid: "ep-412", audioUrl: "https://cdn.example.com/412.mp3?token=b"))
        XCTAssertEqual(UltraVoteTarget.make(subject: fromEpisode, generation: 2, kind: .chapters),
                       UltraVoteTarget(feedUrl: feed, guid: "ep-412", enclosureUrl: nil, generation: 2, kind: .chapters))
        XCTAssertEqual(UltraVoteTarget.make(subject: fromEpisode, generation: 2, kind: .chapters),
                       UltraVoteTarget.make(subject: fromQueue, generation: 2, kind: .chapters))
        let noGuid = try XCTUnwrap(UltraSubject(podcastUrl: feed, guid: nil, audioUrl: "https://cdn.example.com/412.mp3"))
        XCTAssertEqual(UltraVoteTarget.make(subject: noGuid, generation: 1, kind: .summary),
                       UltraVoteTarget(feedUrl: feed, guid: nil, enclosureUrl: "https://cdn.example.com/412.mp3", generation: 1, kind: .summary))
        XCTAssertEqual(UltraVoteTarget.make(feedUrl: feed, guid: "ep-1", enclosureUrl: "https://cdn.example.com/a.mp3", generation: 1, kind: .moments),
                       UltraVoteTarget(feedUrl: feed, guid: "ep-1", enclosureUrl: nil, generation: 1, kind: .moments))
        XCTAssertNil(UltraVoteTarget.make(subject: fromEpisode, generation: nil, kind: .summary))
    }

    /// A section can be rated only on a ready answer that says ratings are open and carries a generation.
    func test_aSectionCanBeRated_onlyOnAReadyAnswerThatSaysRatingsAreOpen_table() throws {
        let s = try XCTUnwrap(UltraSubject(podcastUrl: "https://feeds.example.com/show.xml", guid: "ep-412", audioUrl: "https://cdn.example.com/412.mp3"))
        func result(_ state: UltraState = .ready, generation: Int? = 1, open: Bool = true) -> UltraEpisodeState {
            var row = UltraEpisodeState(guid: "ep-412", enclosureUrl: nil, state: state, stage: nil, delayed: nil, estimatedCredits: nil,
                                        reason: nil, generation: generation, language: nil, measuredDurationSec: nil, contentLength: nil,
                                        summary: nil, keyPoints: nil, moments: nil, transcriptUrl: nil, chaptersUrl: nil, charged: nil, cacheHit: nil)
            row.ratingsOpen = open
            return row
        }
        let rows: [(why: String, result: UltraEpisodeState?, expected: UltraVoteTarget?)] = [
            ("ready, open, a generation", result(), UltraVoteTarget(feedUrl: "https://feeds.example.com/show.xml", guid: "ep-412",
                                                                    enclosureUrl: nil, generation: 1, kind: .topics)),
            ("ratings closed", result(open: false), nil),
            ("not ready", result(.processing), nil),
            ("no generation", result(generation: nil), nil),
            ("no answer held", nil, nil),
        ]
        for row in rows { XCTAssertEqual(UltraVoteTarget.forRating(subject: s, result: row.result, kind: .topics), row.expected, row.why) }
    }

    /// The server refuses a reason holding U+0000 (`400 feedback_invalid`), which would drop the vote, so the book never keeps one.
    func test_aReason_losesEveryNullCharacter_beforeItIsTrimmed() {
        let rows: [(String, String?)] = [("a\u{0}b", "ab"), ("\u{0}", nil), ("  \u{0} Slow start \u{0}", "Slow start"), ("\u{0}\u{0}\n", nil)]
        for (typed, expected) in rows { XCTAssertEqual(UltraVote.cleanedComment(typed), expected, typed.debugDescription) }
    }

    // MARK: - What is owed to the server

    /// A write is pending and stamped in whole seconds, later than this device's last stamp and the held vote's (`nextUltraVoteStamp`).
    func test_aWrite_isPending_andStampedInWholeSeconds_laterThanTheLastAndTheHeldVote() throws {
        let world = World(); let book = makeBook(try makeDefaults(), world)
        XCTAssertEqual(UltraVoteTarget.make(subject: try subject(), generation: 1, kind: .summary), target())
        world.now = Self.start.addingTimeInterval(0.6)
        book.chooseUp(on: target(), shownLanguage: nil)
        XCTAssertEqual(book.vote(for: target())?.updatedAt, Self.start, "the fraction is cut: the server compares whole seconds")
        XCTAssertEqual(book.vote(for: target())?.pending, true)
        book.cast(.down, comment: "Wrong", on: target(), shownLanguage: nil)
        XCTAssertEqual(book.vote(for: target())?.updatedAt, Self.start + 1, "two writes in one second are a second apart")
        book.setReason("Late", for: target())
        XCTAssertEqual(book.vote(for: target())?.updatedAt, Self.start + 2)
        let sent = try XCTUnwrap(book.vote(for: target()))
        book.adoptAnswer(UltraFeedbackVote(kind: .summary, rating: .up, comment: nil, clientUpdatedAt: Self.start + 90), sent: sent, account: Self.account)
        book.cast(.down, comment: "Wrong", on: target(), shownLanguage: nil)
        XCTAssertEqual(book.vote(for: target())?.updatedAt, Self.start + 91, "later than the vote the server holds (it clamps up to 2 minutes ahead)")
        // A write the server refused is settled; a read then brings an older vote. The next write is still later than this device's last.
        world.now = Self.start + 200
        book.chooseUp(on: target(), shownLanguage: nil)
        book.settle(try XCTUnwrap(book.vote(for: target())), account: Self.account)
        book.merge([UltraFeedbackVote(kind: .summary, rating: .down, comment: nil, clientUpdatedAt: Self.start + 150)],
                   subject: try subject(), generation: 1, readStartedAt: book.writeMark)
        book.cast(.down, comment: "Wrong", on: target(), shownLanguage: nil)
        XCTAssertEqual(book.vote(for: target())?.updatedAt, Self.start + 201)
    }

    func test_anAnswer_isAdoptedAsIs_whenTheSentVoteIsStillTheLatest() throws {
        let book = makeBook(try makeDefaults(), World())
        book.chooseUp(on: target(), shownLanguage: "fr")
        let sent = try XCTUnwrap(book.vote(for: target()))
        book.adoptAnswer(UltraFeedbackVote(kind: .summary, rating: .down, comment: "Written on the web", clientUpdatedAt: Self.start + 30),
                         sent: sent, account: Self.account)
        XCTAssertEqual(book.vote(for: target()), UltraVote(target: target(), rating: .down, comment: "Written on the web", locale: "de",
                                                           shownLanguage: "fr", updatedAt: Self.start + 30, pending: false),
                       "the vote now stored, never inferred from the stamps")
        XCTAssertEqual(book.pendingVotes(account: Self.account), [])
    }

    /// An answer never replaces a write made while it was in flight.
    func test_anAnswer_neverReplacesAWriteMadeWhileItWasInFlight() throws {
        let world = World(); let book = makeBook(try makeDefaults(), world)
        book.chooseUp(on: target(), shownLanguage: nil)
        let sent = try XCTUnwrap(book.vote(for: target()))
        book.cast(.down, comment: "Wrong", on: target(), shownLanguage: nil)              // the listener changes their mind while the up is on the wire
        book.adoptAnswer(UltraFeedbackVote(kind: .summary, rating: .up, comment: nil, clientUpdatedAt: Self.start), sent: sent, account: Self.account)
        XCTAssertEqual(book.vote(for: target())?.rating, .down)
        XCTAssertEqual(book.vote(for: target())?.pending, true, "the newer write still goes out")
        book.settle(sent, account: Self.account)
        XCTAssertEqual(book.vote(for: target())?.pending, true, "settling the older send leaves the newer write owed")
        book.settle(try XCTUnwrap(book.vote(for: target())), account: Self.account)
        XCTAssertEqual(book.vote(for: target())?.pending, false)
        XCTAssertEqual(book.vote(for: target())?.rating, .down, "a refused vote stays as the listener left it")
    }

    func test_pendingVotes_areTheAccountsOwn_oldestWriteFirst_andSurviveARelaunch() throws {
        let defaults = try makeDefaults(); let world = World(); let book = makeBook(defaults, world)
        book.chooseUp(on: target(.moments), shownLanguage: nil)
        world.now += 5; book.cast(.down, comment: "Wrong", on: target(.summary), shownLanguage: nil)
        world.account = Self.otherAccount; book.chooseUp(on: target(.topics), shownLanguage: nil)
        XCTAssertEqual(book.pendingVotes(account: Self.account).map(\.target.kind), [.moments, .summary])
        XCTAssertEqual(book.pendingVotes(account: Self.otherAccount).map(\.target.kind), [.topics])
        XCTAssertEqual(makeBook(defaults, world).pendingVotes(account: Self.account).map(\.target.kind), [.moments, .summary],
                       "what is owed survives a relaunch")
    }

    /// The served vote is at start+10 (a whole second). Each row starts from an empty book.
    func test_aRead_mergesTheServedVotes_lastWriteWinsOnTheWholeSecond_table() throws {
        let served = UltraFeedbackVote(kind: .moments, rating: .down, comment: "Cut off", clientUpdatedAt: Self.start + 10)
        typealias Local = (rating: UltraRating, at: TimeInterval, pending: Bool)
        typealias Want = (rating: UltraRating?, comment: String?, at: TimeInterval, pending: Bool)
        let rows: [(why: String, local: Local?, listed: Bool, want: Want?)] = [
            ("nothing held: the served vote is taken, not owed", nil, true, (.down, "Cut off", 10, false)),
            ("an owed vote a second older loses", (.up, 9, true), true, (.down, "Cut off", 10, false)),
            ("an owed vote in the same second wins: an equal stamp applies on the server", (.up, 10.7, true), true, (.up, nil, 10, true)),
            ("an owed newer vote wins", (.up, 11, true), true, (.up, nil, 11, true)),
            ("a vote already answered yields to the server's", (.up, 20, false), true, (.down, "Cut off", 10, false)),
            ("an owed vote the server does not list is left for the wire to decide", (.up, 5, true), false, (.up, nil, 5, true)),
            ("an answered vote the server no longer lists reads as cleared", (.up, 5, false), false, (nil, nil, 5, false)),
            ("nothing held, nothing served: nothing is written", nil, false, nil),
        ]
        for row in rows {
            let world = World(); let book = makeBook(try makeDefaults(), world)
            if let local = row.local {
                world.now = Self.start + local.at
                book.chooseUp(on: target(.moments), shownLanguage: nil)
                if !local.pending { book.settle(try XCTUnwrap(book.vote(for: target(.moments))), account: Self.account) }
            }
            book.merge(row.listed ? [served] : [], subject: try subject(), generation: 1, readStartedAt: book.writeMark)
            let got = book.vote(for: target(.moments))
            XCTAssertEqual(got?.rating, row.want?.rating, row.why)
            XCTAssertEqual(got?.comment, row.want?.comment, row.why)
            XCTAssertEqual(got.map { $0.updatedAt.timeIntervalSince(Self.start) }, row.want?.at, row.why)
            XCTAssertEqual(got?.pending, row.want?.pending, row.why)
            if row.want == nil { XCTAssertEqual(book.entries, [], row.why) }
        }

        // The language rows: a served vote never carries `locale` or `shownLanguage`, and absent means unknown, not
        // none. A read of the very write this device holds (same whole second, same rating) keeps what that vote was shown in,
        // so a later reason is sent with it; any other served write is taken whole.
        typealias Served = (rating: UltraRating, comment: String?, at: TimeInterval)
        let languageRows: [(why: String, served: Served, keepsLanguage: Bool, writes: Bool)] = [
            ("the same write read back keeps its language, and nothing is written", (.down, nil, 10), true, false),
            ("the same second and rating with a reason the server holds: the reason is taken, the language kept", (.down, "Cut off", 10), true, true),
            ("a later second is another write: taken whole", (.down, nil, 11), false, true),
            ("another rating in the same second is another write: taken whole", (.up, nil, 10), false, true),
        ]
        for row in languageRows {
            let world = World(); let book = makeBook(try makeDefaults(), world)
            world.now = Self.start + 10
            book.cast(.down, comment: "Wrong", on: target(.moments), shownLanguage: "fr")
            let sent = try XCTUnwrap(book.vote(for: target(.moments)))
            book.adoptAnswer(UltraFeedbackVote(kind: .moments, rating: .down, comment: nil, clientUpdatedAt: Self.start + 10),
                             sent: sent, account: Self.account)
            world.locale = "en"                                              // the app's language moved on since the tap
            let before = book.entries
            let changes = OSAllocatedUnfairLock(initialState: 0)
            withObservationTracking { _ = book.entries } onChange: { changes.withLock { $0 += 1 } }
            book.merge([UltraFeedbackVote(kind: .moments, rating: row.served.rating, comment: row.served.comment,
                                          clientUpdatedAt: Self.start + row.served.at)],
                       subject: try subject(), generation: 1, readStartedAt: book.writeMark)
            let got = try XCTUnwrap(book.vote(for: target(.moments)))
            XCTAssertEqual(got.shownLanguage, row.keepsLanguage ? "fr" : nil, row.why)
            XCTAssertEqual(got.locale, row.keepsLanguage ? "de" : "en", row.why)
            XCTAssertEqual(got.rating, row.served.rating, row.why)
            XCTAssertEqual(got.comment, row.served.comment, row.why)
            XCTAssertEqual(got.updatedAt, Self.start + row.served.at, row.why)
            XCTAssertFalse(got.pending, row.why)
            XCTAssertEqual(changes.withLock { $0 }, row.writes ? 1 : 0, row.why)
            if !row.writes { XCTAssertEqual(book.entries, before, row.why) }
        }
    }

    /// A read that started before a vote was applied must not overwrite it, at that generation only.
    func test_aVoteAppliedAfterTheReadStarted_isKept_atItsGeneration_andANewGenerationIsTakenAsServed() throws {
        let book = makeBook(try makeDefaults(), World())
        let mark = book.writeMark                                          // the read leaves here
        book.chooseUp(on: target(.moments, generation: 1), shownLanguage: nil)
        let newer = UltraFeedbackVote(kind: .moments, rating: .down, comment: nil, clientUpdatedAt: Self.start + 500)
        book.merge([newer], subject: try subject(), generation: 1, readStartedAt: mark)
        XCTAssertEqual(book.rating(for: target(.moments, generation: 1)), .up, "applied after the read started: kept, whatever the stamps")
        book.merge([newer], subject: try subject(), generation: 2, readStartedAt: mark)
        XCTAssertEqual(book.rating(for: target(.moments, generation: 2)), .down, "a new generation is taken as served")
        XCTAssertEqual(book.rating(for: target(.moments, generation: 1)), .up, "the old generation's vote is left to its drain, which meets a 409")
        // An adopted answer counts as applied too.
        let mark2 = book.writeMark
        let sent = try XCTUnwrap(book.vote(for: target(.moments, generation: 1)))
        book.adoptAnswer(UltraFeedbackVote(kind: .moments, rating: .up, comment: "Kept", clientUpdatedAt: Self.start), sent: sent, account: Self.account)
        book.merge([newer], subject: try subject(), generation: 1, readStartedAt: mark2)
        XCTAssertEqual(book.vote(for: target(.moments, generation: 1))?.comment, "Kept")
    }

    /// Only the thumbs row's writes go out; an answer or a read never fires a send.
    func test_onWrite_firesForATapAndAReason_neverForAnAnswerOrARead() throws {
        let book = makeBook(try makeDefaults(), World())
        var fired = 0
        book.onWrite = { fired += 1 }
        book.chooseUp(on: target(), shownLanguage: nil)
        book.setReason("Fine", for: target())
        book.setReason("No vote here", for: target(.topics))             // ignored: no vote on topics
        XCTAssertEqual(fired, 2)
        let sent = try XCTUnwrap(book.vote(for: target()))
        book.adoptAnswer(UltraFeedbackVote(kind: .summary, rating: .up, comment: "Fine", clientUpdatedAt: Self.start + 1), sent: sent, account: Self.account)
        book.merge([UltraFeedbackVote(kind: .moments, rating: .down, comment: nil, clientUpdatedAt: Self.start)], subject: try subject(),
                   generation: 1, readStartedAt: book.writeMark)
        XCTAssertEqual(fired, 2)
        XCTAssertEqual(book.pendingVotes(account: Self.account), [], "a merge never makes anything owed")
    }

    /// Every log line of the vote path says `⟦ULTRA⟧ vote` and none names the reason (`comment`), so a reason never reaches a log.
    static let voteLogFiles = ["YourPods/YourPods/State/Ultra/UltraVoteBook.swift", "YourPods/YourPods/State/Ultra/UltraVoteOutbox.swift"]

    func test_theVoteLogs_sayVote_andNeverCarryTheReason() throws {
        var root = URL(fileURLWithPath: #filePath); root.deleteLastPathComponent(); root.deleteLastPathComponent()
        var seen = 0
        for path in Self.voteLogFiles {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            for line in source.split(separator: "\n") where line.range(of: #"logger\.(debug|info|notice|error|fault)\("#, options: .regularExpression) != nil {
                seen += 1
                XCTAssertTrue(line.contains("\"⟦ULTRA⟧ vote"), "\(path): \(line)")
                XCTAssertFalse(line.contains("comment"), "\(path): a log line names the reason: \(line)")
            }
        }
        XCTAssertGreaterThan(seen, 3, "the scan found almost no log lines: it has stopped matching")
    }

    // MARK: - Accounts and storage

    func test_votes_areKeptPerAccount() throws {
        let world = World()
        let book = makeBook(try makeDefaults(), world)
        book.chooseUp(on: target(), shownLanguage: nil)

        world.account = Self.otherAccount
        XCTAssertNil(book.rating(for: target()))
        book.cast(.down, comment: "Wrong", on: target(), shownLanguage: nil)

        world.account = Self.account
        XCTAssertEqual(book.rating(for: target()), .up)
        world.account = Self.otherAccount
        XCTAssertEqual(book.rating(for: target()), .down)
    }

    func test_withNoAccount_aTapIsDropped() throws {
        let world = World()
        world.account = nil
        let book = makeBook(try makeDefaults(), world)
        book.chooseUp(on: target(), shownLanguage: nil)
        XCTAssertNil(book.rating(for: target()))
        XCTAssertEqual(book.entries, [])
    }

    func test_votes_surviveARelaunch() throws {
        let defaults = try makeDefaults()
        let world = World()
        makeBook(defaults, world).cast(.down, comment: "Wrong", on: target(.moments), shownLanguage: "it")
        let relaunched = makeBook(defaults, world)
        XCTAssertEqual(relaunched.vote(for: target(.moments)),
                       UltraVote(target: target(.moments), rating: .down, comment: "Wrong", locale: "de", shownLanguage: "it",
                                 updatedAt: Self.start, pending: true))
    }

    func test_atMostCapEntriesAreKept_theOldestGoFirst() throws {
        let world = World()
        let book = makeBook(try makeDefaults(), world)
        for n in 0...UltraVoteBook.cap {
            world.now = Self.start.addingTimeInterval(TimeInterval(n))
            book.chooseUp(on: target(generation: n + 1), shownLanguage: nil)
        }
        XCTAssertEqual(book.entries.count, UltraVoteBook.cap)
        XCTAssertNil(book.rating(for: target(generation: 1)), "the oldest went first")
        XCTAssertEqual(book.rating(for: target(generation: UltraVoteBook.cap + 1)), .up)
        XCTAssertEqual(book.entries.first?.target.generation, 2, "entries run oldest first")
    }

    func test_anUnreadableStoredValue_readsAsEmpty() throws {
        let defaults = try makeDefaults()
        defaults.set(Data("not json".utf8), forKey: "ultraVotes_\(Self.account)")
        let book = makeBook(defaults, World())
        XCTAssertEqual(book.entries, [])
        book.chooseUp(on: target(), shownLanguage: nil)
        XCTAssertEqual(book.rating(for: target()), .up)
    }

    // MARK: - Observation

    /// The thumbs row redraws from `rating(for:)`, so a tap must notify an observer of it.
    func test_aTap_notifiesAnObserverOfTheRating() throws {
        let book = makeBook(try makeDefaults(), World())
        let changed = expectation(description: "the rating's observer was told")
        withObservationTracking { _ = book.rating(for: target()) } onChange: { changed.fulfill() }
        book.chooseUp(on: target(), shownLanguage: nil)
        wait(for: [changed], timeout: 1)
    }
}
