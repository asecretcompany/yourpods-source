import XCTest

/// The "Listen everywhere" wiring in Getting Started: the card's See How marks the step and opens the sheet, the
/// sheet takes plain values (a Mac sheet inherits no environment), and the welcome page leads with the everywhere picture. Source
/// scans, because each of these is a wire that fails silently: a sheet reading a missing environment object traps only on the Mac,
/// and a See How that forgets to mark the step leaves the card asking for ever.
final class GetStartedWiringTests: XCTestCase {

    private static let cardPath = "YourPods/YourPods/Views/Home/GetStartedCard.swift"
    private static let sheetPath = "YourPods/YourPods/Views/GetStarted/EverywhereSheet.swift"
    private static let onboardingPath = "YourPods/YourPods/Views/OnboardingView.swift"
    /// The welcome page is its own view (plain values, no managers), so it can be rendered on its own.
    private static let welcomeOpener = "struct WelcomePage: View"

    private func source(_ path: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
    }

    /// The text between the `{` that follows `opener` and its matching `}`, in prepared (comment-blanked) source.
    private func block(after opener: String, in text: [Character], file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let start = try XCTUnwrap(SourceScanning.indices(of: opener, in: text).first, "`\(opener)` is there", file: file, line: line)
        let open = try XCTUnwrap(text[start...].firstIndex(of: "{"), file: file, line: line)
        let close = try XCTUnwrap(SourceScanning.matching(text, open: open), file: file, line: line)
        return String(text[(open + 1)..<close])
    }

    // MARK: - The card

    func test_seeHow_marksTheStep_andPresentsTheSheetWithPlainValues() throws {
        let card = SourceScanning.prepared(try source(Self.cardPath))
        let perform = try block(after: "private func perform(_ action: GetStartedAction)", in: card)
        let arm = try XCTUnwrap(perform.range(of: "case .seeHow:"), "See How has its own arm")
        let afterArm = perform[arm.upperBound...]
        let seeHow = afterArm[..<(afterArm.range(of: "case .")?.lowerBound ?? afterArm.endIndex)]
        XCTAssertTrue(seeHow.contains("settings.markGetStartedSawEverywhere()"), "See How ticks the step: \(seeHow)")
        XCTAssertTrue(seeHow.contains("showEverywhere = true"), "See How opens the sheet: \(seeHow)")

        let compact = String(card).filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains("@StateprivatevarshowEverywhere=false"), "the card owns the sheet's flag")

        // On the whole body, beside the import sheet and outside every condition, so a row that redraws (See How ticks the step
        // it sits in) can't take the presenter with it.
        let body = try block(after: "var body: some View", in: card)
        XCTAssertTrue(body.contains(".sheet(isPresented: $showEverywhere)"), "the sheet is attached in GetStartedCard.body: \(body)")
        let bodyCompact = body.filter { !$0.isWhitespace }
        XCTAssertTrue(bodyCompact.contains("EverywhereSheet(device:"), "the body builds the sheet")
        XCTAssertTrue(bodyCompact.contains("macIsOnTheAppStore:GetStartedLinks.macIsOnTheAppStore"),
                      "the Mac mention follows the one constant")
        for conditional in ["if ", "switch "] {
            XCTAssertFalse(body.contains(conditional), "the body attaches its sheets outside every condition: found `\(conditional)`")
        }
    }

    // MARK: - The Ultra example

    /// The code of `arm`'s case in `perform(_:)`, up to the next case (or, for the last, the switch's closing brace).
    private func performArm(_ arm: String, in card: [Character]) throws -> String {
        let perform = try block(after: "private func perform(_ action: GetStartedAction)", in: card)
        let start = try XCTUnwrap(perform.range(of: arm), "`\(arm)` has its own arm")
        let rest = perform[start.upperBound...]
        var code = String(rest[..<(rest.range(of: "case .")?.lowerBound ?? rest.endIndex)])
        if rest.range(of: "case .") == nil, let close = code.lastIndex(of: "}") { code = String(code[..<close]) }
        return code
    }

    /// The web example opens with the system `openURL` and nothing else. No prefetch, no in-app browser, no request
    /// by the app, so a Vault or own-server listener's app makes none. The arm calls one helper, and every statement of that helper
    /// is the mark, a log line or the `openURL` call.
    func test_webExampleArm_opensTheURLAndNothingElse() throws {
        let raw = try source(Self.cardPath)
        let card = SourceScanning.prepared(raw)
        XCTAssertEqual(try performArm("case .openUltraExampleOnWeb:", in: card).trimmingCharacters(in: .whitespacesAndNewlines),
                       "openExampleOnWeb()", "the web arm calls the one helper and nothing else")

        let helper = try block(after: "private func openExampleOnWeb()", in: card)
        let allowed = [#"^guard let url = GetStartedLinks\.ultraExample else \{$"#, #"^Self\.logger\.[a-z]+\(.*\)$"#, #"^return$"#,
                       #"^\}$"#, #"^settings\.markGetStartedSawExample\(\)$"#, #"^openURL\(url\)$"#]
        let statements = helper.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for statement in statements {
            XCTAssertTrue(allowed.contains { statement.range(of: $0, options: .regularExpression) != nil },
                          "the web example's helper holds only the mark, a log and openURL: found `\(statement)`")
        }
        for required in ["openURL(url)", "settings.markGetStartedSawExample()", "GetStartedLinks.ultraExample"] {
            XCTAssertTrue(helper.contains(required), "the web example's helper has `\(required)`: \(helper)")
        }
        for forbidden in ["ultraStore", "loadFeed", "URLSession", "ShareLinkBuilder", "DeepLinkRouter"] {
            XCTAssertFalse(helper.contains(forbidden), "the web example's helper must not touch `\(forbidden)`")
        }
        let compact = String(card).filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains("@Environment(\\.openURL)privatevaropenURL"), "the system openURL, from the environment")
        for forbidden in ["URLSession", "refreshShowcase", "SFSafariViewController", "WebView"] {
            XCTAssertFalse(raw.contains(forbidden), "the card must not use `\(forbidden)`")
        }
    }

    /// The in-app example exists only for a followed showcase podcast and is decided from `UltraStore.showcaseExample`, which is nil
    /// without a YourPods client; anything else falls back to the web helper. One tap at a time, read off the main actor, dropped when
    /// the card leaves; it leaves a modal Home before opening the episode or the page, and marks the step only when an episode opens.
    func test_inAppExampleArm_needsAFollowedShowcase_andLeavesAModalHome() throws {
        let card = SourceScanning.prepared(try source(Self.cardPath))
        XCTAssertEqual(try performArm("case .seeExampleInApp:", in: card).trimmingCharacters(in: .whitespacesAndNewlines),
                       "openExampleInApp()", "the in-app arm calls its helper")
        let helper = try block(after: "private func openExampleInApp()", in: card)
        let compact = helper.filter { !$0.isWhitespace }
        for required in ["GetStartedExample.followedShowcase(ultraStore.showcaseExample,in:podcastManager.subscriptions)",
                         "openExampleOnWeb()", "letfeedUrl=podcast.url", "exampleOpening.start(feedUrl:feedUrl",
                         "ultraStore.loadFeed(feedUrl:$0,fresh:false)",
                         "podcastManager.newestLibraryEpisode(inPodcast:podcastID,amongGuids:$0)",
                         "navigationState.applyClosingModal(.knownEpisode(guid:", "navigationState.navigateToLibraryClosingModal(podcast:"] {
            XCTAssertTrue(compact.contains(required), "the in-app helper has `\(required)`")
        }
        XCTAssertEqual(helper.components(separatedBy: "settings.markGetStartedSawExample()").count - 1, 1,
                       "the in-app helper marks the step once, when an episode opens")
        let episodeArm = try XCTUnwrap(helper.range(of: "case .episode(let guid):"), "the episode answer has its own arm")
        let mark = try XCTUnwrap(helper.range(of: "settings.markGetStartedSawExample()"))
        XCTAssertLessThan(episodeArm.upperBound, mark.lowerBound, "the step is marked only in the episode arm (the last arm)")
        for forbidden in ["navigationState.apply(", "navigateToLibrary(podcast:", "episodes(withGuids:", "subscribedEpisode("] {
            XCTAssertFalse(compact.contains(forbidden), "the in-app helper must not use `\(forbidden)`")
        }

        let cardCompact = String(card).filter { !$0.isWhitespace }
        // The step's route follows the same rule: in the app only for a followed showcase.
        XCTAssertTrue(cardCompact.contains("facts.hasShowcaseExample=GetStartedExample.followedShowcase(ultraStore?.showcaseExample,"),
                      "the in-app route needs a followed showcase podcast")
        XCTAssertTrue(cardCompact.contains(".onDisappear{exampleOpening.cancel()}"), "the card leaving drops a read in flight")
        // A sheet the card presents over Home fires no onDisappear: presenting it drops a read in flight too.
        for arm in ["case .importFromAnotherApp:", "case .seeHow:"] {
            XCTAssertTrue(try performArm(arm, in: card).filter { !$0.isWhitespace }.contains("exampleOpening.cancel()"),
                          "`\(arm)` drops the example read before presenting its sheet")
        }
        // The retry around the one library lookup is the existing one.
        let model = String(SourceScanning.prepared(try source("YourPods/YourPods/Models/GetStarted/GetStartedExample.swift")))
        XCTAssertTrue(model.contains("NoteEpisodeLink.resolving"), "the library lookup is retried as other waiting callers do")
        let withWords = String(SourceScanning.prepared(try source(Self.cardPath), keepStrings: true)).filter { !$0.isWhitespace }
        XCTAssertTrue(withWords.contains(".accessibilityValue(isBusy(action)?\"Loading\":\"\")"),
                      "a tap in flight is visible to VoiceOver")
        XCTAssertTrue(cardCompact.contains(".disabled(isBusy(action))"), "and the button waits")

        // The root opens the waiting episode once the Home sheet has gone.
        let content = SourceScanning.prepared(try source("YourPods/YourPods/Views/ContentView.swift"), keepStrings: true)
        let sheet = try block(after: ".sheet(item: $nav.modalDestination)", in: content).filter { !$0.isWhitespace }
        XCTAssertTrue(sheet.contains(".onDisappear{navigationState.modalDidDisappear()}"),
                      "the hidden-destination sheet tells NavigationState when it has gone")
        XCTAssertTrue(sheet.contains(".onAppear{navigationState.modalDidAppear()}"),
                      "and when its content is on screen, so a request while it is still going waits too")
    }

    /// VoiceOver: the web button says it opens in the browser (so the visible "Opens an example in your browser." line is not read
    /// again), and the row's body, note and "later" line are one description.
    func test_ultraExampleRow_readsOnce() throws {
        let card = SourceScanning.prepared(try source(Self.cardPath))
        let compact = String(card).filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains(".accessibilityLabel(GetStartedCopy.actionAccessibilityLabel(action))"),
                      "the step buttons take their spoken name from the copy")
        let words = try block(after: "private func exampleWords(", in: card)
        let wordsCompact = words.filter { !$0.isWhitespace }
        XCTAssertTrue(wordsCompact.contains("smallPrint(GetStartedCopy.ultraExampleOpensInBrowser).accessibilityHidden(true)"),
                      "the browser line is not read: the button already says it")
        // The words are built in the `return VStack { … }` block; its modifiers follow it.
        let wordsEnd = try XCTUnwrap(wordsCompact.range(of: "}.accessibilityElement(children:.combine)"),
                                     "the row's words are one description, in exampleWords itself")
        XCTAssertFalse(wordsCompact[wordsEnd.upperBound...].isEmpty)
    }

    /// Ultra's price for the later line is held for the launch by the entitlement store, never by the card.
    func test_ultraPrice_isHeldForTheLaunch_notByTheCard() throws {
        let compact = String(SourceScanning.prepared(try source(Self.cardPath))).filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains("awaitentitlements?.loadLaunchUltraCardPrice()"), "asked through the launch-wide holder")
        XCTAssertTrue(compact.contains("entitlements?.launchUltraCardPrice"), "and read from it")
        XCTAssertFalse(compact.contains("@Stateprivatevarultra"), "the card keeps no price of its own")
        XCTAssertFalse(compact.contains("ultraCardPrice()"), "the card never asks StoreKit itself")
    }

    // MARK: - The sheet

    func test_everywhereSheet_readsNoEnvironmentObject() throws {
        let raw = try source(Self.sheetPath)
        let sheet = String(SourceScanning.prepared(raw, keepStrings: true))
        let compact = sheet.filter { !$0.isWhitespace }

        // Only key paths: a Mac sheet is a window that inherits no environment object, so reading one traps there.
        let objectRead = try NSRegularExpression(pattern: #"@Environment\(\s*[A-Za-z_]"#)
        XCTAssertEqual(objectRead.numberOfMatches(in: sheet, range: NSRange(sheet.startIndex..., in: sheet)), 0,
                       "EverywhereSheet reads environment key paths only")
        XCTAssertTrue(compact.contains("@Environment(\\.dismiss)"), "Done closes the sheet through dismiss")

        for property in ["letdevice:SyncChoiceDevice", "letsyncMode:GetStartedSyncMode", "letmacIsOnTheAppStore:Bool"] {
            XCTAssertTrue(compact.contains(property), "the sheet takes `\(property)` as a plain value")
        }
        for use in ["EverywhereVisual(macIsOnTheAppStore:macIsOnTheAppStore)",
                    "EverywhereRows.rows(device:device,macIsOnTheAppStore:macIsOnTheAppStore)",
                    "EverywhereRows.closingLine(syncMode:syncMode)",
                    "GetStartedCopy.title(.everywhere,isOptional:false)",
                    "AdaptiveToolbarButton(\"Done\",systemImage:\"xmark\",semantic:.close)"] {
            XCTAssertTrue(compact.contains(use), "the sheet draws from its values: `\(use)`")
        }
    }

    /// Each row is one VoiceOver element whose name is a heading, its icon silent; the App Store row is a link with its hint. Row
    /// names are already-resolved strings (verbatim product names, or localized), so they are drawn verbatim.
    func test_everywhereSheet_rowsReadAsOneElementEach_andTheStoreRowIsALink() throws {
        let compact = String(SourceScanning.prepared(try source(Self.sheetPath), keepStrings: true)).filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains("Text(verbatim:row.name)"), "row names are drawn verbatim")
        XCTAssertTrue(compact.contains(".accessibilityAddTraits(.isHeader)"), "a row's name is a heading")
        XCTAssertTrue(compact.contains(".accessibilityHidden(true)"), "a row's icon is hidden from VoiceOver")
        XCTAssertTrue(compact.contains(".accessibilityElement(children:.combine)"), "a row is one element")
        XCTAssertTrue(compact.contains("Link(destination:"), "the other-platforms row opens the App Store")
        XCTAssertTrue(compact.contains(".accessibilityHint(EverywhereRows.platformsHint)"), "the link says where it goes")
        XCTAssertTrue(compact.contains("ifdynamicTypeSize.isAccessibilitySize{"),
                      "at accessibility sizes the icon moves above the words, which get the full width")
    }

    /// The Mac draws a sheet as a window: it gets a size like the app's other sheets, in the Mac-only arm.
    func test_everywhereSheet_hasAMacWindowSize() throws {
        let raw = try source(Self.sheetPath)
        let masked = String(SourceScanning.masked(raw)).filter { !$0.isWhitespace }
        let macArm = try XCTUnwrap(masked.range(of: "#ifos(macOS).frame(minWidth:480,minHeight:520)#endif"),
                                   "the Mac sheet's minimum size, in a macOS arm")
        XCTAssertFalse(masked[macArm.upperBound...].contains(".frame(minWidth:480"), "one size")
    }

    // MARK: - The welcome page

    func test_welcomePage_saysEverywhere() throws {
        let onboarding = SourceScanning.prepared(try source(Self.onboardingPath), keepStrings: true)
        let welcome = try block(after: Self.welcomeOpener, in: onboarding)
        let compact = welcome.filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains("EverywhereVisual("), "the picture leads the page")
        XCTAssertTrue(compact.contains("Text(EverywhereRows.welcomeLine)"), "the welcome line follows the title")
        XCTAssertFalse(welcome.contains("\"The premium podcast player.\""), "the old positioning line is gone")
        XCTAssertFalse(welcome.contains("Image(\"YourPodsLogo\")"), "the picture replaces the icon")
        for kept in ["\"Welcome to YourPods\"", "\"No ads. No tracking. Ever.\"", "\"Get Started\""] {
            XCTAssertTrue(welcome.contains(kept), "the page keeps \(kept)")
        }
    }

    /// At the largest text sizes the words may not fit: they scroll, with the indicators flashed so the scroll shows, and Get
    /// Started stays below the scroll view, so it is always on screen.
    func test_welcomePage_scrollsItsWords_butNeverTheButton() throws {
        let onboarding = SourceScanning.prepared(try source(Self.onboardingPath), keepStrings: true)
        let welcome = Array(try block(after: Self.welcomeOpener, in: onboarding))
        let scroll = try XCTUnwrap(SourceScanning.indices(of: "ScrollView", in: welcome).first, "the words can scroll")
        let open = try XCTUnwrap(welcome[scroll...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(welcome, open: open))
        let inside = String(welcome[open...close])
        XCTAssertTrue(inside.contains("EverywhereVisual("), "the picture scrolls with the words")
        XCTAssertTrue(inside.contains("Text(EverywhereRows.welcomeLine)"), "the words scroll")
        let button = try XCTUnwrap(SourceScanning.indices(of: "\"Get Started\"", in: welcome).first)
        XCTAssertGreaterThan(button, close, "Get Started sits below the scroll view, never inside it")
        XCTAssertTrue(String(welcome).filter { !$0.isWhitespace }.contains(".scrollIndicatorsFlash(onAppear:true)"),
                      "when the words scroll, the indicators say so")
    }

    /// The promise is a footer over Get Started; at accessibility sizes, where it would crowd the button, it scrolls with the
    /// words instead. One `Text`, placed in one of two spots.
    func test_welcomePage_promiseSitsAboveGetStarted_orScrollsAtAccessibilitySizes() throws {
        let onboarding = SourceScanning.prepared(try source(Self.onboardingPath), keepStrings: true)
        let welcome = Array(try block(after: Self.welcomeOpener, in: onboarding))
        let compact = String(welcome).filter { !$0.isWhitespace }
        XCTAssertEqual(SourceScanning.indices(of: "\"No ads. No tracking. Ever.\"", in: welcome).count, 1, "one promise")
        XCTAssertTrue(compact.contains("letpromiseScrolls=dynamicTypeSize.isAccessibilitySize"), "the size decides where it sits")
        let scroll = try XCTUnwrap(SourceScanning.indices(of: "ScrollView", in: welcome).first)
        let open = try XCTUnwrap(welcome[scroll...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(welcome, open: open))
        let scrolled = try XCTUnwrap(SourceScanning.indices(of: "if promiseScrolls {", in: welcome).first,
                                     "at accessibility sizes it joins the scrolling words")
        XCTAssertTrue(scrolled > open && scrolled < close, "…inside the scroll view")
        let footer = try XCTUnwrap(SourceScanning.indices(of: "if !promiseScrolls {", in: welcome).first,
                                   "otherwise it is the footer")
        let button = try XCTUnwrap(SourceScanning.indices(of: "\"Get Started\"", in: welcome).first)
        XCTAssertTrue(footer > close && footer < button, "…between the scroll view and Get Started")
    }

    /// The picture runs edge to edge and the words keep the page inset, from one named number: no negative padding that assumes
    /// the system's default `.padding()` amount, which differs by platform.
    func test_welcomePage_insetsAreExplicit() throws {
        let onboarding = SourceScanning.prepared(try source(Self.onboardingPath), keepStrings: true)
        let compact = try block(after: Self.welcomeOpener, in: onboarding).filter { !$0.isWhitespace }
        XCTAssertFalse(compact.contains("padding(.horizontal,-"), "no negative padding")
        XCTAssertFalse(compact.contains("}.padding()"), "no implicit padding amount on the page's containers")
        XCTAssertTrue(compact.contains(".padding(.horizontal,Self.welcomeInset)"), "the words and the button share the inset")
    }

    /// The onboarding flow shows the welcome page and Get Started opens setup; the page reads no manager.
    func test_onboarding_showsTheWelcomePage_whichReadsNoManager() throws {
        let onboarding = SourceScanning.prepared(try source(Self.onboardingPath), keepStrings: true)
        let body = try block(after: "var body: some View", in: onboarding).filter { !$0.isWhitespace }
        XCTAssertTrue(body.contains("WelcomePage{showSetup=true}"), "the flow's first screen is the welcome page")
        let welcome = try block(after: Self.welcomeOpener, in: onboarding)
        XCTAssertFalse(welcome.contains("@Environment(SettingsManager") || welcome.contains("Manager.self"), "no manager in the page")
    }

    /// The hero, the promise's single inset, the width cap, and the cue that there is more below at large text sizes.
    func test_welcomePage_heroWidthCapPromiseInset_andMoreBelowCue() throws {
        let onboarding = SourceScanning.prepared(try source(Self.onboardingPath), keepStrings: true)
        let welcome = try block(after: Self.welcomeOpener, in: onboarding)
        let compact = welcome.filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains("EverywhereVisual(macIsOnTheAppStore:GetStartedLinks.macIsOnTheAppStore,style:.hero)"), "the hero")
        XCTAssertEqual(compact.components(separatedBy: ".frame(maxWidth:WelcomeLayout.maxTextWidth)").count - 1, 2,
                       "the words and the footer are capped, and nothing else")
        XCTAssertEqual(compact.components(separatedBy: ".frame(maxWidth:WelcomeLayout.maxTextWidth).padding(.horizontal,Self.welcomeInset)")
                        .count - 1, 2, "each cap sits inside the page inset, so a wide page gives 420 pt of text")
        // The promise is built once without an inset; each place it sits gives it one inset, not two.
        let promiseStart = try XCTUnwrap(compact.range(of: "letpromise=Text("), "the promise is built once")
        let promiseDecl = compact[promiseStart.lowerBound...].prefix { $0 != "\n" }
        let declEnd = promiseDecl.range(of: "return")?.lowerBound ?? promiseDecl.endIndex
        XCTAssertFalse(promiseDecl[..<declEnd].contains(".padding(.horizontal"), "no inset of its own: \(promiseDecl[..<declEnd])")
        XCTAssertTrue(compact.contains(".onScrollGeometryChange("), "the page watches whether it overflows")
        XCTAssertTrue(compact.contains("WelcomeLayout.hasMoreBelow("), "and shows the cue only when there is more below")
        XCTAssertTrue(compact.contains("WelcomeColumn(viewportHeight:"), "the hero gives way first, from the viewport's height")
    }

    /// The old line is shown nowhere now, so its catalog entry goes with it.
    func test_retiredWelcomeLine_leftTheCatalog() throws {
        let data = try Data(contentsOf: SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/Localizable.xcstrings"))
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        XCTAssertNil(strings["The premium podcast player."], "the retired welcome line left the catalog")
        XCTAssertNotNil(strings["onboarding.welcome.everywhere"], "positive control: the new welcome line is there")
    }
}
