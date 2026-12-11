import SwiftUI
import XCTest
@testable import YourPods

/// The "This is an example." note above the Ultra showcase card in Getting Started: which button it offers, and how the
/// episode sheet draws it. The note is a view, so the drawing rules are read from the sources, as the other sheet guards read them.
@MainActor
final class GetStartedExampleNoteTests: XCTestCase {

    private static let notePath = "YourPods/YourPods/Views/GetStarted/GetStartedExampleNote.swift"
    private static let sheetPath = "YourPods/YourPods/Views/EpisodeDetailSheet.swift"

    // MARK: - The button

    /// With Ultra the note only points on to the listener's own shows. Without it, the existing Ultra offer is the button exactly when
    /// Settings' Ultra row would show (`UltraOfferRowPolicy`): the offer to a Pro account that has not hidden it, a purchase being
    /// confirmed, or the web-billed Pro line. Otherwise (no model, nothing to offer, hidden, no Pro) it is Add My Shows.
    func test_button() {
        let webBilled = UltraOfferState.webBilledPro(link: nil)
        let table: [(why: String, hasUltra: Bool, state: UltraOfferState?, dismissed: Bool, pro: Bool, expected: GetStartedExampleNote.NoteAction)] = [
            ("Ultra on: Add My Shows, whatever the offer says", true, .buy, false, true, .addMyShows),
            ("Ultra on, no offer model", true, nil, false, true, .addMyShows),
            ("no Ultra, buy, Pro, not hidden: the offer", false, .buy, false, true, .ultraOffer),
            ("no Ultra, buy, Pro, hidden in Settings: Add My Shows", false, .buy, true, true, .addMyShows),
            ("no Ultra, buy, no Pro: the plan screen offers it, not this row", false, .buy, false, false, .addMyShows),
            ("no Ultra, no offer model", false, nil, false, true, .addMyShows),
            ("no Ultra, nothing to offer", false, UltraOfferState.nothing, false, true, .addMyShows),
            ("no Ultra, a purchase being confirmed: the offer, even hidden", false, .confirming(waitingForApproval: false), true, true, .ultraOffer),
            ("no Ultra, web-billed Pro, not hidden: the offer", false, webBilled, false, false, .ultraOffer),
            ("no Ultra, web-billed Pro, hidden: Add My Shows", false, webBilled, true, false, .addMyShows),
        ]
        for row in table {
            XCTAssertEqual(GetStartedExampleNote.button(hasUltra: row.hasUltra, offerState: row.state, offerDismissed: row.dismissed,
                                                        accountHasPro: row.pro), row.expected, row.why)
        }
    }

    // MARK: - The episode sheet

    /// The note is drawn above the showcase card, only while the Get started card is on, and drawing the example marks the step. The
    /// status is read once, when the card appears, into `exampleNoteIsOn`: the sheet's body runs on every playback tick while the shown
    /// episode plays, and `settings.getStarted` is four `UserDefaults` reads (one a string-array parse), which must stay off any
    /// path that runs while audio plays.
    func test_theShowcaseBranch_drawsTheNoteAboveTheCard_onlyWhileActive_andMarksTheExampleSeen() throws {
        let raw = try Self.source(Self.sheetPath)
        let slot = try XCTUnwrap(Self.body(of: "func ultraShowcaseCard(for", in: raw), "the sheet lost `ultraShowcaseCard(for:)`")
        XCTAssertTrue(slot.contains("ifexampleNoteIsOn{GetStartedExampleNoteInSheet("), "the note is drawn only while the state the card's appearance seeded says so")
        let note = try XCTUnwrap(slot.range(of: "GetStartedExampleNoteInSheet(")?.lowerBound)
        let card = try XCTUnwrap(slot.range(of: "UltraShowcaseCard(")?.lowerBound)
        XCTAssertLessThan(note, card, "the note is above the showcase card")
        XCTAssertTrue(slot.contains(".onAppear{exampleNoteInput.showTitle=store.showcaseTitle(feedKey:subject.feedKey)exampleNoteInput.hasUltra=store.isEnabledexampleNoteInput.addMyShows={addMyShows()}exampleNoteIsOn=settings.getStarted.status==.activesettings.markGetStartedSawExample()}"),
                      "at appear the note's input is filled and the status read once, and showing the example marks the step")
        XCTAssertTrue(slot.contains(".onChange(of:store.showcaseTitle(feedKey:subject.feedKey)){_,newTitleinexampleNoteInput.showTitle=newTitle}"), "a new title is written on change only")
        XCTAssertTrue(slot.contains(".onChange(of:store.isEnabled){_,enabledinexampleNoteInput.hasUltra=enabled}"), "and Ultra too")
        XCTAssertEqual(slot.components(separatedBy: "markGetStartedSawExample()").count - 1, 1, "marked in one place")
        XCTAssertTrue(slot.contains("GetStartedExampleNoteInSheet(input:exampleNoteInput)"),
                      "the note is told its words through the sheet's one input reference")
        XCTAssertEqual(Self.squeeze(raw).components(separatedBy: "@StateprivatevarexampleNoteInput=GetStartedExampleNoteInput()").count - 1, 1,
                       "the input is one `@State`, the same instance on every tick")
        XCTAssertEqual(Self.squeeze(raw).components(separatedBy: "@StateprivatevarexampleNoteIsOn=false").count - 1, 1,
                       "the state is one `@State`, false until the card has appeared")
    }

    /// Nothing the sheet's body runs reads the Get started record: the one read is in the card's `.onAppear`, which runs once.
    func test_theSheetsBody_neverReadsTheGetStartedRecord_onAPlaybackTick() throws {
        let raw = try Self.source(Self.sheetPath)
        let body = try XCTUnwrap(Self.body(of: "var body: some View", in: raw), "the sheet lost its body")
        XCTAssertFalse(body.contains("settings.getStarted"), "the body reads the Get started record on every playback tick")
        let slot = try XCTUnwrap(Self.body(of: "func ultraShowcaseCard(for", in: raw), "the sheet lost `ultraShowcaseCard(for:)`")
        let reads = Self.squeeze(raw).components(separatedBy: "settings.getStarted").count - 1
        XCTAssertEqual(reads, 1, "the sheet reads the record in one place")
        let appear = try XCTUnwrap(slot.range(of: ".onAppear{")?.lowerBound)
        let read = try XCTUnwrap(slot.range(of: "settings.getStarted")?.lowerBound)
        XCTAssertGreaterThan(read, appear, "and that place is inside `.onAppear`, not the slot's drawing code")
    }

    /// Add My Shows closes the sheet, waits as `aboutPodcast()` does, then opens Add Podcasts through the closing-modal route, so a
    /// hidden-destination sheet under this one closes with it instead of the tab switching behind it. A second press inside the 0.3 s
    /// hop does nothing: `goClosingModal` finds a destination that is already shown and closes the modal the first call opened.
    func test_addMyShows_closesTheSheetFirst_thenOpensAddPodcasts_andIgnoresASecondPress() throws {
        let raw = try Self.source(Self.sheetPath)
        let action = try XCTUnwrap(Self.body(of: "func addMyShows()", in: raw), "the sheet lost `addMyShows()`")
        XCTAssertEqual(Self.addMyShowsProblems(in: action), [], "`addMyShows()` can run twice or navigates before the sheet closes")
        XCTAssertTrue(action.hasSuffix("dismiss()DispatchQueue.main.asyncAfter(deadline:.now()+0.3){navigationState.goClosingModal(to:.addPodcasts)isOpeningAddMyShows=false}"),
                      "it dismisses first, waits the metadata link's 0.3 s, navigates, then frees the flag")
        XCTAssertEqual(Self.squeeze(raw).components(separatedBy: "@StateprivatevarisOpeningAddMyShows=false").count - 1, 1,
                       "the re-entry flag is one `@State`, false at first")
        // Planted negatives: each way to lose the guard is flagged.
        let planted: [(why: String, body: String, mentions: String)] = [
            ("no guard", "isOpeningAddMyShows = true; dismiss(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { navigationState.goClosingModal(to: .addPodcasts); isOpeningAddMyShows = false }",
             "no re-entry guard"),
            ("flag set after the dismiss", "guard !isOpeningAddMyShows else { return }; dismiss(); isOpeningAddMyShows = true; DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { navigationState.goClosingModal(to: .addPodcasts); isOpeningAddMyShows = false }",
             "no re-entry guard"),
            ("flag never freed", "guard !isOpeningAddMyShows else { return }; isOpeningAddMyShows = true; dismiss(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { navigationState.goClosingModal(to: .addPodcasts) }",
             "the flag is not freed after the navigation"),
        ]
        for row in planted {
            XCTAssertTrue(Self.addMyShowsProblems(in: Self.squeeze(row.body)).contains(row.mentions), "PLANTED: \(row.why)")
        }
    }

    /// What is wrong with a squeezed `addMyShows()` body: no guard on the flag set before the sheet closes, or the flag never freed
    /// after the navigation.
    private static func addMyShowsProblems(in squeezedBody: String) -> [String] {
        var problems: [String] = []
        if let guardAt = squeezedBody.range(of: "guard!isOpeningAddMyShowselse{"), let setAt = squeezedBody.range(of: "isOpeningAddMyShows=true"),
           let dismiss = squeezedBody.range(of: "dismiss()"), guardAt.lowerBound < setAt.lowerBound, setAt.lowerBound < dismiss.lowerBound {
            // guarded
        } else {
            problems.append("no re-entry guard")
        }
        if let navigate = squeezedBody.range(of: "goClosingModal("), let freed = squeezedBody.range(of: "isOpeningAddMyShows=false"),
           navigate.lowerBound < freed.lowerBound {
            // freed after the navigation
        } else {
            problems.append("the flag is not freed after the navigation")
        }
        return problems
    }

    // MARK: - The note

    /// A Mac sheet inherits nothing: the model and the account's Pro are optional reads, the offer sheet gets the model by hand, and the
    /// note adds no price text of its own.
    func test_theNote_readsTheOfferModelAndProAsOptionals_andHandsTheModelToItsSheet() throws {
        let note = try Self.squeezed(Self.notePath)
        XCTAssertTrue(note.contains("@Environment(UltraOfferModel.self)privatevarultraOfferModel:UltraOfferModel?"))
        XCTAssertTrue(note.contains("@Environment(SubscriptionManager.self)privatevarsubscriptionManager:SubscriptionManager?"))
        XCTAssertTrue(note.contains("UltraOfferSheet(onDoNotShowAgain:{settings.ultraOfferDismissed=trueshowSheet=false}).environment(ultraOfferModel)"),
                      "the offer sheet's Don't show again hides the offer as Settings' row does, and the sheet gets the model")
        XCTAssertFalse(note.contains("price") || note.contains("Price"), "the note adds no price text")
    }

    /// The offer sheet is hosted by the note's root, not by the button that opens it: the button turns into Add My Shows the moment the
    /// offer is hidden or bought, and a sheet hung on it would be torn down mid-purchase.
    func test_theNote_hostsItsSheetOnTheRoot_notOnTheConditionalButton() throws {
        let note = try Self.source(Self.notePath)
        let root = try XCTUnwrap(Self.body(of: "var body: some View", in: note), "the note lost its body")
        XCTAssertEqual(root.components(separatedBy: ".sheet(isPresented:$showSheet)").count - 1, 1, "the root hosts the one sheet")
        let button = try XCTUnwrap(Self.body(of: "var actionButton: some View", in: note), "the note lost its button")
        XCTAssertFalse(button.contains(".sheet("), "the sheet does not hang on the button")
    }

    // MARK: - Playback ticks

    /// The episode sheet's body runs on every playback tick, and builds the note again each time. The note's one input is the sheet's
    /// input reference, so a tick must not run its body: that body reads
    /// `ultraOfferDismissed` from `UserDefaults` and the offer model's state, which asks for the active account (the Firebase user).
    /// The note still follows what it observes: hiding the offer runs its body again, so a late offer is never frozen out.
    func test_aPlaybackTick_doesNotRunTheNotesReads_butAnObservedChangeDoes() throws {
        let suite = "GetStartedExampleNoteTests.tick"
        let defaults = try XCTUnwrap(CountingDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let accountReads = Counter()
        let model = UltraOfferModel(dependencies: Self.offerDependencies(accountReads: accountReads))
        let parentRuns = Counter()

        let ticker = Ticker()
        let input = GetStartedExampleNoteInput()
        input.showTitle = "3reate — a podcast about making things"
        let host = UIHostingController(rootView: TickingSheet(ticker: ticker, runs: parentRuns, input: input)
            .environment(settings)
            .environment(model))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        func settle() {
            for _ in 0..<3 {
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                RunLoop.main.run(until: Date())    // one pass of the run loop: a poll, not a wait
            }
        }
        func show(tick: Int) {
            ticker.value = tick
            settle()
        }

        settle()
        let dismissedReads = defaults.reads("ultraOfferDismissed")
        let accounts = accountReads.value
        XCTAssertGreaterThan(dismissedReads, 0, "precondition: the note was drawn and read the setting")
        let parentBefore = parentRuns.value
        for tick in 1...10 { show(tick: tick) }
        XCTAssertGreaterThanOrEqual(parentRuns.value - parentBefore, 10, "precondition: the sheet's body ran on every tick")
        XCTAssertEqual(defaults.reads("ultraOfferDismissed"), dismissedReads, "a playback tick read UserDefaults in the note")
        XCTAssertEqual(accountReads.value, accounts, "a playback tick asked for the active account in the note")

        settings.ultraOfferDismissed = true
        for _ in 0..<20 where defaults.reads("ultraOfferDismissed") == dismissedReads {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date())
        }
        XCTAssertGreaterThan(defaults.reads("ultraOfferDismissed"), dismissedReads,
                             "hiding the offer must redraw the note: what it observes is never snapshotted")

        // A new title (written by the sheet only when it changes) redraws the note too.
        let beforeTitle = defaults.reads("ultraOfferDismissed")
        input.showTitle = "Another show"
        for _ in 0..<20 where defaults.reads("ultraOfferDismissed") == beforeTitle {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date())
        }
        XCTAssertGreaterThan(defaults.reads("ultraOfferDismissed"), beforeTitle, "a new title redraws the note")
    }

    /// What the sheet draws holds one class reference: SwiftUI compares it member by member and skips its body when nothing changed.
    /// A closure, `@Environment` or `@State` member would defeat that (and `.equatable()` does not restore it on this SDK), and so
    /// would a title rebuilt on each tick or a `Bool` stored before a reference.
    func test_whatTheSheetDraws_holdsPlainValuesOnly() throws {
        let note = try Self.source(Self.notePath)
        let wrapper = try XCTUnwrap(Self.body(of: "struct GetStartedExampleNoteInSheet: View", in: note), "the sheet's wrapper is gone")
        let stored = wrapper.components(separatedBy: "varbody:someView").first ?? ""
        XCTAssertEqual(stored, "letinput:GetStartedExampleNoteInput", "the wrapper's one member is the input reference")
        XCTAssertTrue(note.contains("final class GetStartedExampleNoteInput"), "the input is a class, compared by identity")
    }

    /// The episode sheet's shape on a playback tick: it observes the player's position, so its body runs again on each tick and
    /// builds the note with a fresh closure.
    private struct TickingSheet: View {
        let ticker: Ticker
        let runs: Counter
        let input: GetStartedExampleNoteInput
        var body: some View {
            runs.value += 1
            let tick = ticker.value
            return VStack {
                Text(verbatim: "tick \(tick)")
                GetStartedExampleNoteInSheet(input: input)
            }
        }
    }

    /// Stands in for the player's observed position.
    @Observable fileprivate final class Ticker { var value = 0 }

    private final class Counter { var value = 0 }

    /// Counts `bool(forKey:)` reads by key.
    private final class CountingDefaults: UserDefaults {
        // Concurrency-safety: written and read only on the main actor by this test class.
        nonisolated(unsafe) private var counts: [String: Int] = [:]
        func reads(_ key: String) -> Int { counts[key, default: 0] }
        override func bool(forKey defaultName: String) -> Bool {
            counts[defaultName, default: 0] += 1
            return super.bool(forKey: defaultName)
        }
    }

    private static func offerDependencies(accountReads: Counter) -> UltraOfferModel.Dependencies {
        .init(offerAPI: { nil }, sessionAPI: { nil },
              activeAccountID: { accountReads.value += 1; return "uid-a" },
              sessionSaysUltra: { false }, rcHasUltraEntitlement: { false }, channel: { .appStore },
              storefrontCountryCode: { "USA" }, ultraDisplayPrice: { "$1.00" }, ultraYearlyPrice: { nil }, retryOfferingIfMissing: {},
              purchase: { _ in .unavailable }, restore: { .unavailable }, recordPurchase: { _ in }, applySession: { _ in },
              sleep: { _ in }, now: { Date(timeIntervalSince1970: 1_800_000_000) }, isMac: false)
    }

    // MARK: - Helpers

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
    }

    private static func squeezed(_ path: String) throws -> String {
        squeeze(try source(path))
    }

    private static func squeeze(_ source: String) -> String {
        String(SourceScanning.masked(source)).filter { !$0.isWhitespace }
    }

    /// The text between the braces of the declaration `name` in `source`, whitespace removed, comments and strings blanked.
    private static func body(of declaration: String, in source: String) -> String? {
        let text = SourceScanning.masked(source)
        for start in SourceScanning.indices(of: declaration, in: text) {
            var parens = 0
            var index = start
            while index < text.count {
                let c = text[index]
                if c == "(" { parens += 1 } else if c == ")" { parens -= 1 }
                if c == "{" && parens <= 0 {
                    guard let close = SourceScanning.matching(text, open: index) else { return nil }
                    return String(text[(index + 1)..<close]).filter { !$0.isWhitespace }
                }
                index += 1
            }
        }
        return nil
    }
}
