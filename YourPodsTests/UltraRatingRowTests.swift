import XCTest
import SwiftUI
@testable import YourPods

/// The thumbs row under an Ultra section and its reason field: what
/// the row draws for a vote, what each tap does, and how the reason field holds the 280 code point cap while the listener types.
@MainActor
final class UltraRatingRowTests: XCTestCase {

    private let target = UltraVoteTarget(feedUrl: "https://feeds.example.com/show", guid: "ep-1", enclosureUrl: nil,
                                         generation: 1, kind: .summary)

    private func vote(_ rating: UltraRating?, comment: String? = nil) -> UltraVote {
        UltraVote(target: target, rating: rating, comment: comment, locale: "en", shownLanguage: nil,
                  updatedAt: Date(timeIntervalSince1970: 1_791_241_262))
    }

    /// The reason link appears only with a vote: "Add a reason" without one, "Edit reason" with one.
    func test_theReasonLink_followsTheVote() {
        let rows: [(UltraVote?, UltraReasonAction?)] = [
            (nil, nil), (vote(nil), nil), (vote(.up), .add), (vote(.down), .add),
            (vote(.down, comment: "Missed the point"), .edit),
        ]
        for (vote, expected) in rows {
            XCTAssertEqual(UltraRatingRow.reasonAction(for: vote), expected, "\(String(describing: vote?.rating)) \(String(describing: vote?.comment))")
        }
    }

    func test_aThumb_isFilledOnlyWhenChosen() {
        XCTAssertEqual(UltraRatingRow.symbol(.up, chosen: false), "hand.thumbsup")
        XCTAssertEqual(UltraRatingRow.symbol(.up, chosen: true), "hand.thumbsup.fill")
        XCTAssertEqual(UltraRatingRow.symbol(.down, chosen: false), "hand.thumbsdown")
        XCTAssertEqual(UltraRatingRow.symbol(.down, chosen: true), "hand.thumbsdown.fill")
    }

    /// While typing, the field is held at the cap without trimming: a trailing space the listener just typed must stay.
    func test_theField_isHeldAtTheCap_withoutTrimming() {
        let rows: [(String, String)] = [
            ("Too long ", "Too long "),
            (" lead", " lead"),
            (String(repeating: "a", count: 281), String(repeating: "a", count: 280)),
            (String(repeating: "a", count: 279) + "🇩🇪", String(repeating: "a", count: 279)),
            (String(repeating: "a", count: 279) + " ", String(repeating: "a", count: 279) + " "),
        ]
        for (typed, expected) in rows {
            XCTAssertEqual(UltraVote.capped(typed), expected, "\(UltraVote.codePoints(typed)) code points")
        }
    }

    /// Each section's thumbs say which section they rate (VoiceOver reads three rows of the same two buttons on All).
    func test_eachSectionsHint_namesItsSection() {
        let hints = UltraRatingKind.allCases.map(UltraRatingCopy.hint)
        XCTAssertEqual(Set(hints).count, UltraRatingKind.allCases.count)
        XCTAssertEqual(hints, ["Rates the summary.", "Rates the topics.", "Rates the moments.", "Rates the chapters.",
                               "Rates the transcript."])
        XCTAssertEqual(UltraRatingKind.allCases.map(\.rawValue), ["summary", "topics", "moments", "chapters", "transcript"],
                       "the wire's kinds: chapters covers the chapter list and its claims, transcript its speakers")
        XCTAssertEqual(UltraRatingCopy.label(.up), "Helpful")
        XCTAssertEqual(UltraRatingCopy.label(.down), "Not helpful")
    }

    /// A vote sends `shownLanguage` only when the section was shown translated. Each section carries the translation's language only
    /// when the translation has text for it, as the web's `UltraEpisodeTabs` decides (summary or key points, topics, moments): a partial
    /// translation leaves the other sections in the original, so their votes carry none.
    func test_shownLanguages_tagOnlyTheSectionsTheTranslationCovers_table() {
        let item = TranslatedUltraItem(id: "t1", title: "Titel")
        let rows: [(why: String, ultra: TranslatedUltraText?, want: UltraShownLanguages)] = [
            ("the originals show", nil, UltraShownLanguages()),
            ("EDGE: an Ultra part with nothing in it", TranslatedUltraText(), UltraShownLanguages()),
            ("the summary alone", TranslatedUltraText(summary: "Zusammenfassung"), UltraShownLanguages(summary: "de")),
            ("the key points alone count for the summary", TranslatedUltraText(summary: "", keyPoints: ["Punkt"]),
             UltraShownLanguages(summary: "de")),
            ("EDGE: an empty summary and no key points", TranslatedUltraText(summary: "", keyPoints: []), UltraShownLanguages()),
            ("the topics alone", TranslatedUltraText(topics: [item]), UltraShownLanguages(topics: "de")),
            ("EDGE: an empty moments list", TranslatedUltraText(summary: "Zusammenfassung", moments: []),
             UltraShownLanguages(summary: "de")),
            ("all three", TranslatedUltraText(summary: "Zusammenfassung", moments: [item], topics: [item]),
             UltraShownLanguages(summary: "de", topics: "de", moments: "de")),
        ]
        for row in rows {
            XCTAssertEqual(UltraShownLanguages.shown(row.ultra, in: "de"), row.want, row.why)
        }
    }

    // MARK: - A thumbs-down asks for its reason

    /// What each tap does, given the stored vote and the reason field (the web's `UltraRating.tsx`, 2026.11.424). A 👎 sends nothing
    /// on the tap; over a stored 👍 it clears the 👍 at once, so an abandoned 👎 leaves no vote. A 👍 is cast on the tap and its
    /// optional reason opens empty. Switching thumbs never carries the old reason over. No row casts a thumbs-down: only Send does.
    func test_aTap_leadsToTheseSteps_table() {
        let rows: [(why: String, tap: UltraRating, stored: UltraRating?, field: UltraReasonField, want: [UltraThumbStep])] = [
            ("👎 on no vote opens the reason; nothing is sent", .down, nil, .closed, [.openDown]),
            ("👎 over a stored 👍 clears it at once, then opens the reason", .down, .up, .closed, [.clear, .openDown]),
            ("👎 over a stored 👍 whose reason is open", .down, .up, .editing, [.close, .clear, .openDown]),
            ("👎 again over an open, unsent 👎 closes it; nothing is sent", .down, nil, .down, [.close]),
            ("👎 over a stored 👎 clears the vote (a DELETE)", .down, .down, .closed, [.clear]),
            ("👎 over a stored 👎 whose reason is open", .down, .down, .editing, [.close, .clear]),
            ("👍 on no vote casts the up, and its optional reason opens", .up, nil, .closed, [.castUp, .openUpReason]),
            ("👍 over an open, unsent 👎 casts the up", .up, nil, .down, [.close, .castUp, .openUpReason]),
            ("👍 over a stored 👍 clears it", .up, .up, .closed, [.clear]),
            ("👍 over a stored 👍 whose reason is open", .up, .up, .editing, [.close, .clear]),
            ("👍 over a stored 👎 replaces it", .up, .down, .closed, [.castUp, .openUpReason]),
            ("👍 over a stored 👎 whose reason is open", .up, .down, .editing, [.close, .castUp, .openUpReason]),
        ]
        for row in rows {
            XCTAssertEqual(UltraThumbFlow.steps(choosing: row.tap, stored: row.stored, field: row.field), row.want, row.why)
        }
    }

    /// Send on a thumbs-down (unsent, or the reason of a stored one) needs more than white space, so a thumbs-down's reason cannot be
    /// emptied. A thumbs-up's reason may be emptied, which sends the 👍 with no reason. Either way an unchanged reason sends nothing.
    func test_send_needsMoreThanWhiteSpace_forADown_andAChange() {
        let rows: [(text: String, rating: UltraRating, stored: String?, want: Bool)] = [
            ("", .down, nil, false), ("   ", .down, nil, false), ("\n\t ", .down, nil, false), ("x", .down, nil, true),
            ("  Wrong host ", .down, nil, true),
            ("", .down, "Wrong host", false), ("Wrong host", .down, "Wrong host", false), (" Wrong host  ", .down, "Wrong host", false),
            ("Wrong guest", .down, "Wrong host", true),
            ("", .up, nil, false), ("   ", .up, nil, false), ("Spot on", .up, nil, true),
            ("", .up, "Spot on", true), ("Spot on", .up, "Spot on", false), ("Clear", .up, "Spot on", true),
        ]
        for row in rows {
            XCTAssertEqual(UltraThumbFlow.canSend(row.text, rating: row.rating, stored: row.stored), row.want,
                           "\(row.rating) \(row.text.debugDescription) over \(String(describing: row.stored))")
        }
    }

    /// The counter under the field: code points used of the 280 (never UTF-16 units).
    func test_theCounter_countsCodePointsOf280() {
        XCTAssertEqual(UltraRatingCopy.counter(for: ""), "0/280")
        XCTAssertEqual(UltraRatingCopy.counter(for: "Wrong"), "5/280")
        XCTAssertEqual(UltraRatingCopy.counter(for: "🇩🇪"), "2/280")
        XCTAssertEqual(UltraRatingCopy.send, "Send")
    }

    /// While the 👎's reason is open and unsent the 👎 shows chosen; otherwise the thumb shown is the stored vote's.
    func test_theThumbShown_isTheOpenDown_elseTheStoredVote() {
        XCTAssertEqual(UltraThumbFlow.shown(stored: nil, field: .down), .down)
        XCTAssertEqual(UltraThumbFlow.shown(stored: nil, field: .closed), nil)
        XCTAssertEqual(UltraThumbFlow.shown(stored: .up, field: .closed), .up)
        XCTAssertEqual(UltraThumbFlow.shown(stored: .down, field: .editing), .down)
        XCTAssertEqual(UltraThumbFlow.shown(stored: .up, field: .editing), .up)
    }

    /// The field's label: a thumbs-down's reason is asked for, without "(optional)"; a thumbs-up's is thanked for and optional.
    func test_theReasonFieldsLabel_followsTheThumb() {
        XCTAssertEqual(UltraRatingCopy.reasonLabel(.down), "Tell us what was wrong")
        XCTAssertEqual(UltraRatingCopy.reasonLabel(.up), "Thanks! Tell us why (optional)")
        XCTAssertFalse(UltraRatingCopy.reasonLabel(.down).contains("optional"))
    }

    // MARK: - Layout (large Dynamic Type, a narrow Mac window)

    /// A book holding a vote on `target`, so the row also draws its reason link: its widest form.
    private func votedBook() throws -> UltraVoteBook {
        let name = "UltraRatingRowTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let book = UltraVoteBook(defaults: try XCTUnwrap(UserDefaults(suiteName: name)), account: { "listener@example.com" },
                                 locale: { "en" })
        book.chooseUp(on: target, shownLanguage: nil)
        XCTAssertEqual(UltraRatingRow.reasonAction(for: book.vote(for: target)), .add, "precondition: the reason link draws")
        return book
    }

    /// The size `view` takes when offered `width` points and any height, through `ImageRenderer` (the measure
    /// `EpisodeRowMetadataLayoutTests` uses). The row ends in `.frame(maxWidth: .infinity)`, which reports the larger of the offer and
    /// its content, so content wider than the offer shows as a width over it.
    private func renderedSize(_ view: some View, width: CGFloat) throws -> CGSize {
        let renderer = ImageRenderer(content: view)
        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
        renderer.scale = 1
        return try XCTUnwrap(renderer.uiImage, "the row failed to render at \(width) pt").size
    }

    private func row(_ book: UltraVoteBook, _ size: DynamicTypeSize) -> some View {
        UltraRatingRow(target: target, shownLanguage: nil)
            .environment(\.ultraVotes, book)
            .dynamicTypeSize(size)
    }

    /// At an accessibility text size in a 320 pt phone column the row takes its second line (the thumbs, then the reason link,
    /// each at least 44 pt tall) and never runs past the column; in a 420 pt Mac window at the default size it stays on one line.
    /// Measured, not scanned: the defect would be the laid-out size.
    func test_theRow_wrapsAtAccessibilitySizesInANarrowColumn_andNeverOverflows() throws {
        let book = try votedBook()
        let oneLine = try renderedSize(row(book, .accessibility3), width: 2000)
        let narrow = try renderedSize(row(book, .accessibility3), width: 320)
        XCTContext.runActivity(named: "AX3: one line \(Int(oneLine.height)) pt; at 320 pt \(Int(narrow.width))×\(Int(narrow.height))") { _ in }
        XCTAssertLessThanOrEqual(narrow.width, 320.5, "the row ran past a 320 pt column at AX3")
        XCTAssertGreaterThanOrEqual(narrow.height, 88, "two lines of at least 44 pt: the thumbs, then the reason link")
        XCTAssertGreaterThan(narrow.height, oneLine.height + 20, "the narrow row took the second line the wide one did not need")

        let mac = try renderedSize(row(book, .large), width: 420)
        XCTContext.runActivity(named: "default size at 420 pt: \(Int(mac.width))×\(Int(mac.height))") { _ in }
        XCTAssertLessThanOrEqual(mac.width, 420.5, "the row ran past a 420 pt window")
        XCTAssertLessThan(mac.height, 88, "one line in a narrow Mac window at the default size")
    }

    /// The control: the measure sees content wider than the offer, so the pass above is not a measure that cannot fail.
    func test_theLayoutMeasure_seesContentWiderThanTheOffer() throws {
        let tooWide = HStack { Text(verbatim: String(repeating: "W", count: 60)).fixedSize() }
            .frame(maxWidth: .infinity, alignment: .leading)
        XCTAssertGreaterThan(try renderedSize(tooWide, width: 320).width, 320.5)
    }
}
