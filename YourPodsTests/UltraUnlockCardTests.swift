import XCTest
@testable import YourPods

/// Builders shared by the card's pure tests. `UltraEpisodeState` has eighteen fields and no defaulted initializer; the tests vary three.
private enum UltraCardFixtures {
    static let feed = UltraFeedInfo(supported: true, reason: nil)
    static let refill = Date(timeIntervalSince1970: 1_793_523_600)

    static func episode(_ state: UltraState, estimated: Int? = nil, generation: Int? = nil) -> UltraEpisodeState {
        UltraEpisodeState(guid: "ep-1", enclosureUrl: nil, state: state, stage: nil, delayed: nil, estimatedCredits: estimated,
                          reason: nil, generation: generation, language: nil, measuredDurationSec: nil, contentLength: nil,
                          summary: nil, keyPoints: nil, moments: nil, transcriptUrl: nil, chaptersUrl: nil, charged: nil, cacheHit: nil)
    }
}

/// What a press of the card's button does, Try again included.
final class UltraUnlockActionTests: XCTestCase {

    private let sixtySix = UltraUnlockFigures(cost: 66, lengthKnown: true, already: false, balance: 100)

    private func unlock(cost: Int = 66, lengthKnown: Bool = true, already: Bool = false, balance: Double = 100) -> UltraCardState {
        .unlock(cost: cost, lengthKnown: lengthKnown, already: already, balance: balance)
    }

    func test_decide_table() {
        let rows: [(name: String, state: UltraCardState, instant: Bool, limited: Bool, retry: UltraUnlockFigures?, expected: UltraUnlockAction)] = [
            ("unlock asks first", unlock(), false, false, nil,
             .confirm(cost: 66, lengthKnown: true, already: false, balance: 100)),
            ("unlock with an unknown length asks, and says so", unlock(cost: 60, lengthKnown: false), false, false, nil,
             .confirm(cost: 60, lengthKnown: false, already: false, balance: 100)),
            ("an already processed episode asks, with the discount flag", unlock(cost: 7, already: true), false, false, nil,
             .confirm(cost: 7, lengthKnown: true, already: true, balance: 100)),
            ("instant unlocks at once", unlock(), true, false, nil, .unlockNow),
            ("a cost of zero unlocks at once", unlock(cost: 0), false, false, nil, .unlockNow),
            ("EDGE: a cost of zero on an unknown length is a guess, so it still asks", unlock(cost: 0, lengthKnown: false), false, false, nil,
             .confirm(cost: 0, lengthKnown: false, already: false, balance: 100)),
            ("EDGE: instant unlocks an unknown length of zero too", unlock(cost: 0, lengthKnown: false), true, false, nil, .unlockNow),
            ("rate limited does nothing", unlock(), false, true, nil, .none),
            ("rate limited beats instant", unlock(), true, true, nil, .none),
            ("rate limited beats a zero cost", unlock(cost: 0), false, true, nil, .none),
            ("try again asks with the retry figures", .failed(reason: nil), false, false, sixtySix,
             .confirm(cost: 66, lengthKnown: true, already: false, balance: 100)),
            ("try again, instant, needs no figures", .failed(reason: "feed_unreachable"), true, false, nil, .unlockNow),
            ("try again at a zero cost unlocks at once", .failed(reason: nil), false, false,
             UltraUnlockFigures(cost: 0, lengthKnown: true, already: true, balance: 100), .unlockNow),
            ("EDGE: try again at a zero cost on an unknown length still asks", .failed(reason: nil), false, false,
             UltraUnlockFigures(cost: 0, lengthKnown: false, already: false, balance: 100),
             .confirm(cost: 0, lengthKnown: false, already: false, balance: 100)),
            ("try again, rate limited", .failed(reason: nil), false, true, sixtySix, .none),
            ("try again, instant but rate limited", .failed(reason: nil), true, true, nil, .none),
            ("EDGE: try again with no figures fails closed", .failed(reason: nil), false, false, nil, .none),
        ]
        for row in rows {
            XCTAssertEqual(UltraUnlockAction.decide(state: row.state, instant: row.instant, rateLimited: row.limited,
                                                    retryFigures: row.retry),
                           row.expected, row.name)
        }
    }

    func test_decide_everyOtherState_doesNothing_whateverTheFlagsAndFigures() {
        let inert: [UltraCardState] = [
            .hidden, .working(stage: "queued", delayed: false), .ready(charged: 66),
            .unavailable(reason: "private_feed"), .credits(balance: 3, needed: 66, refillAt: nil),
        ]
        for state in inert {
            for instant in [false, true] {
                for limited in [false, true] {
                    XCTAssertEqual(UltraUnlockAction.decide(state: state, instant: instant, rateLimited: limited, retryFigures: sixtySix),
                                   .none, "\(state), instant \(instant), limited \(limited)")
                }
            }
        }
    }

    func test_decide_withoutRetryFigures_keepsTheContractsThreeArgumentCall() {
        XCTAssertEqual(UltraUnlockAction.decide(state: unlock(), instant: false, rateLimited: false),
                       .confirm(cost: 66, lengthKnown: true, already: false, balance: 100))
    }
}

/// The card's memory of having seen the episode unready: the first time the feed value is present and the
/// episode's state is not `ready`; it never goes back.
final class UltraCardMemoryTests: XCTestCase {

    func test_sawUnready_table() {
        let feed = UltraCardFixtures.feed
        let rows: [(name: String, previous: Bool, feed: UltraFeedInfo?, episode: UltraEpisodeState?, expected: Bool)] = [
            ("nothing yet: no feed value", false, nil, nil, false),
            ("a feed value and an episode the server does not know", false, feed, nil, true),
            ("available", false, feed, UltraCardFixtures.episode(.available), true),
            ("processing", false, feed, UltraCardFixtures.episode(.processing), true),
            ("failed", false, feed, UltraCardFixtures.episode(.failed), true),
            ("unavailable", false, feed, UltraCardFixtures.episode(.unavailable), true),
            ("a state word the app does not know", false, feed, UltraCardFixtures.episode(.unknown("later")), true),
            ("ready before the sheet opened: no card", false, feed, UltraCardFixtures.episode(.ready), false),
            ("ready, but the feed has not arrived", false, nil, UltraCardFixtures.episode(.ready), false),
            ("an unready episode, but the feed has not arrived", false, nil, UltraCardFixtures.episode(.available), false),
            ("it never goes back: ready after unready", true, feed, UltraCardFixtures.episode(.ready), true),
            ("it never goes back: the feed value gone", true, nil, nil, true),
        ]
        for row in rows {
            XCTAssertEqual(UltraCardMemory.sawUnready(previous: row.previous, feed: row.feed, episode: row.episode),
                           row.expected, row.name)
        }
    }
}

/// The card's and the confirmation's words.
final class UltraCardCopyTests: XCTestCase {

    private static let balance = 4_815.0
    /// With `balance`, exactly half: the card and the confirmation read "50% left".
    private static let allowance = 9_630.0

    private func sentence(_ reason: String?) -> String { String(localized: UltraReasonCopy.sentence(for: reason)) }
    private func stage(_ word: String) -> String { String(localized: UltraReasonCopy.stageWord(for: word)) }

    private let workingNote = "You can close this; we'll tell you when it's ready."
    private let slow = "This is taking longer than usual. Your allowance is only used when it finishes."
    private let alreadyProcessed = "Already processed, so it is ready at once and uses less of your allowance."

    func test_heading_isTheStatesTitle() {
        let rows: [(UltraCardState, String)] = [
            (.hidden, ""),
            (.unlock(cost: 66, lengthKnown: true, already: false, balance: 100), "Unlock with Ultra"),
            (.working(stage: "queued", delayed: false), "Working on it"),
            (.ready(charged: 66), "Ready"),
            (.failed(reason: nil), "This episode couldn't be processed"),
            (.unavailable(reason: "private_feed"), "Ultra can't process this episode"),
            (.credits(balance: 3, needed: 66, refillAt: nil), "Not enough allowance left"),
        ]
        for (state, expected) in rows {
            XCTAssertEqual(UltraCardCopy.heading(for: state), expected, "\(state)")
        }
    }

    func test_bodyLines_perState() {
        let what = "A transcript with speaker names, chapters, a summary, key points and the best moments."
        let rows: [(name: String, state: UltraCardState, expected: [String])] = [
            ("unlock", .unlock(cost: 66, lengthKnown: true, already: false, balance: Self.balance),
             [what, "Uses part of your allowance · 50% left", "Ready in a few minutes."]),
            ("unlock, already processed", .unlock(cost: 7, lengthKnown: true, already: true, balance: Self.balance),
             [what, "Uses part of your allowance · 50% left", alreadyProcessed]),
            ("working", .working(stage: "transcribing", delayed: false), [stage("transcribing"), workingNote]),
            ("working, delayed", .working(stage: "transcribing", delayed: true), [stage("transcribing"), slow, workingNote]),
            ("working, an unknown stage reads as queued", .working(stage: "warming-up", delayed: false), [stage("queued"), workingNote]),
            ("ready draws nothing else", .ready(charged: 66), []),
            ("failed", .failed(reason: "feed_unreachable"), [sentence("feed_unreachable"), "You were not charged."]),
            ("failed, no reason", .failed(reason: nil), [sentence(nil), "You were not charged."]),
            ("failed, worker unavailable", .failed(reason: "worker_unavailable"),
             ["Ultra was unavailable for a while, so this episode wasn't processed. Try again now.", "You were not charged."]),
            ("unavailable", .unavailable(reason: "private_feed"), [sentence("private_feed")]),
            ("credits", .credits(balance: 3, needed: 66, refillAt: UltraCardFixtures.refill),
             [UltraReasonCopy.creditsBody(refillAt: UltraCardFixtures.refill)]),
            ("credits, no date", .credits(balance: 3, needed: 66, refillAt: nil), [UltraReasonCopy.creditsBody(refillAt: nil)]),
            ("hidden", .hidden, []),
        ]
        for row in rows {
            XCTAssertEqual(UltraCardCopy.bodyLines(for: row.state, allowance: Self.allowance), row.expected, row.name)
        }
        // No usable allowance: the unlock card says what the episode uses, and nothing about what is left.
        let noAllowanceRows: [(name: String, state: UltraCardState, expected: [String])] = [
            ("unlock, no allowance", .unlock(cost: 66, lengthKnown: true, already: false, balance: Self.balance),
             [what, "Uses part of your allowance", "Ready in a few minutes."]),
        ]
        for row in noAllowanceRows {
            XCTAssertEqual(UltraCardCopy.bodyLines(for: row.state, allowance: nil), row.expected, row.name)
        }
    }

    /// A free unlock (a showcase podcast on an Ultra account) says "Free" where the share of the allowance would be, and no share.
    func test_aFreeUnlockCard_saysFree_andNoShare() {
        let what = "A transcript with speaker names, chapters, a summary, key points and the best moments."
        let eta = "Ready in a few minutes."
        let fresh = UltraCardCopy.bodyLines(for: .unlock(cost: 0, lengthKnown: true, already: false, balance: 10), allowance: 100, free: true)
        XCTAssertEqual(fresh, [what, "Free", eta])
        XCTAssertFalse(fresh.contains { $0.contains("%") }, "no share is named: \(fresh)")

        let already = UltraCardCopy.bodyLines(for: .unlock(cost: 0, lengthKnown: true, already: true, balance: 10), allowance: 100, free: true)
        XCTAssertEqual(already, [what, "Free"], "an episode already processed needs no ETA line, and says nothing about using less")
        XCTAssertFalse(already.contains { $0.contains("%") })

        // `free` touches the unlock card alone: every other state reads the same with it on.
        let others: [UltraCardState] = [
            .working(stage: "transcribing", delayed: true), .ready(charged: nil), .failed(reason: "feed_unreachable"),
            .unavailable(reason: "private_feed"), .credits(balance: 3, needed: 66, refillAt: nil), .hidden,
        ]
        for state in others {
            XCTAssertEqual(UltraCardCopy.bodyLines(for: state, allowance: Self.allowance, free: true),
                           UltraCardCopy.bodyLines(for: state, allowance: Self.allowance), "\(state)")
        }
        // And an ordinary unlock card is as it was.
        XCTAssertEqual(UltraCardCopy.bodyLines(for: .unlock(cost: 66, lengthKnown: true, already: false, balance: Self.balance),
                                               allowance: Self.allowance, free: false),
                       [what, "Uses part of your allowance · 50% left", eta])
    }

    /// The app now sends the notice (the old note promised none): the note is the web's sentence again.
    func test_theWorkingNote_promisesTheNotice() {
        XCTAssertEqual(UltraCardCopy.workingNote, workingNote)
        XCTAssertNotNil(UltraCardCopy.workingNote.range(of: "(?i)tell\\s+you", options: .regularExpression))
    }

    /// No string names the episode's cost: not the card, not the confirmation's title or message (only
    /// `charged` may be shown, and the ready card shows none).
    func test_theEpisodesCost_isNamedNowhere() {
        let states: [UltraCardState] = [
            .unlock(cost: 7_331, lengthKnown: true, already: false, balance: Self.balance),
            .unlock(cost: 7_331, lengthKnown: false, already: true, balance: Self.balance),
            .credits(balance: 3, needed: 7_331, refillAt: UltraCardFixtures.refill),
            .ready(charged: 7_331), .failed(reason: nil), .unavailable(reason: nil),
            .working(stage: "queued", delayed: true),
        ]
        for state in states {
            let text = ([UltraCardCopy.heading(for: state)] + UltraCardCopy.bodyLines(for: state, allowance: Self.allowance))
                .joined(separator: "\n")
            XCTAssertNil(text.range(of: #"7\D?331"#, options: .regularExpression), "\(state): \(text)")
        }
        let figures = UltraUnlockFigures(cost: 7_331, lengthKnown: true, already: true, balance: Self.balance)
        let confirmation = [UltraCardCopy.confirmTitle, UltraCardCopy.confirmMessage(figures, allowance: Self.allowance) ?? ""]
            .joined(separator: "\n")
        XCTAssertNil(confirmation.range(of: #"7\D?331"#, options: .regularExpression), "the confirmation: \(confirmation)")
    }

    func test_theCostLine_saysThePercentLeft_neverAFigure_andNothingWithoutAnAllowance() {
        XCTAssertEqual(UltraCardCopy.costLine(balance: 49_937.9, allowance: 100_000), "Uses part of your allowance · 50% left")
        XCTAssertEqual(UltraCardCopy.costLine(balance: -3.5, allowance: 2_000), "Uses part of your allowance · 0% left")
        XCTAssertEqual(UltraCardCopy.costLine(balance: 1_934, allowance: nil), "Uses part of your allowance", "EDGE: no allowance, no suffix")
        XCTAssertEqual(UltraCardCopy.costLine(balance: 1_934, allowance: 0), "Uses part of your allowance", "EDGE: a zero allowance, no suffix")
        XCTAssertFalse(UltraCardCopy.costLine(balance: 49_937.9, allowance: 100_000).contains(49_937.formatted()), "no figure of what is left")
    }

    // MARK: The confirmation

    func test_confirmTitle_namesNoCost() {
        XCTAssertEqual(UltraCardCopy.confirmTitle, "Use part of your allowance?")
    }

    func test_confirmMessage_saysThePercentLeft_andAddsTheDiscountWhenAlreadyProcessed() {
        let rows: [(name: String, balance: Double, allowance: Double?, already: Bool, expected: String?)] = [
            ("plain", 1_000, 4_000, false, "25% left"),
            ("already processed", 1_000, 4_000, true, "25% left\n\(alreadyProcessed)"),
            ("EDGE: a negative balance reads 0%", -3.5, 4_000, false, "0% left"),
            ("EDGE: no allowance says nothing", 1_000, nil, false, nil),
            ("EDGE: no allowance, already processed", 1_000, nil, true, alreadyProcessed),
        ]
        for row in rows {
            let figures = UltraUnlockFigures(cost: 1_234, lengthKnown: true, already: row.already, balance: row.balance)
            XCTAssertEqual(UltraCardCopy.confirmMessage(figures, allowance: row.allowance), row.expected, row.name)
        }
    }

    func test_noCardString_saysHold() {
        let figures = UltraUnlockFigures(cost: 66, lengthKnown: true, already: true, balance: 100)
        var strings = [UltraCardCopy.confirmTitle, UltraCardCopy.confirmMessage(figures, allowance: 2_000) ?? "", UltraCardCopy.unlock]
        for state in [UltraCardState.hidden, .unlock(cost: 66, lengthKnown: true, already: true, balance: 100),
                      .working(stage: "queued", delayed: true), .ready(charged: nil), .failed(reason: nil),
                      .unavailable(reason: nil), .credits(balance: 3, needed: 66, refillAt: nil)] {
            strings.append(UltraCardCopy.heading(for: state))
            strings += UltraCardCopy.bodyLines(for: state, allowance: 2_000)
        }
        for string in strings {
            XCTAssertNil(string.range(of: #"(?i)\bhold(ing)?\b"#, options: .regularExpression), string)
        }
    }

    // MARK: Announcements (the web's aria-live)

    func test_announcement_speaksOnlyAChangeToReadyFailedOrCreditsWhileTheCardIsOnScreen() {
        let unlock = UltraCardState.unlock(cost: 66, lengthKnown: true, already: false, balance: 100)
        let working = UltraCardState.working(stage: "queued", delayed: false)
        let credits = UltraCardState.credits(balance: 3, needed: 66, refillAt: nil)
        let rows: [(name: String, old: UltraCardState, new: UltraCardState, expected: String?)] = [
            ("working to ready", working, .ready(charged: 66), "Ready"),
            ("working to failed", working, .failed(reason: nil), "This episode couldn't be processed"),
            ("unlock to credits", unlock, credits, "Not enough allowance left"),
            ("unlock to working", unlock, working, nil),
            ("working to unavailable", working, .unavailable(reason: "blocked"), nil),
            ("failed to working (Try again)", .failed(reason: nil), working, nil),
            ("failed again after Try again", working, .failed(reason: "feed_unreachable"), "This episode couldn't be processed"),
            ("EDGE: appearing is not a change on screen", .hidden, .ready(charged: 66), nil),
            ("EDGE: appearing as failed", .hidden, .failed(reason: nil), nil),
            ("EDGE: the same kind with other figures", credits, .credits(balance: 2, needed: 66, refillAt: nil), nil),
            ("EDGE: the same kind with another reason", .failed(reason: "a"), .failed(reason: "b"), nil),
            ("EDGE: going away", .failed(reason: nil), .hidden, nil),
        ]
        for row in rows {
            XCTAssertEqual(UltraCardCopy.announcement(from: row.old, to: row.new), row.expected, row.name)
        }
    }

    // MARK: A confirmation outlives only its own kind of card

    /// The card keeps a confirmation on screen only while the card stays the kind that raised it: any other path that moves the card
    /// (another device unlocks the episode, the poll reaches Working or Ready, a refusal arrives) leaves the dialog offering a spend the
    /// card no longer offers. A change of figures within a kind is the same card.
    func test_sameKind_isTrueWithinAKindWhateverItsFigures_andFalseForAnyOtherChange() {
        let unlock = UltraCardState.unlock(cost: 66, lengthKnown: true, already: false, balance: 100)
        let working = UltraCardState.working(stage: "queued", delayed: false)
        let ready = UltraCardState.ready(charged: 66)
        let failed = UltraCardState.failed(reason: nil)
        let unavailable = UltraCardState.unavailable(reason: "blocked")
        let credits = UltraCardState.credits(balance: 3, needed: 66, refillAt: nil)
        let kinds: [UltraCardState] = [.hidden, unlock, working, ready, failed, unavailable, credits]
        for (i, a) in kinds.enumerated() {
            for (j, b) in kinds.enumerated() {
                XCTAssertEqual(UltraCardCopy.sameKind(a, b), i == j, "\(a) then \(b)")
            }
        }
        let rows: [(name: String, old: UltraCardState, new: UltraCardState)] = [
            ("unlock with other figures", unlock, .unlock(cost: 7, lengthKnown: false, already: true, balance: 2)),
            ("failed with another reason", .failed(reason: "a"), .failed(reason: "b")),
            ("working at another stage", working, .working(stage: "transcribing", delayed: true)),
            ("ready with a charge", .ready(charged: nil), ready),
            ("unavailable with another reason", unavailable, .unavailable(reason: nil)),
            ("credits with another balance", credits, .credits(balance: 2, needed: 70, refillAt: UltraCardFixtures.refill)),
        ]
        for row in rows {
            XCTAssertTrue(UltraCardCopy.sameKind(row.old, row.new), row.name)
        }
        // The paths the confirmation can meet while it is up.
        XCTAssertFalse(UltraCardCopy.sameKind(unlock, working), "another path starts the unlock")
        XCTAssertFalse(UltraCardCopy.sameKind(unlock, ready), "a cache hit finishes at once")
        XCTAssertFalse(UltraCardCopy.sameKind(unlock, failed), "a refusal arrives")
        XCTAssertFalse(UltraCardCopy.sameKind(failed, working), "Try again was sent from elsewhere")
        XCTAssertFalse(UltraCardCopy.sameKind(unlock, .hidden), "the card goes away")
    }
}
