import XCTest

/// The Ultra results in the episode sheet are wired where the spec puts them. A SwiftUI view cannot be
/// built in a test without the whole app behind it, and a deleted wiring line is the failure nothing else reports: the sheet would
/// simply never show the results, or would load them for a listener without Ultra. So this reads the source, as
/// `UltraAppWiringTests` does.
///
/// Every scan reads code only (comments and the text of string literals are blanked first), and every body is found by balancing
/// braces, so a sentence in a comment can neither satisfy a row nor hide one. The planted-source tests at the end prove the
/// scanner can fail.
final class UltraSurfaceWiringTests: XCTestCase {

    private static let sheetPath = "YourPods/YourPods/Views/EpisodeDetailSheet.swift"
    private static let resultsPath = "YourPods/YourPods/Views/Ultra/UltraEpisodeResultsView.swift"
    private static let topicsPath = "YourPods/YourPods/Views/Ultra/UltraTopicsView.swift"
    private static let momentsPath = "YourPods/YourPods/Views/Ultra/UltraMomentsView.swift"
    private static let runViewsPath = "YourPods/YourPods/Views/Ultra/UltraRunViews.swift"
    private static let unlockCardPath = "YourPods/YourPods/Views/Ultra/UltraUnlockCard.swift"
    private static let unlockSettingsPath = "YourPods/YourPods/Views/Ultra/UltraUnlockSettingsSection.swift"
    private static let gaugeSettingsPath = "YourPods/YourPods/Views/Ultra/UltraGaugeSettingsSection.swift"
    private static let gaugeViewsPath = "YourPods/YourPods/Views/Ultra/UltraGaugeViews.swift"
    private static let homeAllowancePath = "YourPods/YourPods/Views/Home/UltraHomeAllowanceSection.swift"
    private static let clipMenuPath = "YourPods/YourPods/Views/Ultra/UltraClipQueueMenu.swift"
    private static let clipShareButtonPath = "YourPods/YourPods/Views/Ultra/UltraClipShareButton.swift"
    private static let sourceSwitchPath = "YourPods/YourPods/Views/Ultra/UltraSourceSwitch.swift"
    private static let podcastSettingsPath = "YourPods/YourPods/Views/Ultra/UltraPodcastSettingsSection.swift"
    private static let sourceSettingsPath = "YourPods/YourPods/Views/Ultra/UltraSourceSettingsSection.swift"
    private static let podcastSettingsSheetPath = "YourPods/YourPods/Views/Components/PodcastSettingsSheet.swift"
    private static let creditMeterPath = "YourPods/YourPods/Views/Ultra/UltraCreditMeter.swift"
    private static let allowanceSettingsPath = "YourPods/YourPods/Views/Ultra/UltraAllowanceSettingsSection.swift"
    private static let pageCopyPath = "YourPods/YourPods/Views/Ultra/UltraPageCopy.swift"
    private static let followControlPath = "YourPods/YourPods/Views/Ultra/UltraFollowControl.swift"
    private static let autoChipPath = "YourPods/YourPods/Views/Ultra/UltraAutoChip.swift"
    private static let pagePath = "YourPods/YourPods/Views/Ultra/UltraPageView.swift"
    private static let limitsListPath = "YourPods/YourPods/Views/Ultra/UltraLimitsList.swift"
    private static let libraryViewPath = "YourPods/YourPods/Views/LibraryView.swift"
    private static let podcastDetailPath = "YourPods/YourPods/Views/PodcastDetailView.swift"
    private static let markPath = "YourPods/YourPods/Views/Ultra/UltraMark.swift"
    private static let bannerPath = "YourPods/YourPods/Views/Ultra/UltraNoticeBanner.swift"
    private static let badgePath = "YourPods/YourPods/Views/Ultra/UltraBadge.swift"
    private static let showcaseCardPath = "YourPods/YourPods/Views/Ultra/UltraShowcaseCard.swift"
    private static let storePath = "YourPods/YourPods/State/Ultra/UltraStore.swift"
    private static let accountHeaderPath = "YourPods/YourPods/Views/Components/SettingsAccountHeader.swift"
    private static let settingsHomePath = "YourPods/YourPods/Views/Settings/SettingsHomeView.swift"
    private static let contentViewPath = "YourPods/YourPods/Views/ContentView.swift"
    private static let mapPath = "YourPods/YourPods/Views/Ultra/UltraEpisodeMapView.swift"
    private static let mapCopyPath = "YourPods/YourPods/Views/Ultra/UltraEpisodeMapCopy.swift"
    private static let stripPath = "YourPods/YourPods/Views/Ultra/UltraEpisodeStrip.swift"
    private static let whyLinePath = "YourPods/YourPods/Views/Ultra/UltraWhyLine.swift"
    private static let rosterChipsPath = "YourPods/YourPods/Views/Ultra/UltraRosterChips.swift"
    private static let keyPointsPath = "YourPods/YourPods/Views/Ultra/UltraKeyPointsView.swift"
    private static let chaptersSectionPath = "YourPods/YourPods/Views/Ultra/UltraChaptersSection.swift"
    private static let ultraViewPaths = [resultsPath, topicsPath, momentsPath, runViewsPath, unlockCardPath, unlockSettingsPath,
                                         gaugeSettingsPath, gaugeViewsPath, homeAllowancePath, clipMenuPath, clipShareButtonPath, sourceSwitchPath, podcastSettingsPath, sourceSettingsPath,
                                         creditMeterPath, allowanceSettingsPath, pageCopyPath, followControlPath, autoChipPath,
                                         pagePath, limitsListPath, markPath, bannerPath, badgePath, mapPath, mapCopyPath, stripPath,
                                         whyLinePath, rosterChipsPath, keyPointsPath, chaptersSectionPath, showcaseCardPath]

    // MARK: Reading the source

    private func source(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// Code only, whitespace removed: comments and string text are blanked, so what is left is the statements.
    private func squeezed(_ path: String) throws -> String {
        Self.squeeze(try source(path))
    }

    private static func squeeze(_ source: String) -> String {
        String(SourceScanning.masked(source)).filter { !$0.isWhitespace }
    }

    /// The text between the braces of `func name(` or `var name:` in `source`, whitespace removed; nil when there is no such
    /// declaration. The first `{` after the declaration's parentheses close opens the body.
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
                // A declaration with no body (a stored property) ends at its line.
                if c == "\n" && parens <= 0 && !text[index...].prefix(200).contains("{") { break }
                index += 1
            }
        }
        return nil
    }

    private func count(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// True when a squeezed expression reads `mayShowResults` before it calls `isShowcase(feedUrl:)`, and both are there.
    private static func checksTheCheapGateFirst(_ expression: String) -> Bool {
        guard let cheap = expression.range(of: "mayShowResults"), let parse = expression.range(of: "isShowcase(feedUrl:") else { return false }
        return cheap.lowerBound < parse.lowerBound
    }

    // MARK: - The sheet: the store comes through the optional key, the run is not the sheet's

    func test_theSheet_readsTheStoreOnlyThroughTheOptionalKey_andNeverTheRunPlayer() throws {
        let sheet = try squeezed(Self.sheetPath)
        XCTAssertTrue(sheet.contains("@Environment(\\.ultraStore)privatevarultraStore"),
                      "the sheet reads the optional `\\.ultraStore` key")
        XCTAssertFalse(sheet.contains("@Environment(UltraStore.self)"), "a required environment object traps in a Mac sheet window")
        XCTAssertFalse(sheet.contains("ultraRun"),
                       "the run keeps playing when the sheet closes, so the sheet neither reads nor stops the run player; its rows read it")
        XCTAssertFalse(sheet.contains("UltraRunPlayer"), "the sheet holds no run player")
    }

    // MARK: - The sheet: the results take the description's place

    func test_theResults_areDrawnWhereTheDescriptionWas_andTheDescriptionIsTheFallbackAndTheNotes() throws {
        let raw = try source(Self.sheetPath)
        let sheet = Self.squeeze(raw)
        XCTAssertEqual(count(of: "UltraEpisodeResultsView(", in: sheet), 1, "exactly one place draws the results")

        let slot = try XCTUnwrap(Self.body(of: "func resultsOrDescription(for", in: raw), "the sheet lost `resultsOrDescription(for:)`")
        XCTAssertTrue(slot.contains("UltraEpisodeResultsView("), "the results are drawn in the slot")
        XCTAssertTrue(slot.contains("ultraResults(for:"), "the results are drawn only when the store holds them for this episode")
        XCTAssertGreaterThanOrEqual(count(of: "descriptionSection", in: slot), 2,
                                    "descriptionSection is both the notes handed to the results and the branch that is drawn otherwise")
        XCTAssertTrue(slot.contains("else{descriptionSection}"), "the else branch draws today's description")
        XCTAssertTrue(slot.contains("notes:{descriptionSection}") || slot.contains("{descriptionSection}}"),
                      "the show notes go in as a closure that draws exactly what descriptionSection draws")

        let body = try XCTUnwrap(Self.body(of: "var body: some View", in: raw), "the sheet lost its body")
        XCTAssertTrue(body.contains("chaptersTranscriptSectionDivider()resultsOrDescription(for:subject)"),
                      "the slot sits where descriptionSection sat: after the chapters row and its divider")
        XCTAssertFalse(body.contains("descriptionSection"), "the body no longer draws descriptionSection itself")
    }

    /// The subject is built once per update, flag first, and handed down: the slot, both keys and both tasks take it as an
    /// argument (it was once built three times per update, for every listener, on every playback tick).
    func test_theSubject_isBuiltOncePerBody_flagFirst_andHandedDown() throws {
        let raw = try source(Self.sheetPath)
        let sheet = Self.squeeze(raw)
        let body = try XCTUnwrap(Self.body(of: "var body: some View", in: raw), "the sheet lost its body")
        XCTAssertEqual(count(of: "ultraSubject", in: body), 1, "the body builds the subject once")
        XCTAssertTrue(body.contains("letsubject=ultraStore?.resultsSubject(ultraSubject)"),
                      "behind the store's cheap gate: a listener with neither Ultra nor a showcase list pays one flag test, not the feed-key work")
        XCTAssertEqual(count(of: "ultraSubject", in: sheet), 2, "the declaration and that one use; nothing else builds a subject")
        for function in ["func resultsOrDescription(for", "func ultraTaskKey(for", "func ultraRetryKey(for",
                         "func loadUltraResults(for", "func rereadWhileRetrying(for",
                         "func translationTaskKey(for", "func loadTranslation(for"] {
            let text = try XCTUnwrap(Self.body(of: function, in: raw), "the sheet lost `\(function)`")
            XCTAssertFalse(text.contains("ultraSubject"), "\(function) takes the subject; it does not build one")
        }
    }

    func test_theResultsAreDrawnOnlyForAReadyEpisodeThatCarriesResults_throughAnEnabledStore() throws {
        let raw = try source(Self.sheetPath)
        let results = try XCTUnwrap(Self.body(of: "func ultraResults(for", in: raw), "the sheet lost `ultraResults(for:)`")
        XCTAssertTrue(results.contains("store.showsResults(for:subject)"), "no results without Ultra, unless the podcast is a showcase podcast")
        XCTAssertTrue(results.contains("store.episode(for:subject)"), "the results come from the store's held state")
        XCTAssertTrue(results.contains(".state==.ready"), "only a ready episode")
        XCTAssertTrue(results.contains("generation!=nil"), "that carries results (the web's hasUltraResults)")
    }

    /// A showcase podcast's results read by an account without Ultra are read-only: the slot tells the views below it so, beside its
    /// two other keys, and the flag is what it reads (the results are on show, so they are either Ultra's or a showcase read).
    func test_theResultsSlot_marksAShowcaseReadAsReadOnly() throws {
        let raw = try source(Self.sheetPath)
        let body = try XCTUnwrap(Self.body(of: "var body: some View", in: raw), "the sheet lost its body")
        XCTAssertTrue(body.contains(".environment(\\.ultraShowcaseReadOnly,ultraStore?.isEnabled!=true)"),
                      "the results slot marks a read without Ultra as read-only")
    }

    // MARK: - The sheet: the loads

    func test_theLoads_areInsideAnIsEnabledCheck_andInTheSpecsOrder() throws {
        let raw = try source(Self.sheetPath)
        let sheet = Self.squeeze(raw)
        XCTAssertTrue(sheet.contains(".task(id:ultraTaskKey(for:subject)){awaitloadUltraResults(for:subject)}"),
                      "the loads run in their own keyed task")

        let load = try XCTUnwrap(Self.body(of: "func loadUltraResults(for", in: raw), "the sheet lost `loadUltraResults(for:)`")
        let gate = try XCTUnwrap(load.range(of: "store.showsResults(for:subject)"), "loadUltraResults checks the flag")
        XCTAssertTrue(load.hasPrefix("guardletstore=ultraStore,letsubject,store.showsResults(for:subject)"),
                      "the first statement is the guard on the flag: nothing is built or sent before it")
        XCTAssertTrue(load.contains("store.isShowcase(feedKey:subject.feedKey)"), "a showcase podcast's states are read though it is not in the library")
        let feed = try XCTUnwrap(load.range(of: "store.loadFeed(feedUrl:subject.podcastUrl,fresh:true)"),
                                 "the podcast is read fresh each time the sheet opens")
        let episode = try XCTUnwrap(load.range(of: "store.loadEpisode(subject)"),
                                    "the episode's results are read without `fresh`: held results are not fetched again")
        XCTAssertLessThan(gate.lowerBound, feed.lowerBound)
        XCTAssertLessThan(feed.lowerBound, episode.lowerBound, "the podcast first, then the episode")
        XCTAssertTrue(load.contains("podcastManager.subscriptions"),
                      "the podcast read is sent only for a podcast in the library; the store refuses any other, and the sheet does not ask")
        XCTAssertTrue(load.contains("store.requestIndex"), "the request list can say ready too")
        XCTAssertTrue(load.contains("UltraResultsLayout.shouldLoadEpisode("),
                      "the episode is read only when the podcast's read or the request list says ready")
        XCTAssertFalse(load.contains("loadEpisode(subject,fresh:"), "the first read of the sheet is not a fresh one")
        XCTAssertGreaterThanOrEqual(count(of: "Self.log.debug(", in: load), 2, "every guard that fires is logged (⟦ULTRA⟧ debug)")
    }

    func test_theTaskKey_changesWithTheFlagTheEpisodeAndConnectivity_andNothingElse() throws {
        let raw = try source(Self.sheetPath)
        let key = try XCTUnwrap(Self.body(of: "func ultraTaskKey(for", in: raw), "the sheet lost `ultraTaskKey(for:)`")
        XCTAssertTrue(key.contains("isEnabled"), "turning Ultra on while the sheet is open starts the loads")
        XCTAssertTrue(key.contains("showsResults"), "the showcase list landing while the sheet is open starts the loads")
        XCTAssertTrue(key.contains("isConnected"), "coming back online starts the loads")
        XCTAssertTrue(key.contains("subject"), "another episode starts the loads")
        XCTAssertFalse(key.contains("currentPosition"), "no playback tick restarts a network task")
    }

    // MARK: - The sheet: the re-read while a re-run is pending

    func test_theReread_waitsFifteenSeconds_asksFresh_andEndsWithTheFlagTheSheetOrTheRerun() throws {
        let raw = try source(Self.sheetPath)
        let sheet = Self.squeeze(raw)
        XCTAssertTrue(sheet.contains(".task(id:ultraRetryKey(for:subject)){awaitrereadWhileRetrying(for:subject)}"),
                      "the re-read runs in its own keyed task")
        XCTAssertEqual(count(of: ".seconds(15)", in: sheet), 1, "one place waits, for 15 seconds (never faster)")

        let reread = try XCTUnwrap(Self.body(of: "func rereadWhileRetrying(for", in: raw), "the sheet lost `rereadWhileRetrying(for:)`")
        XCTAssertTrue(reread.hasPrefix("guardletstore=ultraStore,letsubject,store.showsResults(for:subject)"), "the re-read starts behind the flag")
        let wait = try XCTUnwrap(reread.range(of: "Task.sleep(for:.seconds(15))"))
        let ask = try XCTUnwrap(reread.range(of: "store.loadEpisode(subject,fresh:true)"), "the re-read asks fresh")
        XCTAssertLessThan(wait.lowerBound, ask.lowerBound, "it waits first, so the first re-read is 15 s after the flag was seen")
        XCTAssertTrue(reread.contains("topicsRetrying==true"), "it runs while the held result says a re-run is pending")
        XCTAssertTrue(reread.contains("!Task.isCancelled"), "the task ends with the sheet")
    }

    /// Offline or rate limited, the re-read is skipped and the wait goes on; each re-read and each skip is logged.
    func test_theReread_keepsWaitingOfflineOrRateLimited_andLogsEachRead() throws {
        let raw = try source(Self.sheetPath)
        let reread = try XCTUnwrap(Self.body(of: "func rereadWhileRetrying(for", in: raw), "the sheet lost `rereadWhileRetrying(for:)`")
        let skip = try XCTUnwrap(reread.range(of: "guardstore.isConnected,!store.isRateLimitedelse{"), "the read needs a connection and no rate limit")
        let ask = try XCTUnwrap(reread.range(of: "store.loadEpisode(subject,fresh:true)"))
        XCTAssertLessThan(skip.lowerBound, ask.lowerBound, "checked before the read")
        let afterSkip = String(reread[skip.upperBound...])
        XCTAssertTrue(afterSkip.hasPrefix("Self.log.debug("), "the skip is logged")
        XCTAssertTrue(afterSkip.prefix(300).contains("continue"), "and the loop goes on: it waits another 15 s, it does not end")
        XCTAssertGreaterThanOrEqual(count(of: "Self.log.debug(", in: reread), 3, "the guard on the flag, the skip, and each read are logged")
        let askAt = try XCTUnwrap(afterSkip.range(of: "awaitstore.loadEpisode(subject,fresh:true)"))
        let beforeAsk = String(afterSkip[..<askAt.lowerBound])
        XCTAssertTrue(beforeAsk.hasSuffix(")"), "the read is preceded by its own log line, not by the skip's")
        XCTAssertGreaterThanOrEqual(count(of: "Self.log.debug(", in: beforeAsk), 2, "the skip's line and the read's line sit before the read")
    }

    func test_theRetryKey_isTheFlagNotTheGeneration_soAReReadNeverRestartsTheWait() throws {
        let raw = try source(Self.sheetPath)
        let key = try XCTUnwrap(Self.body(of: "func ultraRetryKey(for", in: raw), "the sheet lost `ultraRetryKey(for:)`")
        XCTAssertTrue(key.contains("topicsRetrying"), "the key flips with the re-run flag")
        XCTAssertTrue(key.contains("showsResults"), "and with the store's flag")
        XCTAssertFalse(key.contains("generation"), "a generation in the key would restart the 15 s wait at every answer")
    }

    // MARK: - The views

    func test_everyUltraResultsViewFile_existsAndDeclaresItsViews() throws {
        let rows: [(path: String, types: [String])] = [
            (Self.resultsPath, ["struct UltraEpisodeResultsView"]),
            (Self.topicsPath, ["struct UltraTopicsView", "struct UltraTopicRow", "struct UltraTopicsNoticeView"]),
            (Self.momentsPath, ["struct UltraMomentsView", "struct UltraMomentRow"]),
            (Self.runViewsPath, ["struct UltraRunTimeline", "struct UltraRunLiveBlock", "struct UltraRunFailureBlock",
                                 "struct UltraJumpNoteLine", "struct UltraCaveatView"]),
            (Self.unlockCardPath, ["struct UltraUnlockCard"]),
            (Self.unlockSettingsPath, ["struct UltraUnlockSettingsSection", "enum UltraUnlockSettings"]),
            (Self.gaugeViewsPath, ["struct UltraGaugeDial", "struct UltraGaugeRing", "struct UltraGaugePopover"]),
            (Self.clipMenuPath, ["struct UltraClipQueueMenu", "enum UltraClipQueueCopy"]),
            (Self.podcastSettingsPath, ["struct UltraPodcastSettingsSection", "enum UltraSourceSettings"]),
            (Self.sourceSettingsPath, ["struct UltraSourceSettingsSection", "extension UltraSourceSettings"]),
            (Self.creditMeterPath, ["struct UltraCreditMeter"]),
            (Self.allowanceSettingsPath, ["struct UltraAllowanceSettingsSection"]),
            (Self.pageCopyPath, ["enum UltraPageCopy"]),
            (Self.followControlPath, ["enum UltraFollowGate", "struct UltraFollowSwitch", "struct UltraFollowControl"]),
            (Self.autoChipPath, ["struct UltraAutoChip"]),
            (Self.pagePath, ["struct UltraPageView", "struct UltraPageBody"]),
            (Self.limitsListPath, ["struct UltraLimitsList"]),
            (Self.badgePath, ["struct UltraBadge", "struct AccountHeaderTitle"]),
            (Self.mapPath, ["struct UltraEpisodeMapView", "struct UltraEpisodeMapText", "init(ultraMapHex", "struct UltraEpisodeMapSection",
                            "struct UltraEpisodeMapLiveHost", "struct UltraTopicBadge"]),
            (Self.mapCopyPath, ["enum UltraEpisodeMapCopy"]),
            (Self.stripPath, ["struct UltraEpisodeStrip", "struct UltraStripText", "struct UltraStripLabelLine"]),
            (Self.whyLinePath, ["struct UltraWhyLine"]),
            (Self.rosterChipsPath, ["struct UltraRosterChips"]),
            (Self.keyPointsPath, ["struct UltraKeyPointsView", "struct UltraKeyPointRow", "struct UltraSourceCard"]),
            (Self.chaptersSectionPath, ["struct UltraChaptersSection"]),
            (Self.showcaseCardPath, ["struct UltraShowcaseCard"]),
        ]
        for row in rows {
            let text = try source(row.path)
            for type in row.types {
                XCTAssertTrue(text.contains(type), "\(row.path) no longer declares `\(type)`")
            }
        }
    }

    func test_noUltraViewReadsTheStoreOrTheRunAsARequiredObject_orAnimatesOrDrawsADirectHelp() throws {
        for path in Self.ultraViewPaths {
            let text = try squeezed(path)
            XCTAssertFalse(text.contains("@Environment(UltraStore.self)"), path)
            XCTAssertFalse(text.contains("@Environment(UltraRunPlayer.self)"), path)
            XCTAssertFalse(text.contains("withAnimation"), "\(path): Reduce Motion: no animated progress")
            XCTAssertFalse(text.contains(".animation("), "\(path): Reduce Motion: no animated progress")
            XCTAssertFalse(text.contains(".help("), "\(path): shared views use .macTooltip; a direct .help replaces iPhone hints")
            XCTAssertFalse(text.contains("Task.sleep"), "\(path): no timers; the position comes from the existing observation")
            XCTAssertFalse(text.contains("Timer."), "\(path): no timers; the position comes from the existing observation")
        }
    }

    func test_theResultsView_hasTheTabsInTheSpecsOrder_andFallsBackToAll() throws {
        let raw = try source(Self.resultsPath)
        let text = Self.squeeze(raw)
        XCTAssertTrue(text.contains(".pickerStyle(.segmented)"), "tabs are a native segmented control")
        XCTAssertTrue(text.contains("UltraResultsLayout.tabs(topics:"), "the tabs are the layout's")
        XCTAssertTrue(text.contains("UltraResultsLayout.drawableTopics("),
                      "the Topics tab, the rows and the notice count only the topics a player can run (web drawableTopics)")
        XCTAssertTrue(text.contains("@Stateprivatevartab"), "the choice is @State, not remembered across sheets")
        XCTAssertTrue(text.contains("tab=.all"), "a vanished tab sets the choice back to All")
        XCTAssertTrue(text.contains(".onChange(of:tabs)"), "and it does so when the tabs change")
        XCTAssertTrue(text.contains("UltraResultsLayout.shownOnAll"), "All shows the first three")
        XCTAssertTrue(text.contains("tab=.topics") && text.contains("tab=.moments"), "'See all N' selects the tab")
        let heading = try XCTUnwrap(Self.body(of: "func heading(", in: raw), "the results view lost its heading helper")
        XCTAssertTrue(heading.contains(".accessibilityAddTraits(.isHeader)"), "section headings carry the header trait")
        XCTAssertGreaterThanOrEqual(count(of: "heading(UltraResultsCopy.", in: text), 3, "Summary, Topics and Moments each use it")
        XCTAssertGreaterThanOrEqual(count(of: "UltraCaveatView(", in: text), 3,
                                    "the summary, the topics and the moments each end with the caveat (web UltraEpisodeTabs)")
        XCTAssertTrue(text.contains("UltraResultsCopy.keyPointsHeading"),
                      "All shows the whole Summary section, key points included (web: shows('summary') is true on All)")
        XCTAssertTrue(text.contains("UltraTopicsNoticeView("), "the omitted line and Try again sit where the topics would be")
        XCTAssertTrue(text.contains("UltraResultsLayout.topicsNotice("), "and only when the layout says the service gave up")
        XCTAssertTrue(text.contains("UltraChaptersSection("),
                      "All lists Ultra's own chapters, web parity since 2026-10-05")
        XCTAssertTrue(text.contains("UltraResultsLayout.drawableMoments("),
                      "a moment that cannot be a run (start below zero, end not after start) is not drawn or counted")
    }

    /// The roster sits right after the map and before the summary, only when the layout says so, and a topic's why is a
    /// sibling after its summary block (a topic with a why and no summary still draws it), inside the one combined VoiceOver element.
    func test_theRoster_andTheWhyLines_areDrawnAsTheWebDoes() throws {
        // The assertions that do not throw come first, so one missing piece cannot hide the others.
        let topicRow = try XCTUnwrap(Self.body(of: "struct UltraTopicRow", in: try source(Self.topicsPath)), "the topics file lost `UltraTopicRow`")
        XCTAssertTrue(topicRow.contains(".foregroundStyle(.secondary)}ifletwhy=topic.why{UltraWhyLine(text:why)}}.frame(maxWidth:.infinity,alignment:.leading).accessibilityElement(children:.combine)"),
                      "the why is a sibling right after the summary block's closing brace and the last child of the combined VStack")

        let whyLine = try squeezed(Self.whyLinePath)
        XCTAssertTrue(whyLine.contains(".textCase(.uppercase)"), "the label is stored in sentence case and drawn in capitals")
        XCTAssertTrue(whyLine.contains(".accessibilityElement(children:.combine)"), "the label and the text are one VoiceOver element")
        XCTAssertFalse(whyLine.contains("overlay"), "the server's why is drawn as sent, never through the translation overlay")

        let raw = try source(Self.resultsPath)
        XCTAssertTrue(Self.squeeze(raw).contains("UltraResultsLayout.showsRoster(tab:current,roster:result.roster)"),
                      "the roster is drawn only when the layout says so: All, with people")
        let panel = try XCTUnwrap(Self.body(of: "var panel", in: raw), "the results view lost its panel")
        let map = try XCTUnwrap(panel.range(of: "UltraEpisodeMapSection("), "the panel lost the map")
        let roster = try XCTUnwrap(panel.range(of: "rosterSection"), "the panel does not draw the roster")
        let summary = try XCTUnwrap(panel.range(of: "summarySection"), "the panel lost the summary")
        XCTAssertLessThan(map.lowerBound, roster.lowerBound, "the map stays the first statement; the roster follows it")
        XCTAssertLessThan(roster.lowerBound, summary.lowerBound, "the roster sits before the summary")
    }

    /// The headings are the layout's decision, not the view's. The bottom line is drawn under its own heading,
    /// the summary keeps a "Summary" sub-heading on its tab, and the summary paragraph is gated on the block and still reads the overlay.
    func test_theSummaryArea_leadsWithTheBottomLine_andKeepsSummaryUnderASubheadingOnItsTab() throws {
        let raw = try source(Self.resultsPath)
        let section = try XCTUnwrap(Self.body(of: "var summarySection", in: raw), "the results view lost its summary section")
        XCTAssertTrue(section.contains("UltraResultsLayout.summaryBlock("), "the headings are decided by the layout")
        XCTAssertTrue(section.contains("summaryTranslated:overlay?.summary!=nil"),
                      "a translation that has a summary hides the bottom line")
        XCTAssertTrue(section.contains("heading(UltraResultsCopy.bottomLineHeading)"), "the bottom line has its own heading")
        XCTAssertTrue(section.contains("subheading(UltraResultsCopy.summaryHeading)"), "the summary sits under a sub-heading beside a bottom line")
        XCTAssertTrue(section.contains("Text(overlay?.summary??summary)"), "the summary paragraph still shows the translated summary when there is one")
        XCTAssertTrue(section.contains("ifblock.showsSummary,letsummary=result.summary,!summary.isEmpty{"),
                      "the summary paragraph is gated on the layout's block, and keeps its own emptiness check")
        XCTAssertEqual(count(of: "UltraResultsCopy.summaryHeading", in: Self.squeeze(raw)), 2,
                       "the Summary heading is drawn without a bottom line, and as the sub-heading under one: those two uses and no other")
        let subheading = try XCTUnwrap(Self.body(of: "func subheading(", in: raw), "the results view lost its subheading helper")
        XCTAssertTrue(subheading.contains(".accessibilityAddTraits(.isHeader)"), "a sub-heading carries the header trait too")
        XCTAssertTrue(section.contains("subheading(UltraResultsCopy.keyPointsHeading)"), "the Key points heading is a sub-heading")
    }

    /// The All tab draws six key points and "See all N" selects Summary; each row asks the layout for its text and its card.
    func test_theKeyPoints_drawSixOnAll_andSeeAllSelectsSummary() throws {
        let results = try squeezed(Self.resultsPath)
        XCTAssertTrue(results.contains("UltraResultsLayout.keyPointsMode("), "the mode (plain list or details) is the layout's decision")
        XCTAssertTrue(results.contains("tab=.summary"), "'See all N' selects the Summary tab")
        XCTAssertTrue(results.contains("UltraKeyPointsView("), "the detailed list is its own view")
        let layout = try squeezed("YourPods/YourPods/Views/Ultra/UltraResultsLayout.swift")
        XCTAssertTrue(layout.contains("staticletkeyPointsShownOnAll=6"), "All shows the first six (web)")
        let keyPoints = try squeezed(Self.keyPointsPath)
        for needle in ["UltraResultsLayout.sourceClip(", "UltraResultsLayout.keyPointText(", "UltraResultsCopy.seeAll(count:details.count)",
                       "UltraWhyLine(text:why)", "ForEach(Array(shown.enumerated()),id:\\.offset)"] {
            XCTAssertTrue(keyPoints.contains(needle), "UltraKeyPointsView.swift no longer contains `\(needle)`")
        }
    }

    /// The source card reuses the rows' own controls. It has no share, no live block and no announcement, and it
    /// never stops a run: a card's clip keeps its iOS lifecycle.
    func test_theSourceCard_reusesTheRowControls_andNeverStopsOrAnnounces() throws {
        let card = try XCTUnwrap(Self.body(of: "struct UltraSourceCard", in: try source(Self.keyPointsPath)), "the key-points file lost `UltraSourceCard`")
        for needle in ["UltraRowPlayButton(", "UltraClipQueueMenu(", "UltraResultsCopy.hearWholeText(",
                       ".accessibilityLabel(UltraResultsCopy.hearWholeLabel(", "UltraTopicBadge(number:", "ultraRun!=nil,"] {
            XCTAssertTrue(card.contains(needle), "UltraSourceCard no longer contains `\(needle)`")
        }
        XCTAssertEqual(count(of: "UltraRunFailureBlock(", in: card), 2, "the card's own failure and its whole topic's, as the moment row draws them")
        for needle in ["UltraClipShareButton(", "UltraRunLiveBlock(", "AccessibilityNotification", ".stop(", "topicCannotPlay", "momentCannotPlay"] {
            XCTAssertFalse(card.contains(needle), "UltraSourceCard must not contain `\(needle)`")
        }
    }

    /// The panel draws its sections in the web's order (web `UltraEpisodeTabs`); each one is found after the one before it.
    func test_thePanel_drawsTheSectionsInTheWebsOrder() throws {
        let panel = try XCTUnwrap(Self.body(of: "var panel", in: try source(Self.resultsPath)), "the results view lost its panel")
        var from = panel.startIndex
        for needle in ["UltraEpisodeMapSection(", "rosterSection", "summarySection", "chaptersSection", "topicsSection",
                       "UltraTopicsNoticeView(", "momentsSection", "notes()"] {
            let found = try XCTUnwrap(panel[from...].range(of: needle), "the panel lost `\(needle)`, or draws it before the section above it")
            from = found.upperBound
        }
    }

    /// The chapters are the sheet's own Ultra list, a press plays as the Chapters sheet's does (and resumes a
    /// paused episode), and the claims are read-only text behind a toggle. The sheet fetches nothing new and names no run player.
    func test_theChaptersSection_isTheSheetsUltraList_withTheChapterSheetsHints_andReadOnlyClaims() throws {
        let slot = try XCTUnwrap(Self.body(of: "func resultsOrDescription(for", in: try source(Self.sheetPath)),
                                 "the sheet lost `resultsOrDescription(for:)`")
        XCTAssertTrue(slot.contains("ultraChapters:ultraChapterList"), "the sheet's own Ultra list, no new fetch")
        XCTAssertTrue(slot.contains("chapterTitles:translation.showsTranslation?translation.chapterTitleOverlay:[:]"),
                      "the titles are translated only while a translation is shown, from the model's stored overlay")
        let starts = try XCTUnwrap(slot.range(of: "startEpisode(at:chapter.startTime)"), "a press on an episode that is not loaded starts it there")
        let resumes = try XCTUnwrap(slot.range(of: "}else{playerManager.seek(to:chapter.startTime)if!playerManager.isPlaying{playerManager.play()}}"),
                                    "the loaded, paused episode moves and resumes, as the web's playEpisodeFrom does")
        XCTAssertLessThan(starts.lowerBound, resumes.lowerBound, "the start branch comes first, the seek branch is the else")

        let section = try squeezed(Self.chaptersSectionPath)
        for needle in ["id:\\.offset", "TranslationOverlay.chapterTitle(for:", "UltraResultsCopy.chapterClaimsLabel(",
                       "privatefuncnoteView(_note:UltraChapterNote)", "UltraWhyLine(text:basis)"] {
            XCTAssertTrue(section.contains(needle), "UltraChaptersSection.swift no longer contains `\(needle)`")
        }
        // `squeezed()` blanks string literals, so the two literal needles are read from the raw source, spacing as written.
        let raw = try source(Self.chaptersSectionPath)
        XCTAssertTrue(raw.contains(#".accessibilityHint(startsEpisode ? "a11y.chapter.start.hint" : "a11y.chapter.seek.hint")"#),
                      "the rows reuse the Chapters sheet's two hints")
        XCTAssertTrue(raw.contains(#"? "Expanded" : "Collapsed")"#), "the toggle's value is a bare-literal ternary over two translated keys")
        XCTAssertEqual(count(of: "Button{", in: section) + count(of: "Button(", in: section), 2, "the row and the toggle: a note has no control")
        for needle in ["UltraRowPlayButton(", "UltraClipQueueMenu(", "UltraClipShareButton(", ".log()"] {
            XCTAssertFalse(section.contains(needle), "a chapter and its claims have no `\(needle)`")
        }
        XCTAssertEqual(count(of: ".task(id:", in: try squeezed(Self.resultsPath)), 1, "the results view keeps its one task; the section keys its own")
    }

    /// The code-only text of each file names `chapterNotes` or `UltraChapterNote`: the paths that do. `masked` and not `prepared`, so an
    /// iOS-only `#if` arm is read too, while a comment or a string literal never counts.
    private static func notesNamingFiles(in files: [(path: String, text: String)]) -> Set<String> {
        Set(files.filter { file in
            let code = String(SourceScanning.masked(file.text))
            return code.contains("chapterNotes") || code.contains("UltraChapterNote")
        }.map(\.path))
    }

    /// The claims are on the episode screen only. They never reach the chapters file, the chapter list, a player, the Live
    /// Activity, CarPlay, the Watch or the export.
    func test_chapterNotes_stayOnTheEpisodeScreen() throws {
        let leak = [(path: "YourPods/YourPods/Services/LiveActivityService.swift", text: "#if os(iOS)\nlet leak: [UltraChapterNote] = []\n#endif\n")]
        XCTAssertEqual(Self.notesNamingFiles(in: leak), ["YourPods/YourPods/Services/LiveActivityService.swift"],
                       "control: an iOS-only arm is read")
        XCTAssertEqual(Self.notesNamingFiles(in: [(path: "x.swift", text: "// chapterNotes\nlet s = \"UltraChapterNote\"\n")]), [],
                       "control: a comment and a string are not code")

        let files = try SourceScanning.swiftSources(under: ["YourPods/YourPods"])
        XCTAssertGreaterThan(files.count, 300, "the scan reached the tree")
        XCTAssertEqual(Self.notesNamingFiles(in: files), [
            "YourPods/YourPods/Models/Ultra/UltraModels.swift",
            "YourPods/YourPods/Views/Ultra/UltraResultsLayout.swift",
            "YourPods/YourPods/Views/Ultra/UltraEpisodeResultsView.swift",
            "YourPods/YourPods/Views/Ultra/UltraChaptersSection.swift",
        ], "the claims are decoded, laid out and drawn on the episode screen, and named nowhere else")
    }

    /// The web draws one jump note per screen, above the panel ("a note per row would be announced per row"). Here that is
    /// one `UltraJumpNoteLine`, built once by the results view and by no row.
    func test_theJumpNote_isOneLine_aboveThePanel_andNoRowDrawsIt() throws {
        let results = try squeezed(Self.resultsPath)
        XCTAssertEqual(count(of: "UltraJumpNoteLine(", in: results), 1, "the results view draws exactly one jump note")
        XCTAssertTrue(results.contains("UltraResultsLayout.jumpLine("), "its text follows the layout's rule")
        XCTAssertTrue(results.contains("runClipId:") && results.contains("ownClipIds:"),
                      "and shows only for a run that is one of this result's topics or moments")
        let own = try XCTUnwrap(Self.body(of: "var ownClipIds", in: try source(Self.resultsPath)), "the results view lost `ownClipIds`")
        XCTAssertTrue(own.contains("topics.map(\\.id)") && own.contains("moments.map(\\.id)"),
                      "the clips of this screen are its drawable topics and moments, nothing the run player holds")
        XCTAssertFalse(own.contains("ultraRun"), "and not read from the run itself")
        XCTAssertTrue(results.contains("ownClipIds:ownClipIds)"), "and that set, nothing else, is what the jump line is asked with")
        let picker = try XCTUnwrap(results.range(of: ".pickerStyle(.segmented)"))
        let note = try XCTUnwrap(results.range(of: "UltraJumpNoteLine("))
        XCTAssertLessThan(picker.lowerBound, note.lowerBound, "the note sits below the tabs, above the panel")
        for path in [Self.topicsPath, Self.momentsPath] {
            let text = try squeezed(path)
            XCTAssertFalse(text.contains("UltraJumpNoteLine("), "\(path): a note per row would be announced per row")
            XCTAssertFalse(text.contains("UltraRunCopy."), "\(path): the jump words are the note line's alone")
        }
        let run = try squeezed(Self.runViewsPath)
        XCTAssertEqual(count(of: "UltraRunCopy.laterInEpisode", in: run), 1, "Later in the episode is the run copy's word, in one place")
        XCTAssertEqual(count(of: "UltraRunCopy.jumpingAhead", in: run), 1, "and so is Jumping ahead")
    }

    /// Each topic row opens with its lane's number, in the lane's colour, and VoiceOver skips it (the row already speaks the topic).
    func test_topicRows_carryTheirLaneNumber_inABadgeVoiceOverSkips() throws {
        let topics = try source(Self.topicsPath)
        let row = try XCTUnwrap(Self.body(of: "struct UltraTopicRow", in: topics), "UltraTopicRow is gone")
        XCTAssertTrue(row.contains("letnumber:Int"), "the row takes its 1-based number")
        let badge = try XCTUnwrap(row.range(of: "UltraTopicBadge(number:number)"), "the row builds the badge")
        let title = try XCTUnwrap(row.range(of: "Text(title)"), "the row still shows the title (the translated one, when there is one)")
        XCTAssertLessThan(badge.lowerBound, title.lowerBound, "the badge comes before the title")
        let list = try XCTUnwrap(Self.body(of: "struct UltraTopicsView", in: topics), "UltraTopicsView is gone")
        XCTAssertTrue(list.contains(".enumerated()"), "the list numbers its rows")
        XCTAssertTrue(list.contains("number:index+1"), "from 1, in the full drawable list order")
        let badgeBody = try XCTUnwrap(Self.body(of: "struct UltraTopicBadge", in: try source(Self.mapPath)), "UltraTopicBadge is gone")
        for needle in [".accessibilityHidden(true)", "Text(verbatim:", "UltraEpisodeMapPalette.fill(",
                       "UltraEpisodeMap.colourSlot(index:number-1)", "UltraEpisodeMapPalette.badgeText(",
                       ".fixedSize()"] {
            XCTAssertTrue(badgeBody.contains(needle), "UltraTopicBadge no longer contains `\(needle)`")
        }
    }

    func test_aTopicRow_buildsItsRun_andAsksTheLayoutWhatItsControlDoes() throws {
        let text = try squeezed(Self.topicsPath)
        for needle in ["UltraRun(topic:", "ultraRun?.press(", "UltraResultsLayout.rowRun(", "UltraResultsLayout.topicMeta(",
                       "UltraRowPlayButton(", "UltraRunLiveBlock(", "UltraRunFailureBlock("] {
            XCTAssertTrue(text.contains(needle), "UltraTopicsView no longer contains `\(needle)`")
        }
        XCTAssertTrue(text.contains("UltraRunSource(episode:"), "the run plays the episode's own enclosure")
        XCTAssertTrue(text.contains("UltraResultsLayout.topicLength("), "the length is the parts added up and clamped; totalSec is only the server's label")
        XCTAssertFalse(text.contains(".reduce(0)"), "no unchecked addition over wire ints")
        XCTAssertGreaterThanOrEqual(count(of: ".isHeader", in: text), 1, "the Topics heading carries the header trait")
    }

    /// The icon-only control and the one place a press becomes a run player call.
    func test_theRowControl_isNamedAndHasATooltip_andAPressPlaysPausesOrResumes() throws {
        let raw = try source(Self.runViewsPath)
        let button = try XCTUnwrap(Self.body(of: "struct UltraRowPlayButton", in: raw), "the row control is gone")
        XCTAssertTrue(button.contains(".accessibilityLabel(UltraResultsCopy.rowLabel("), "VoiceOver reads '{verb}: {title}'")
        XCTAssertTrue(button.contains(".macTooltip(UltraResultsCopy.rowLabel("), "the Mac tooltip says the same")
        XCTAssertTrue(button.contains("state==.playing"), "the glyph follows the state: Pause only while the run plays")
        XCTAssertTrue(button.contains(".buttonStyle(.plain)"), "a custom label: without .plain macOS draws its bezel around it")
        let press = try XCTUnwrap(Self.body(of: "func press(", in: raw), "the press is gone")
        XCTAssertTrue(press.contains("UltraResultsLayout.action(for:state)"), "what a press does is the layout's rule")
        XCTAssertTrue(press.contains("play(run,source:source)") && press.contains("pause()") && press.contains("resume()"))
    }

    func test_tryAgain_unlocksTheEpisodeAgain_andIsDisabledOfflineRateLimitedOrWhileSubmitting() throws {
        let raw = try source(Self.topicsPath)
        let text = Self.squeeze(raw)
        XCTAssertTrue(text.contains(".unlock(subject)"), "Try again is POST /ultra/episodes again, through the store's unlock")
        for needle in ["isConnected", "isRateLimited", "submitting"] {
            XCTAssertTrue(text.contains(needle), "Try again is disabled by \(needle)")
        }
        XCTAssertTrue(text.contains(".disabled("), "and the button is disabled, not hidden")
    }

    /// Web: a try that does not go through toasts "That didn't work. Try again." Here the line sits under the button, is announced
    /// when it appears, and goes with the next tap.
    func test_tryAgain_saysWhenItFailed_underTheButton_announcesIt_andClearsItOnTheNextTap() throws {
        let text = try squeezed(Self.topicsPath)
        XCTAssertTrue(text.contains("UltraResultsLayout.tryAgainFailed(refusal:"), "failure is the layout's rule")
        XCTAssertTrue(text.contains("UltraResultsCopy.tryAgainFailed"), "the web's auto.failed line")
        XCTAssertTrue(text.contains("AccessibilityNotification.Announcement("), "announced to VoiceOver when it appears")
        XCTAssertTrue(text.contains(".onChange(offailed)") || text.contains(".onChange(of:failed)"), "when the flag flips on")
        let tap = try XCTUnwrap(text.range(of: "failed=false"), "the next tap clears the line")
        let unlock = try XCTUnwrap(text.range(of: ".unlock(subject)"))
        XCTAssertLessThan(tap.lowerBound, unlock.lowerBound, "before the new try goes out")
    }

    func test_aMomentRow_offersTheWholeTopic_onlyThroughTheLookup_andThatButtonIsTheTopicsPauseAndResume() throws {
        let text = try squeezed(Self.momentsPath)
        for needle in ["UltraResultsLayout.wholeTopic(for:", "UltraRun(topic:", "UltraRun(moment:", "ultraRun?.press(",
                       "UltraResultsLayout.momentMeta(", "UltraRunLiveBlock(", "UltraRowPlayButton(",
                       ".accessibilityLabel(UltraResultsCopy.hearWholeLabel(", "UltraResultsCopy.hearWholeText("] {
            XCTAssertTrue(text.contains(needle), "UltraMomentsView no longer contains `\(needle)`")
        }
        XCTAssertGreaterThanOrEqual(count(of: "UltraResultsLayout.rowRun(", in: text), 2,
                                    "the row reads its own run and its topic's (web: topicMine): while the topic plays, the button pauses it")
        XCTAssertGreaterThanOrEqual(count(of: "UltraRunFailureBlock(", in: text), 2,
                                    "a failed moment and a failed whole topic each say so on the row")
        XCTAssertTrue(text.contains("ultraRun!=nil,UltraRunSource(episode:"),
                      "no run player (a Mac sheet window nobody seeded): rows without play controls")
    }

    /// While a topic plays, a moment row inside it shows only its "Hear the whole topic" button as Pause/Resume. The topic's
    /// time line, "Part n of m" and Keep listening belong to the topic row alone.
    func test_aMomentRow_drawsTheLiveBlockForItsOwnRunOnly_neverForItsTopics() throws {
        let text = try squeezed(Self.momentsPath)
        XCTAssertTrue(text.contains("ifmine.isLive{UltraRunLiveBlock(episode:episode)}"), "a playing moment shows its own time line")
        XCTAssertFalse(text.contains("topicMine.isLive"), "the topic's live block is drawn under the topic row only")
    }

    // MARK: - Sharing a moment or topic

    /// A share control per moment row and topic row, drawn through the one button that gates on the store's flag and shares
    /// through the clip presenter (Bearer only; `makeItems` is the episode share and never carries a clip).
    func test_everyMomentAndTopicRow_hasAShareButton_thatIsGatedOnTheStoresFlag_andSharesThroughTheClipPresenter() throws {
        let moments = try squeezed(Self.momentsPath)
        let topics = try squeezed(Self.topicsPath)
        XCTAssertTrue(moments.contains("UltraClipShareButton(run:UltraRun(moment:moment)"), "a moment row's share button")
        XCTAssertTrue(topics.contains("UltraClipShareButton(run:UltraRun(topic:topic)"), "a topic row's share button")
        let button = try squeezed(Self.clipShareButtonPath)
        XCTAssertTrue(button.contains("@Environment(\\.ultraStore)privatevarultraStore"), "the store comes through the optional key")
        XCTAssertTrue(button.contains("ifultraStore?.isEnabled==true,"), "drawn only while Ultra is on")
        XCTAssertTrue(button.contains("ClipSharePresenter.share("), "and shared through the clip presenter")
        XCTAssertFalse(button.contains("makeItems("), "never the plain episode share")
        XCTAssertTrue(button.contains(".accessibilityLabel(\"Share\")") || button.contains(".accessibilityLabel(\"\")"),
                      "a VoiceOver label")
    }

    /// The player's share menu swaps Share Position for the clip's own item only while a run owns the player.
    func test_theShareMenu_offersTheClipItemInPlaceOfSharePosition_whileARunOwnsThePlayer() throws {
        let raw = try source(Self.barPath)
        let text = Self.squeeze(raw)
        let clip = try XCTUnwrap(text.range(of: "ifultraSharingEnabled,runOwnsPlayer,letrun=ultraRun?.run,let"), "the clip item is behind the run gate")
        let position = try XCTUnwrap(text.range(of: "}else{Button{Task{@MainActorinletoutcome=awaitShareLinkBuilder.shared.makeItems(",
                                                  range: clip.upperBound..<text.endIndex),
                                     "Share Position stays, as the else branch")
        XCTAssertTrue(text.contains("ClipShareCopy.menuTitle(range:"), "the item is the catalog's share.clip.menu")
        XCTAssertTrue(text.contains("ClipSharePresenter.share(run:run,source:"), "and shares through the clip presenter")
        XCTAssertLessThan(clip.lowerBound, position.lowerBound, "Share Position follows the clip item")
        // The bar never reads the store; the parent that holds it passes a plain Bool through an environment key.
        XCTAssertTrue(text.contains("@Environment(\\.ultraSharingEnabled)privatevarultraSharingEnabled"), "the bar reads the flag")
        let content = try squeezed("YourPods/YourPods/Views/ContentView.swift")
        XCTAssertTrue(content.contains("NowPlayingBar().environment(\\.ultraSharingEnabled,ultraStore?.isEnabled==true)"),
                      "the tab content root, which holds the store, seeds the bar's flag")
    }

    func test_theLiveBlock_keepsListeningThroughThePlayerManager_andTheTimelineIsAdjustable() throws {
        let raw = try source(Self.runViewsPath)
        let text = Self.squeeze(raw)

        let live = try XCTUnwrap(Self.body(of: "struct UltraRunLiveBlock", in: raw), "the live block is gone")
        let keep = try XCTUnwrap(live.range(of: "letat=ultraRun.keepListening()"), "the live block calls the run player's keepListening()")
        let play = try XCTUnwrap(live[keep.upperBound...].range(of: "playerManager.playEpisode(episode,position:at)"),
                                 "and plays the episode from the position it returns")
        XCTAssertLessThan(keep.lowerBound, play.lowerBound)

        XCTAssertTrue(text.contains(".accessibilityAdjustableAction"), "the time line is an adjustable element")
        XCTAssertTrue(text.contains("UltraResultsLayout.adjustedSeek("), "its steps are the layout's 15 s")
        XCTAssertTrue(text.contains("seek(toJoined:"), "a step scrubs the joined time line")
        XCTAssertTrue(text.contains("EpisodeAccessibility.progressValue("), "its value is the locale-formatted '{elapsed} of {total}'")
        XCTAssertTrue(text.contains("joinedProgress(filePosition:"), "the position is the joined one, read from the existing observation")
        XCTAssertTrue(text.contains("currentPosition"), "from the engine's published position")
        XCTAssertTrue(text.contains("parts.count>1"), "Part n of N only for a run of more than one part (web: partCount > 1)")
        XCTAssertTrue(text.contains("UltraResultsCopy.partOf("), "in the web's words")
    }

    func test_theFailureBlock_playsTheEpisodeFromTheFailedPart_andClearsTheRun() throws {
        let text = try squeezed(Self.runViewsPath)
        XCTAssertTrue(text.contains("playEpisode(episode,position:Double("), "Play the episode from this point starts at the part")
        XCTAssertTrue(text.contains(".startSec"), "the failed part's start")
        XCTAssertTrue(text.contains("ultraRun.stop("), "the run that failed is cleared once the episode plays from its part")
    }

    private static let runPlayerPath = "YourPods/YourPods/State/Ultra/UltraRunPlayer.swift"

    /// A failure is spoken once, by the run player. The run keeps playing when the sheet closes, so a
    /// run that fails with no sheet open has no view to speak it; and a view that spoke it would speak it once per screen that
    /// draws the result. Not by the results view, not by a row (a topic's row is absent on the Moments tab and past the first three
    /// on All, and a row opened later is created already failed), and not by a block (drawn again whenever its row is, and a moment
    /// row also draws its topic's): every view stays silent, and the failure block only draws the line.
    func test_aFailure_isAnnouncedOnceByTheRunPlayer_notByAnyView() throws {
        let results = try squeezed(Self.resultsPath)
        let topics = try squeezed(Self.topicsPath)
        let moments = try squeezed(Self.momentsPath)
        let run = try squeezed(Self.runViewsPath)

        XCTAssertFalse(results.contains("AccessibilityNotification"), "the results view announces nothing")
        XCTAssertFalse(results.contains("failedKind"), "and asks no layout which failure to speak")
        XCTAssertFalse(results.contains(".onChange(of:ultraRun?.status)"), "and watches no status to speak")
        XCTAssertFalse(results.contains("UltraResultsCopy.topicCannotPlay") || results.contains("UltraResultsCopy.momentCannotPlay"),
                       "the results view does not carry the failure lines")

        // Save as Playlist (saved lists) confirms a save from this file, once. That is a success line, never a failure's.
        XCTAssertEqual(count(of: "AccessibilityNotification.Announcement(", in: topics),
                       count(of: "AccessibilityNotification.Announcement(UltraResultsCopy.tryAgainFailed)", in: topics)
                       + count(of: "AccessibilityNotification.Announcement(UltraTopicsSaveCopy.saved)", in: topics),
                       "the topic file speaks only Try again's line and Save as Playlist's confirmation")
        XCTAssertEqual(count(of: "AccessibilityNotification.Announcement(UltraTopicsSaveCopy.saved)", in: topics), 1,
                       "Save as Playlist is confirmed in one place")
        XCTAssertFalse(topics.contains("UltraResultsCopy.topicCannotPlay") || topics.contains("UltraResultsCopy.momentCannotPlay"),
                       "no row speaks a failure")
        XCTAssertFalse(topics.contains(".onChange(of:state)"), "no row watches its own state to speak")
        XCTAssertFalse(moments.contains("AccessibilityNotification"), "the moment rows speak nothing")
        XCTAssertFalse(moments.contains(".onChange(of:mine)") || moments.contains(".onChange(of:topicMine)"), "and watch nothing to speak")
        XCTAssertFalse(run.contains("AccessibilityNotification"), "the failure block speaks nothing")
        XCTAssertFalse(run.contains(".onAppear"), "and does nothing when it is drawn again")

        // The one speaker: `fail()` of the run player, through the injected announcer, never waiting, once per failure (it is
        // guarded by `isLive`, so a run already failed cannot fail again).
        let raw = try source(Self.runPlayerPath)
        let player = Self.squeeze(raw)
        XCTAssertEqual(count(of: "UltraResultsCopy.topicCannotPlay", in: player), 1, "the run player speaks the topic line in one place")
        XCTAssertEqual(count(of: "UltraResultsCopy.momentCannotPlay", in: player), 1, "and the moment line in one place")
        let fail = try XCTUnwrap(Self.body(of: "func fail()", in: raw), "the run player lost `fail()`")
        XCTAssertTrue(fail.contains("guardisLiveelse"), "a run that is not live cannot fail, so it cannot announce twice")
        XCTAssertTrue(fail.contains("announcer.announce("), "fail() speaks through the injected announcer")
        XCTAssertTrue(fail.contains("limit:.zero"), "and never waits for the speech")
        XCTAssertTrue(fail.contains("UltraResultsCopy.topicCannotPlay") && fail.contains("UltraResultsCopy.momentCannotPlay"),
                      "in the run's kind's own words")
        let bump = try XCTUnwrap(fail.range(of: "bump()"), "fail() abandons the jump's work first")
        let speak = try XCTUnwrap(fail.range(of: "announcer.announce("))
        XCTAssertLessThan(bump.lowerBound, speak.lowerBound,
                          "the line is spoken after bump(), which cancels the jump's announcement, so it is not cancelled with it")
        XCTAssertFalse(fail.contains("announceTask"), "the failure line is not the jump's announcement task: a later stop() would cancel it")
    }

    /// Hostile ints never reach an `Int(Double)` conversion unclamped.
    func test_noConversionOfAWireNumberToIntInTheViews_goesUnclamped() throws {
        let run = try squeezed(Self.runViewsPath)
        XCTAssertTrue(run.contains("UltraResultsLayout.wholeSeconds("), "the VoiceOver value reads clamped whole seconds")
        XCTAssertFalse(run.contains("Int(shown)") || run.contains("Int(length)") || run.contains("Int(elapsed)") || run.contains("Int(total)"),
                       "no raw Int(Double) on a position or a length")
        for path in Self.ultraViewPaths {
            let text = try squeezed(path)
            XCTAssertFalse(text.contains("Int(max(") || text.contains("Int(min("), "\(path): clamp through the layout, not inline")
        }
    }

    // MARK: - The player surfaces
    // Added as separate methods and constants, so the edits of the results views' follow-up merge beside them cleanly.

    private static let playerPath = "YourPods/YourPods/Views/PlayerView.swift"
    private static let barPath = "YourPods/YourPods/Views/Components/NowPlayingBar.swift"

    /// The text of `source` from the first `from` to the first `upTo` after it, code only, whitespace removed.
    private func stretch(of path: String, from: String, upTo: String) throws -> String {
        let text = try squeezed(path)
        let start = try XCTUnwrap(text.range(of: from), "\(path) no longer contains `\(from)`")
        let end = try XCTUnwrap(text[start.upperBound...].range(of: upTo), "\(path): no `\(upTo)` after `\(from)`")
        return String(text[start.lowerBound..<end.lowerBound])
    }

    func test_theBanner_isDeclaredInTheRunViews() throws {
        XCTAssertTrue(try source(Self.runViewsPath).contains("struct UltraRunBanner"), "UltraRunViews.swift no longer declares `UltraRunBanner`")
    }

    /// A part's end has no upper bound, so the joined length can be any `Int`. The time line's
    /// clock labels went to `DurationFormatting.timestamp`, whose `Int(Double)` traps from 2^63. Every time the run views and the
    /// player format is clamped through the layout's `wholeSeconds` first.
    func test_everyClockTheRunViewsFormat_isClampedToWholeSecondsFirst() throws {
        let run = try squeezed(Self.runViewsPath)
        let calls = run.components(separatedBy: "DurationFormatting.timestamp(").dropFirst()
        XCTAssertGreaterThanOrEqual(calls.count, 2, "the time line's two clock labels")
        for call in calls {
            XCTAssertTrue(call.hasPrefix("TimeInterval(UltraResultsLayout.wholeSeconds("),
                          "a clock label formats a raw wire-derived number: \(call.prefix(40))")
        }
        for raw in ["timestamp(shown)", "timestamp(length)", "timestamp(elapsed)", "timestamp(total)"] {
            XCTAssertFalse(run.contains(raw), "`\(raw)` formats a raw joined time")
        }
        for path in [Self.playerPath, Self.barPath] {
            XCTAssertFalse(try squeezed(path).contains("DurationFormatting.timestamp(surface"),
                           "\(path): the joined time is formatted by the time line, which clamps it")
        }
        let banner = try XCTUnwrap(Self.body(of: "struct UltraRunBanner", in: try source(Self.runViewsPath)))
        XCTAssertFalse(banner.contains("timestamp(") || banner.contains("Int("), "the banner formats no number")
    }

    /// "Part n of N" is for a run of more than one part (web: `partCount > 1`): a moment, or a topic of one part, says nothing.
    func test_thePartText_isForARunOfMoreThanOnePartOnly_andCountsFromOne() throws {
        let raw = try source(Self.runViewsPath)
        let part = try XCTUnwrap(Self.body(of: "var partText", in: raw), "UltraRunPlayer.partText is gone")
        XCTAssertTrue(part.contains("guardletrun,run.parts.count>1else{returnnil}"), "no text for a run of one part")
        XCTAssertTrue(part.contains("UltraResultsCopy.partOf(partIndex+1,of:run.parts.count)"), "the part is counted from one, of the run's own count")
    }

    /// The banner takes values and reads nothing: the caller decides what Stop does, so the same view serves the full player and the
    /// mini player, and nothing in it can reach a manager.
    func test_theBanner_takesValuesOnly_namesStop_andHidesItsGlyph() throws {
        let raw = try source(Self.runViewsPath)
        let banner = try XCTUnwrap(Self.body(of: "struct UltraRunBanner", in: raw), "UltraRunBanner is gone")
        XCTAssertTrue(banner.contains("letkind:UltraRun.Kindlettitle:Stringletpart" + "Text:String?varcompact=falseletonStop:()->Void"),
                      "UltraRunBanner(kind:title:partText:compact:onStop:), in that order, with compact defaulted")
        XCTAssertFalse(banner.contains("@Environment"), "values only: the banner reads no environment")
        for reader in ["ultraRun", "ultraStore", "playerManager", "PlayerManager", "UltraRunPlayer", "audioManager"] {
            XCTAssertFalse(banner.contains(reader), "the banner reads no manager (`\(reader)`)")
        }
        XCTAssertTrue(banner.contains("UltraResultsCopy.bannerCaption(kind:kind,title:title)"), "'Moment · {title}' or 'Topic · {title}'")
        XCTAssertTrue(raw.contains("Image(systemName: \"sparkles\")"), "the glyph is a sparkles image (string text is blanked in the scan, so this reads the file)")
        let glyph = try XCTUnwrap(banner.range(of: "Image(systemName:"), "the banner draws no glyph")
        XCTAssertTrue(banner[glyph.upperBound...].prefix(120).contains(".accessibilityHidden(true)"),
                      "the sparkles glyph is hidden from VoiceOver: the caption says the same thing")
        XCTAssertTrue(banner.contains("onStop"), "Stop calls what it was given")
        XCTAssertTrue(banner.contains(".accessibilityLabel(UltraResultsCopy.stopLabel)"), "Stop is named")
        XCTAssertEqual(count(of: ".accessibilityHint(UltraResultsCopy.stopHint)", in: banner), 2,
                       "and says where it goes, in the compact Stop and in the full one")
        XCTAssertEqual(count(of: ".accessibilityLabel(UltraResultsCopy.stopLabel)", in: banner), 1, "the icon-only Stop carries its name")
        XCTAssertTrue(banner.contains(".macTooltip(UltraResultsCopy.stopLabel)"),
                      "the compact Stop is icon-only: its tooltip is .macTooltip, never a direct .help (MacIconButtonGuardTests)")
        XCTAssertFalse(banner.contains(".help("), "a direct .help replaces iPhone hints")
        XCTAssertTrue(raw.contains("Image(systemName: \"stop.circle\")") && raw.contains("systemImage: \"stop.circle\""),
                      "the stop.circle glyph, as the icon of the compact Stop and the Label of the full one")
        XCTAssertTrue(banner.contains("compact"), "and a compact variant for the mini player")
    }

    func test_theBanner_isDrawnByBothPlayers_withTheRunsValues_andStopsThroughTheRunPlayer() throws {
        for path in [Self.playerPath, Self.barPath] {
            let text = try squeezed(path)
            XCTAssertEqual(count(of: "UltraRunBanner(", in: text), 1, "\(path) draws the banner once")
            XCTAssertTrue(text.contains("UltraRunBanner(kind:run.kind,title:run.title,partText:"), "\(path): the run's own kind and title")
            XCTAssertTrue(text.contains("partText:ultraRun.partText") || text.contains("partText:surface.player.partText"),
                          "\(path): 'Part n of N' for a run of more than one part is the banner's")
            let stop = try XCTUnwrap(text.range(of: "onStop:{"), "\(path): the banner's Stop is wired")
            XCTAssertTrue(text[stop.upperBound...].prefix(60).contains(".stop()"),
                          "\(path): Stop is the run player's stop: the listener's episode comes back (the resume rule)")
        }
        XCTAssertTrue(try squeezed(Self.barPath).contains("partText:ultraRun.partText,compact:true,onStop:"),
                      "the mini player draws the compact banner (the clip banner above it is compact too, so the match is the banner's own call)")
        XCTAssertFalse(try squeezed(Self.playerPath).contains("compact:true"), "the full player draws the full one")
    }

    func test_thePlayer_drawsTheBannerAboveTheScrubber_andTheJoinedTimelineInTheRunBranchOnly() throws {
        let raw = try source(Self.playerPath)
        let text = Self.squeeze(raw)
        let banner = try XCTUnwrap(text.range(of: "UltraRunBanner("))
        let timeline = try XCTUnwrap(text.range(of: "UltraRunTimeline("), "the run branch draws the joined time line")
        let slider = try XCTUnwrap(text.range(of: "Slider("), "the file scrubber is still there for every other case")
        XCTAssertLessThan(banner.lowerBound, timeline.lowerBound, "the banner sits above the time line")
        XCTAssertLessThan(banner.lowerBound, slider.lowerBound, "and above the scrubber")
        XCTAssertEqual(count(of: "UltraRunTimeline(", in: text), 1)
        XCTAssertEqual(count(of: "Slider(", in: text), 1, "the file scrubber is not duplicated or removed")
        XCTAssertTrue(text.contains("}else{VStack(spacing:4){Slider("), "the file scrubber is the else of the run branch, untouched")
        XCTAssertTrue(text.contains("ticks:run.jumpTicks") && text.contains("kind:run.kind"), "a tick at each jump")
        XCTAssertTrue(text.contains("onSeek:{ultraRun.seek(toJoined:$0)}") || text.contains("onSeek:{surface.player.seek(toJoined:$0)}"),
                      "scrubbing the joined time line lands in the matching part")
        XCTAssertTrue(text.contains("joinedProgress(filePosition:playerManager.currentPosition)"),
                      "the joined position comes from the existing position observation: no timer, no new per-tick source")
        XCTAssertFalse(text.contains("Timer.") || text.contains("Task.sleep") || text.contains("withAnimation") || text.contains(".animation("),
                       "no timers; Reduce Motion: nothing animates")
    }

    /// In place of the time line, not under it: the line is drawn over the time line, which keeps its room (so the controls below do
    /// not move under a thumb during the jump) and leaves VoiceOver, hit testing and the keyboard.
    func test_theJumpLine_standsInPlaceOfTheTimeline_throughTheOneNoteLineView_andPostsNothing() throws {
        let text = try squeezed(Self.playerPath)
        XCTAssertEqual(count(of: "UltraJumpNoteLine(", in: text), 1)
        XCTAssertTrue(text.contains("UltraResultsLayout.jumpLine(status:"), "the line follows the layout's rule: the note, or the neutral line")
        XCTAssertTrue(text.contains("runClipId:run.clipId,ownClipIds:[run.clipId]"), "the player is the run's own screen")
        let timeline = try XCTUnwrap(text.range(of: "UltraRunTimeline("))
        let tail = String(text[timeline.lowerBound...].prefix(700))
        for needle in [".opacity(", ".disabled(", ".accessibilityHidden(", ".overlay{UltraJumpNoteLine("] {
            XCTAssertTrue(tail.contains(needle), "the time line is hidden, disabled and covered by the line during the jump (`\(needle)`)")
        }
        XCTAssertFalse(text.contains("UltraRunCopy."), "the jump words are the note line's alone (one reference each is pinned)")
        XCTAssertFalse(text.contains("Announcement"), "the run player speaks the note; the view posts nothing")
        XCTAssertFalse(try squeezed(Self.barPath).contains("UltraJumpNoteLine("), "the mini player keeps its progress bar in file time and draws no time line")
    }

    func test_theRunBranch_isGatedOnTheRunsStatusAndTheEnginesItemBeingAPart_beforeAnythingIsDrawn() throws {
        for path in [Self.playerPath, Self.barPath] {
            let text = try squeezed(path)
            let gate = try XCTUnwrap(text.range(of: "UltraResultsLayout.ownsPlayer(status:ultraRun.status,itemIsRunPart:item.isUltraRunPart)"),
                                     "\(path): the run's surfaces need a live run AND the engine's current item being one of its parts")
            let banner = try XCTUnwrap(text.range(of: "UltraRunBanner("))
            XCTAssertLessThan(gate.lowerBound, banner.lowerBound, "\(path): the gate comes before the banner")
            XCTAssertEqual(count(of: "isUltraRunPart", in: text), 1, "\(path): one gate, one predicate")
        }
    }

    func test_thePlayButtons_readDisplaysPlaying_inTheGlyph_theLabelAndTheTooltip_neverIsPlaying() throws {
        // The skip-forward button's opening; its closure also counts the tap toward a tip, so no closing brace.
        let next = "Button{playerManager.seekRelative(seconds:Double(skipForwardSeconds))"
        for path in [Self.playerPath, Self.barPath] {
            let window = try stretch(of: path, from: "Button{playerManager.togglePlayPause()}", upTo: next)
            XCTAssertEqual(count(of: "playerManager.displaysPlaying", in: window), 3, "\(path): the glyph, the label and the tooltip")
            XCTAssertFalse(window.contains("isPlaying"), "\(path): the engine's flag is not what the button shows (it is false during the jump)")
            XCTAssertTrue(window.contains(".accessibilityLabel(") && window.contains(".macTooltip("))
            XCTAssertEqual(count(of: "playerManager.showsPlayLoading", in: window), 3, "\(path): the spinner and its two names follow one rule")
            let text = try squeezed(path)
            // The rule lives once, beside `displaysPlaying`, and every play control reads it.
            XCTAssertFalse(text.contains("UltraResultsLayout.showsLoading(") || text.contains("varshowsPlayLoading"),
                           "\(path): the spinner rule is PlayerManager.showsPlayLoading's, not a copy per view")
            XCTAssertFalse(text.contains("playerManager.isPlaying"), "\(path) reads no engine flag for any control")
        }
        let bar = try squeezed(Self.barPath)
        XCTAssertTrue(bar.contains("isPlaying:playerManager.displaysPlaying"),
                      "the mini player's Now Playing element says what its button says, so VoiceOver does not hear 'paused' over a Pause button")
    }

    // MARK: The controls that name the episode

    /// While a run owns the player the engine's item is a part (`ultra-topic:…#n`, the topic's title). Add Note and Share Episode / Share
    /// Position must name the run's source episode, so both players ask the layout's one helper for "the episode" and read nothing of the
    /// item for it; the player's Transcript is hidden while a run owns the player; the mini player's Details and Hide act on the same
    /// episode (`currentEpisode` is resolved from the helper's guid, not from the part's id).
    func test_theEpisodeControls_goThroughTheOneHelper_andNameTheRunsSourceEpisode() throws {
        for path in [Self.playerPath, Self.barPath] {
            let text = try squeezed(path)
            XCTAssertEqual(count(of: "UltraResultsLayout.playerEpisode(for:", in: text), 1, "\(path): one helper call, one computed property")
            XCTAssertTrue(text.contains("runSource:ultraRun?.source,ownsPlayer:runOwnsPlayer"), "\(path): the helper gets the run's source and the one ownership gate")
            XCTAssertFalse(text.contains("episodeGuid:item.id"), "\(path): a note or a share keyed to the engine's item names a part id")
            let note = try stretch(of: path, from: "AddEditNoteSheet(", upTo: ".environment(")
            for needle in ["episodeUrl:episode.audioUrl", "podcastUrl:episode.podcastUrl", "episodeGuid:episode.guid", "podcastTitle:episode.podcastTitle",
                           "episodeTitle:episode.title", "artUrl:episode.artworkUrl", "transcriptUrl:episode.transcriptUrl"] {
                XCTAssertTrue(note.contains(needle), "\(path): Add Note reads the helper's episode (`\(needle)`): \(note)")
            }
            XCTAssertFalse(note.contains("item."), "\(path): Add Note reads nothing of the engine's item")
            XCTAssertTrue(note.contains("timestampSec:playerManager.currentPosition"), "\(path): the file position IS episode time: unchanged")
        }
        let bar = try squeezed(Self.barPath)
        let shares = bar.components(separatedBy: "ShareRequest(").dropFirst().map { String($0.prefix(260)) }
        XCTAssertEqual(shares.count, 3, "Share Episode, Share Podcast, Share Position")
        for share in shares {
            XCTAssertFalse(share.contains("item."), "a share reads the helper's episode, not the item: \(share)")
        }
        XCTAssertEqual(count(of: "episodeGuid:episode.guid,", in: bar), 3, "Add Note, Share Episode and Share Position carry the source's guid")
    }

    func test_theTranscript_isHiddenWhileARunOwnsThePlayer() throws {
        let player = try squeezed(Self.playerPath)
        let button = try XCTUnwrap(player.range(of: "Button{showTranscript=true}"))
        XCTAssertTrue(player[player.index(button.lowerBound, offsetBy: -220)..<button.lowerBound].contains("!runOwnsPlayer"),
                      "the full player's Transcript button is shown only when no run owns the player")
        let bar = try squeezed(Self.barPath)
        let has = try XCTUnwrap(Self.body(of: "var hasTranscript", in: try source(Self.barPath)), "the mini player's hasTranscript")
        XCTAssertTrue(has.contains("!runOwnsPlayer"), "the mini player's Transcript chip follows the same rule: \(has)")
        XCTAssertEqual(count(of: "varrunOwnsPlayer:Bool", in: bar), 1)
        XCTAssertEqual(count(of: "varrunOwnsPlayer:Bool", in: player), 1)
    }

    /// The Transcript button is drawn for a publisher address, a generator or an Ultra transcript that may exist. The
    /// full player, the mini player and the episode sheet ask the one helper, so the rule lives once; the players keep their run gate first.
    /// The gate runs in `body` (it re-renders on every playback tick), which is acceptable only because the helper asks its cheapest operands
    /// first: `TranscriptSourceInputsTests.test_buttonGate_asksUltraLast_soTheCommonCaseNeverReachesTheLookup` pins that order.
    func test_theTranscriptButton_goesThroughTheGate_afterRunOwnership_inBothPlayers_andTheSheet() throws {
        let gate = "TranscriptButtonGate.isShown(descriptor:transcriptEpisode,presentation:transcriptPresentation)"
        let player = try squeezed(Self.playerPath)
        XCTAssertEqual(count(of: gate, in: player), 1, "the full player asks the gate once")
        XCTAssertTrue(player.contains("if!runOwnsPlayer&&\(gate){Button{showTranscript=true}"),
                      "the full player: the run's gate first, then the helper, then the button")
        let has = try XCTUnwrap(Self.body(of: "var hasTranscript", in: try source(Self.barPath)), "the mini player's hasTranscript")
        XCTAssertEqual(has, "!runOwnsPlayer&&\(gate)", "the mini player: the run's gate first, then the helper")
        let section = try XCTUnwrap(Self.body(of: "var chaptersTranscriptSection", in: try source(Self.sheetPath)), "the sheet's Chapters and Transcript buttons")
        XCTAssertTrue(section.contains("if\(gate){ActionButton("), "the episode sheet asks the helper before its Transcript button: \(section)")
        // The one exception is the `@State` list of Ultra's chapters, which the Chapters button reads; the dark-gate
        // guard (`UltraDarkGuardTests`) holds that token to being the only Ultra symbol on the row.
        XCTAssertFalse(section.replacingOccurrences(of: "ultraChapterList", with: "").lowercased().contains("ultra"),
                       "the sheet's button row names no Ultra symbol but its chapter list: the helper does")
        for path in [Self.playerPath, Self.barPath, Self.sheetPath] {
            let text = try squeezed(path)
            XCTAssertFalse(text.contains("transcriptEpisode?.transcriptURL?.isEmpty"), "\(path) still carries the inline rule")
            XCTAssertFalse(text.contains("transcriptPresentation?.transcriptGenerator!=nil"), "\(path) still carries the inline rule")
        }
    }

    func test_theMiniPlayersCurrentEpisode_isResolvedFromTheHelpersGuid_notThePartsId() throws {
        let bar = try squeezed(Self.barPath)
        XCTAssertFalse(bar.contains("playerManager.currentEpisodeGuid"), "Details, Hide and the share link would be keyed to a part id")
        XCTAssertTrue(bar.contains("episodeCache.episode(forGuid:playerEpisode?.guid)"))
        let resolve = try XCTUnwrap(Self.body(of: "func resolveCurrentEpisode()", in: try source(Self.barPath)))
        XCTAssertTrue(resolve.hasPrefix("guardletguid=playerEpisode?.guidelse{returnnil}"), "the resolver reads the same guid: \(resolve.prefix(80))")
    }

    /// The Home card's tap is `togglePlayPause()`, which pauses during a jump, so its glyph, its spoken state and its
    /// hint read `displaysPlaying` like the two players' buttons. It reads the run through PlayerManager only (no environment key).
    func test_theHomeNowPlayingCard_readsDisplaysPlaying_forItsGlyph_itsLabelAndItsHints_neverIsPlaying() throws {
        let path = "YourPods/YourPods/Views/Home/NowPlayingSection.swift"
        let text = try squeezed(path)
        XCTAssertTrue(text.contains("playerManager.togglePlayPause()"), "the card's tap is the toggle this is about")
        XCTAssertFalse(text.contains("playerManager.isPlaying"), "the engine's flag is false during the jump: the card must not show it")
        XCTAssertEqual(count(of: "playerManager.displaysPlaying", in: text), 4, "the glyph, the Now Playing label and the two hints")
        XCTAssertTrue(text.contains("isPlaying:playerManager.displaysPlaying"), "the spoken state (`EpisodeAccessibility.nowPlayingLabel`) follows the glyph")
        XCTAssertFalse(text.contains("ultraRun") || text.contains("ultraStore"), "the Home card reads the run through PlayerManager, not the environment")
    }

    /// The mini player's thin progress bar stays in file time for a screen run and for
    /// every player with no run. It runs over the clip's own length only for an Up Next run, and the one place it may read joined time
    /// is `UltraResultsLayout.upNextTimeline(origin:progress:)`, which answers nil for a screen run (unit-tested in `UpNextClipRowTests`).
    /// So `joinedProgress(` appears in the bar once, as that call's argument, with the run's own origin; the joined time line view and
    /// the jump note are still the full player's; and the file-time fallback (`barPosition`, `barDuration`, the progress fraction, the
    /// time labels and the spoken value) is still the existing `currentPosition` observation.
    func test_theMiniPlayer_drawsItsBannerAboveTheSeekBar_andKeepsFileTimeForAScreenRun_readingJoinedTimeOnlyThroughUpNextTimeline() throws {
        let bar = try squeezed(Self.barPath)
        let clip = try XCTUnwrap(bar.range(of: "ClipPlaybackBanner("))
        let run = try XCTUnwrap(bar.range(of: "UltraRunBanner("))
        let seek = try XCTUnwrap(bar.range(of: "GeometryReader{geoin"))
        XCTAssertLessThan(clip.lowerBound, run.lowerBound, "the banner sits with today's top rows")
        XCTAssertLessThan(run.lowerBound, seek.lowerBound, "in the same VStack, above the seek bar")

        // Joined time only through the helper, with the run's own origin.
        XCTAssertEqual(count(of: "joinedProgress(", in: bar), 1, "the bar reads joined time in exactly one place")
        XCTAssertEqual(count(of: "UltraResultsLayout.upNextTimeline(", in: bar), 1)
        XCTAssertTrue(bar.contains("UltraResultsLayout.upNextTimeline(origin:ultraRun.origin,progress:ultraRun.joinedProgress(filePosition:playerManager.currentPosition))"),
                      "joinedProgress is the helper's `progress:` argument, and `origin:` is the run's own, never a literal")
        XCTAssertTrue(bar.contains("guardletultraRun,runOwnsPlayerelse{returnnil}"),
                      "a player with no run, or one whose run does not own it, computes nothing new")
        XCTAssertFalse(bar.contains("UltraRunTimeline(") || bar.contains("UltraJumpNoteLine("),
                       "the joined time line view and the jump note stay the full player's")

        // The file-time fallback is still there: the existing observation, nothing new per tick.
        XCTAssertTrue(bar.contains("letbarPosition=clipTimeline?.elapsed??playerManager.currentPosition"), "file time without a clip")
        XCTAssertTrue(bar.contains("letbarDuration=clipTimeline?.total??playerManager.currentDuration"), "file time without a clip")
        XCTAssertTrue(bar.contains("PlayerManager.playbackProgress(position:barPosition,duration:barDuration)"),
                      "the progress line is the fraction of that position over that duration")
        XCTAssertTrue(bar.contains("EpisodeAccessibility.progressValue(position:Int(barPosition),duration:Int(barDuration))"),
                      "VoiceOver reads {elapsed} of {length} of the same time line")
    }

    /// The store gates what Ultra draws on the results; the players are gated on the run (a run starts only from those results). They
    /// hold the store's key only to pass it on to the sheets they present, and never consult it.
    ///
    /// One construct is allowed, and only in `PlayerView`: the Mac menu's gate, `.focusedSceneValue(\.ultraMenuEnabled, ultraStore?.isEnabled == true)`
    /// (a full-player sheet is its own window and inherits nothing from the root). It is removed by its exact text, once; any other
    /// consult, or the same text in the bar, still fails (`test_menuGateAllowance_isOneExactConstructInThePlayerOnly`).
    private static let menuGate = ".focusedSceneValue(\\.ultraMenuEnabled,ultraStore?.isEnabled==true)"

    private static func strippingMenuGate(from text: String, path: String) -> String {
        guard path == playerPath, let range = text.range(of: menuGate) else { return text }
        return text.replacingCharacters(in: range, with: "")
    }

    func test_menuGateAllowance_isOneExactConstructInThePlayerOnly() {
        let rows: [(why: String, path: String, text: String, stripped: Bool)] = [
            ("the exact gate in the player", Self.playerPath, "a" + Self.menuGate + "b", true),
            ("the same gate in the bar", Self.barPath, "a" + Self.menuGate + "b", false),
            ("a different consult in the player", Self.playerPath, "a.focusedSceneValue(\\.ultraMenuEnabled,ultraStore?.isEnabled==false)b", false),
            ("a branch on the flag in the player", Self.playerPath, "ifultraStore?.isEnabled==true{", false),
        ]
        for row in rows {
            let out = Self.strippingMenuGate(from: row.text, path: row.path)
            XCTAssertEqual(!out.contains("ultraStore"), row.stripped, row.why)
        }
        let twice = Self.strippingMenuGate(from: Self.menuGate + Self.menuGate, path: Self.playerPath)
        XCTAssertTrue(twice.contains("ultraStore"), "only the first occurrence is allowed")
    }

    func test_neitherPlayer_consultsTheStore_itOnlyPassesTheKeyOn() throws {
        for path in [Self.playerPath, Self.barPath] {
            var text = Self.strippingMenuGate(from: try squeezed(path), path: path)
            text = text.replacingOccurrences(of: "@Environment(\\.ultraStore)privatevarultraStore", with: "")
            text = text.replacingOccurrences(of: ".environment(\\.ultraStore,ultraStore)", with: "")
            XCTAssertFalse(text.contains("ultraStore"), "\(path) consults the store: it may only read the key and seed it on a sheet")
            XCTAssertFalse(text.contains("isEnabled"), "\(path): the run is the gate, not the flag")
            XCTAssertFalse(text.contains("@Environment(UltraRunPlayer.self)") || text.contains("@Environment(UltraStore.self)"), path)
        }
        let player = try squeezed(Self.playerPath)
        XCTAssertTrue(player.contains("@Environment(\\.ultraRun)privatevarultraRun"), "the full player reads the optional run key")
        XCTAssertTrue(player.contains("@Environment(\\.ultraStore)privatevarultraStore"),
                      "and the store's key, to pass both on to the Up Next sheet and the note editor (a Mac sheet is a window with no environment)")
    }

    // MARK: - Ultra's chapters on screen

    private static let chapterSheetPath = "YourPods/YourPods/Views/Components/ChapterListSheet.swift"
    private static let homeCardPath = "YourPods/YourPods/Views/Home/NowPlayingSection.swift"

    /// Code with the text of string literals kept (comments blanked), whitespace removed: for a guard that reads the words.
    private func words(_ path: String) throws -> String {
        String(SourceScanning.masked(try source(path), keepStrings: true)).filter { !$0.isWhitespace }
    }

    /// The text between the parentheses of the first `name` call in `squeezed` (code only, whitespace removed); nil when there is none.
    private static func arguments(ofCall name: String, in squeezed: String) -> String? {
        let chars = Array(squeezed)
        guard let at = SourceScanning.indices(of: name, in: chars).first else { return nil }
        let open = at + name.count - 1
        guard let close = SourceScanning.matching(chars, open: open) else { return nil }
        return String(chars[(open + 1)..<close])
    }

    /// The switch sits above the list and only with two versions to pick between; the caveat ends the list and only when Ultra's chapters are
    /// the ones shown (the sheet is told by the caller: it consults no store). Both are optional, declared before `onSeek` with a default, so
    /// the existing call sites still compile.
    func test_theChapterSheet_drawsTheSwitchOnlyWithTwoSources_andTheCaveatOnlyForUltra() throws {
        let text = try squeezed(Self.chapterSheetPath)
        let switchDeclaration = try XCTUnwrap(text.range(of: "varsourceSwitch:UltraSourceSwitchModel?=nil"), "the sheet takes an optional switch")
        let caveatDeclaration = try XCTUnwrap(text.range(of: "varultraCaveat:UltraCaveatView?=nil"), "and an optional caveat")
        let onSeek = try XCTUnwrap(text.range(of: "letonSeek:(Chapter)->Void"), "the seek closure is still the last parameter")
        XCTAssertLessThan(switchDeclaration.lowerBound, onSeek.lowerBound, "declared before onSeek: a trailing-closure call site compiles unchanged")
        XCTAssertLessThan(caveatDeclaration.lowerBound, onSeek.lowerBound)
        XCTAssertLessThan(switchDeclaration.lowerBound, caveatDeclaration.lowerBound, "in the order the call sites pass them")

        XCTAssertEqual(count(of: "UltraSourceSwitch(", in: text), 1, "the switch is drawn in one place")
        let draw = try XCTUnwrap(text.range(of: "ifletsourceSwitch,sourceSwitch.available.count>=2{UltraSourceSwitch(model:sourceSwitch)"),
                                 "drawn only for a switch that has two versions to pick between")
        let rows = try XCTUnwrap(text.range(of: "ForEach(Array(chapters.enumerated()),id:\\.offset)"), "the chapter rows")
        XCTAssertLessThan(draw.lowerBound, rows.lowerBound, "the switch sits above the list")
        let caveat = try XCTUnwrap(text.range(of: "ifletultraCaveat{ultraCaveat"), "the caveat is drawn only when one is given")
        XCTAssertEqual(count(of: "ifletultraCaveat", in: text), 1, "and in one place")
        XCTAssertGreaterThan(caveat.lowerBound, rows.lowerBound, "the caveat ends the list")
        for forbidden in ["ultraStore", "UltraStore", "isEnabled", "ultraRun"] {
            XCTAssertFalse(text.contains(forbidden), "the chapter sheet is told what to draw and consults no store (\(forbidden))")
        }
    }

    /// The three places that present the playing episode's chapters hand the sheet the coordinator's switch and the caveat for Ultra's
    /// chapters, and none of them consults the store to do it (`test_neitherPlayer_consultsTheStore_itOnlyPassesTheKeyOn`).
    func test_thePlayers_passTheCoordinatorsSwitch_andNeverTheStore() throws {
        for path in [Self.playerPath, Self.barPath, Self.homeCardPath] {
            let text = try squeezed(path)
            XCTAssertEqual(count(of: "ChapterListSheet(", in: text), 1, "\(path): one chapter sheet")
            let call = try XCTUnwrap(Self.arguments(ofCall: "ChapterListSheet(", in: text), path)
            XCTAssertTrue(call.contains("sourceSwitch:chapterCoordinator.sourceSwitch(for:playerManager.audioManager.currentItem)"),
                          "\(path): the switch is the coordinator's, for the item the audio manager is on: \(call)")
            XCTAssertTrue(call.contains("ultraCaveat:chapterCoordinator.source==.ultra?UltraCaveatView(times:true,approximate:"),
                          "\(path): the caveat shows when the coordinator's chapters are Ultra's: \(call)")
            for forbidden in ["ultraStore", "ultraRun", "isEnabled"] {
                XCTAssertFalse(call.contains(forbidden), "\(path): the chapter sheet's arguments consult no store (\(forbidden))")
            }
        }
        let home = try squeezed(Self.homeCardPath)
        XCTAssertFalse(home.contains("ultraStore") || home.contains("ultraRun"), "the Home card holds neither the store nor the run")
    }

    /// The switch is a segmented picker over the sources the model offers, with a label, a spoken value and a hint, and a tooltip on the Mac.
    /// It holds no store: choosing calls the model's closure.
    func test_theSourceSwitch_isASegmentedPickerOverTheModelsSources_withALabelAValueAndAHint() throws {
        let text = try words(Self.sourceSwitchPath)
        XCTAssertTrue(text.contains("structUltraSourceSwitch:View{"))
        XCTAssertTrue(text.contains("letmodel:UltraSourceSwitchModel"))
        XCTAssertTrue(text.contains("ForEach(model.available,id:\\.self)"), "one segment per available source, in the model's order")
        XCTAssertTrue(text.contains(".pickerStyle(.segmented)"))
        XCTAssertTrue(text.contains("model.onChoose("), "choosing calls the model's closure")
        for key in ["ultra.source.label", "ultra.source.ultra", "ultra.source.publisher", "ultra.source.mine"] {
            XCTAssertTrue(text.contains("String(localized:\"\(key)\","), "\(key) is looked up by its key")
        }
        XCTAssertTrue(text.contains(".accessibilityLabel(\"ultra.source.label\")"))
        XCTAssertTrue(text.contains(".accessibilityValue(model.selected==.ultra?\"ultra.source.ultra\":(model.selected==.publisher?\"ultra.source.publisher\":\"ultra.source.mine\"))"),
                      "the spoken value is a bare-literal ternary over the selected source")
        XCTAssertTrue(text.contains(".accessibilityHint(\"a11y.chapters.source.hint\")"))
        XCTAssertTrue(text.contains(".macTooltip(\"ultra.source.label\")"))
        XCTAssertFalse(text.contains("@Environment"), "the switch is by value: no store, no environment")
    }

    // MARK: - The Topics settings section

    private static let settingsViewPath = "YourPods/YourPods/Views/SettingsView.swift"
    private static let topicSettingsPath = "YourPods/YourPods/Views/Ultra/UltraTopicSettingsSection.swift"

    /// The `if` statements of `source` whose braces enclose the first `construction`, outermost first: each one's condition and its
    /// body, whitespace removed. Code only (comments and string text are blanked). nil when `construction` is not in the code.
    /// A brace inside the condition's parentheses (a closure) does not open the body.
    private static func enclosingIfs(of construction: String, in source: String) -> [(condition: String, body: String)]? {
        let text = SourceScanning.masked(source)
        guard let at = SourceScanning.indices(of: construction, in: text).first else { return nil }
        var found: [(condition: String, body: String)] = []
        for start in text.indices where start + 2 < text.count && text[start] == "i" && text[start + 1] == "f" && text[start + 2].isWhitespace {
            // An identifier ending in "if" and a `#if` directive are not statements.
            if start > 0, SourceScanning.isIdentifier(text[start - 1]) || text[start - 1] == "#" { continue }
            var parens = 0
            var open = start + 2
            while open < text.count {
                let c = text[open]
                if c == "(" { parens += 1 } else if c == ")" { parens -= 1 }
                if c == "{" && parens <= 0 { break }
                open += 1
            }
            guard open < text.count, open < at, let close = SourceScanning.matching(text, open: open), at < close else { continue }
            found.append((String(text[(start + 2)..<open]).filter { !$0.isWhitespace },
                          String(text[(open + 1)..<close]).filter { !$0.isWhitespace }))
        }
        return found
    }

    /// Settings draws the Ultra pane's sections behind the store's flag and nothing else, in the web's order: the allowance, the
    /// source pickers, the unlock switch, the gauge switch, Topics, then Delete Ultra history (its
    /// second placement, for a lapsed account outside the flag, is pinned by `UltraDarkGuardTests`). The flag is read from the optional key SettingsView already has the means
    /// to hold (a Mac sheet inherits no environment, so a missing key reads nil and draws no section). The pane is its own gate
    /// (`pane.shows(.ultra)`), so no Ultra section sits in the Playback pane any more, and the flag's block holds nothing else.
    func test_settings_drawTheUltraPane_behindOnlyTheStoresFlag_inTheWebsOrder() throws {
        let text = try source(Self.settingsViewPath)
        let code = Self.squeeze(text)
        XCTAssertTrue(code.contains("@Environment(\\.ultraStore)privatevarultraStore"), "Settings reads the optional `\\.ultraStore` key")
        XCTAssertFalse(code.contains("@Environment(UltraStore.self)"), "a required environment object traps in a Mac sheet window")
        for section in ["UltraAllowanceSettingsSection", "UltraSourceSettingsSection", "UltraUnlockSettingsSection", "UltraGaugeSettingsSection",
                        "UltraTopicSettingsSection"] {
            XCTAssertEqual(count(of: "\(section)(", in: code), 1, "\(section) is built once")
            let ifs = try XCTUnwrap(Self.enclosingIfs(of: "\(section)()", in: text), "Settings builds `\(section)()`")
            XCTAssertEqual(ifs.map(\.condition), ["pane.shows(.ultra)", "ultraStore?.isEnabled==true"],
                           "\(section) sits in the Ultra pane's block, and the store's flag is the only other gate")
            XCTAssertEqual(ifs.last?.body, "UltraAllowanceSettingsSection()UltraSourceSettingsSection()UltraUnlockSettingsSection()UltraGaugeSettingsSection()UltraTopicSettingsSection()UltraHistorySettingsSection(purger:playerManager.ultraHistoryPurger)",
                           "the flag's block is the allowance, the source pickers, the unlock switch, the gauge switch, Topics and, last as on the web, Delete Ultra history, in the web's order, and nothing else")
        }
    }

    /// The allowance section is a header, the meter once the store has the allowance, and the Open Ultra button. It is not the gate (its
    /// one call site is) and it reads the store only for the allowance it draws; the button goes through the navigation state, and on the
    /// Mac also raises the main window, because the Settings window is its own scene.
    func test_theAllowanceSection_isAHeaderAMeterAndAnOpenButton_andIsNotTheGate() throws {
        let section = try squeezed(Self.allowanceSettingsPath)
        XCTAssertTrue(section.contains("structUltraAllowanceSettingsSection:View{"), "the section is a View")
        XCTAssertTrue(section.contains("@Environment(\\.ultraStore)privatevarultraStore"), "it reads the optional key")
        XCTAssertTrue(section.contains("@Environment(NavigationState.self)privatevarnavigationState"), "Open Ultra goes through the navigation state")
        XCTAssertTrue(section.contains("letcredits=ultraStore?.credits"), "the meter is drawn from the store's allowance, once it has one")
        XCTAssertTrue(section.contains("UltraCreditMeter(credits:credits)"))
        XCTAssertTrue(section.contains("label:{HStack(spacing:8){Text(UltraPageCopy.openUltra)"),
                      "the button is named by its title, inside its label closure, beside the New word")
        XCTAssertFalse(section.contains(".accessibilityLabel("), "no override: VoiceOver reads the label, \"Open Ultra, New\"")
        XCTAssertTrue(section.contains("@Environment(MacMenuBarLifecycle.self)privatevarlifecycle:MacMenuBarLifecycle?"),
                      "the lifecycle is read as an optional: the hidden-Settings sheet on the Mac injects none, and a required read traps there")
        XCTAssertEqual(count(of: "MacMenuBarLifecycle.self", in: section), 1, "and is read once")
        XCTAssertTrue(section.contains("ifletlifecycle{navigationState.go(to:.ultra)lifecycle.raiseMainWindow()}else{"),
                      "with a lifecycle (the Settings window, its own scene) the existing main window is raised")
        XCTAssertTrue(section.contains("navigationState.goClosingModal(to:.ultra)"),
                      "without one (the hidden-Settings sheet, already in the main window) the sheet closes or shows Ultra")
        XCTAssertTrue(try source(Self.allowanceSettingsPath).contains("⟦ULTRA⟧"), "and the fallback logs itself")
        XCTAssertFalse(section.contains("openWindow"), "openWindow(id:) on a WindowGroup creates a window; the lifecycle raises the one that exists")
        let lifecycle = try source("YourPods/YourPods/Mac/MacMenuBarLifecycle.swift")
        XCTAssertTrue(lifecycle.contains("    func raiseMainWindow() {\n        openMainWindow()"), "the lifecycle exposes its raise-or-open logic")
        XCTAssertTrue(lifecycle.contains("    private func openMainWindow() {"), "and keeps the logic itself private")
        XCTAssertTrue(section.contains("UltraPageCopy.allowanceHeading") && section.contains(".accessibilityAddTraits(.isHeader)"), "a header with the heading trait")
        XCTAssertFalse(section.contains("isEnabled"), "the section is not the gate: its one call site is")
        for forbidden in ["Task{", "await", "refreshAndSync", "PodcastManager", ".onChange(", ".help(", "withAnimation", ".animation(", "print("] {
            XCTAssertFalse(section.contains(forbidden), "the section must not contain `\(forbidden)`")
        }
        let meter = try squeezed(Self.creditMeterPath)
        XCTAssertTrue(meter.contains("ifletshare=UltraGauge.share(credits)") && meter.contains("ProgressView(value:share)")
                      && meter.contains(".tint(UltraGauge.level(share).tint)") && meter.contains(".accessibilityHidden(true)")
                      && meter.contains(".accessibilityElement(children:.combine)"),
                      "the meter draws only with an allowance; the bar is decoration in the level's colour, the text beside it says the same")
    }

    /// Two switches and a choice for the three synced keys. The view writes the property and nothing more: the next sync cycle's
    /// settings step diffs the payload against its base and sends the changed keys, as it does for every other synced setting.
    func test_theTopicsSection_isTwoSwitchesAndAChoice_boundToTheSettingsOwner_andPushesNothingItself() throws {
        let section = try squeezed(Self.topicSettingsPath)
        XCTAssertTrue(section.contains("structUltraTopicSettingsSection:View{"), "the section is a View")
        XCTAssertTrue(section.contains("@Environment(SettingsManager.self)privatevarsettings"), "it reads the settings owner")
        XCTAssertEqual(count(of: "Toggle(", in: section), 2, "two switches")
        XCTAssertEqual(count(of: "Picker(", in: section), 1, "one choice")
        for key in ["ultraTopicJumpNote", "ultraTopicJumpSound"] {
            XCTAssertTrue(section.contains("get:{settings.\(key)}"), "\(key): the switch reads the setting")
            XCTAssertTrue(section.contains("set:{settings.\(key)=$0}"), "\(key): and writes it, the way every other synced switch does")
        }
        XCTAssertTrue(section.contains("selection:UltraTopicSettings.nextBinding(settings)"),
                      "the choice goes through the helper whose reads and writes the tests drive")
        XCTAssertTrue(section.contains(".tag(UltraTopicSettings.nextPart)") && section.contains(".tag(UltraTopicSettings.nextItem)"),
                      "the choices are tagged with the two stored words")
        XCTAssertTrue(section.contains("UltraResultsCopy.topicsHeading"), "the header is the Topics heading the results already use")
        XCTAssertTrue(section.contains("}header:{") && section.contains("}footer:{"), "a header and a footer")
        XCTAssertEqual(count(of: ".accessibilityLabel(", in: section), 2, "each switch is named for VoiceOver; the native picker speaks for itself")
        XCTAssertEqual(count(of: ".accessibilityHint(", in: section), 2, "and each says what it does")
        for forbidden in ["ultraStore", "UltraStore", "ultraRun", "Task{", "await", "refreshAndSync", "PodcastManager", "syncSettings",
                          ".onChange(", ".help(", "withAnimation", ".animation(", "print("] {
            XCTAssertFalse(section.contains(forbidden), "the section must not contain `\(forbidden)`: the call site is the gate and the sync cycle is the push")
        }
    }

    func test_scanner_readsTheIfsAroundASectionByBraces() throws {
        let planted = """
        Form {
            if pane.shows(.playback) {
                // if ultraStore?.isEnabled == true { UltraTopicSettingsSection() }
                if items.contains(where: { $0.isOn }) { Text("x") }
                if ultraStore?.isEnabled == true {
                    UltraTopicSettingsSection()
                }
            }
            UltraTopicSettingsSection()
        }
        """
        let ifs = try XCTUnwrap(Self.enclosingIfs(of: "UltraTopicSettingsSection()", in: planted))
        XCTAssertEqual(ifs.map(\.condition), ["pane.shows(.playback)", "ultraStore?.isEnabled==true"])
        XCTAssertEqual(ifs.last?.body, "UltraTopicSettingsSection()")
        let withDirective = "#if os(macOS)\nText(\"a\")\n#else\nText(\"b\")\n#endif\nForm { if pane.shows(.playback) { UltraTopicSettingsSection() } }"
        XCTAssertEqual(try XCTUnwrap(Self.enclosingIfs(of: "UltraTopicSettingsSection()", in: withDirective)).map(\.condition), ["pane.shows(.playback)"],
                       "a #if directive is not an if statement")
        let bare = "Form { if pane.shows(.playback) { UltraTopicSettingsSection() } }"
        XCTAssertEqual(try XCTUnwrap(Self.enclosingIfs(of: "UltraTopicSettingsSection()", in: bare)).map(\.condition), ["pane.shows(.playback)"],
                       "a section outside the flag is seen as one")
        XCTAssertEqual(try XCTUnwrap(Self.enclosingIfs(of: "UltraTopicSettingsSection()", in: "Form { UltraTopicSettingsSection() }")).count, 0)
        XCTAssertNil(Self.enclosingIfs(of: "UltraTopicSettingsSection()", in: "// UltraTopicSettingsSection()\nlet s = \"UltraTopicSettingsSection()\""),
                     "a comment and a string are not a construction")
    }

    // MARK: - The unlock card

    private static let ultraViewsDirectory = "YourPods/YourPods/Views/Ultra"

    /// The card is a native confirmation, reads the store through the optional key and the switch through the settings owner, and
    /// is the one view that calls `unlock` for a listener's first tap.
    func test_theUnlockCardView_confirmsNatively_readsTheStoreByTheOptionalKey_andAnnouncesItsChanges() throws {
        let text = try squeezed(Self.unlockCardPath)
        let required = [
            "structUltraUnlockCard:View{",
            "@Environment(\\.ultraStore)privatevarultraStore",
            "@Environment(SettingsManager.self)privatevarsettings",
            ".confirmationDialog(", "titleVisibility:.visible", "role:.cancel",
            "UltraCardState.resolve(", "UltraCardMemory.sawUnready(", "UltraUnlockAction.decide(",
            "instant:settings.ultraInstantUnlock", "rateLimited:store.isRateLimited", "retryFigures:",
            "awaitstore.unlock(subject)", "UltraResultsCopy.tryAgain", ".disabled(rateLimited)",
            ".accessibilityElement(children:.contain)", ".accessibilityHint(UltraCardCopy.cost)",
            ".accessibilityLabel(UltraCardCopy.heading(for:state))",
            "AccessibilityNotification.Announcement(", "UltraCardCopy.announcement(from:old,to:new)",
            // A confirmation is dismissed when the card changes kind while it is up.
            "ifconfirming!=nil,!UltraCardCopy.sameKind(old,new){confirming=nil}",
        ]
        for needle in required {
            XCTAssertTrue(text.contains(needle), "the card lost `\(needle)`")
        }
        // The one-shot `TimelineView` that re-enables a rate-limited button is deliberately not pinned: it is a design choice the
        // controller may strike (see the design decisions above), and `LiveCaptionsSourceGuardTests` bans `TimelineView(` only in the
        // two Mac/Transcription caption files, so the card does not trip it.
        // No spinner (Reduce Motion), no menu shortcut, no markOpened, and the card never matches the
        // 402 cases (it reads `UltraAttempt`): the allowlist guard keeps those three files.
        for forbidden in ["ProgressView", ".keyboardShortcut", "markOpened", "ultraRun", ".ultraRequired", ".ultraCreditsExhausted",
                          "print("] {
            XCTAssertFalse(text.contains(forbidden), "the card must not contain `\(forbidden)`")
        }
    }

    /// The app now sends the notices, so the working note promises one. The earlier per-file loop
    /// over every Ultra view for "tell you" is dropped on purpose: a view may say so now. The English is the web's, in the catalog and in
    /// `UltraCardCopy`.
    func test_theWorkingNote_promisesTheNoticeTheAppNowSends() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let catalogURL = root.appendingPathComponent("YourPods/YourPods/Localizable.xcstrings")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL))
        let strings = try XCTUnwrap((object as? [String: Any])?["strings"] as? [String: Any])
        let entry = try XCTUnwrap(strings["ultra.card.workingNote"] as? [String: Any], "the catalog lost ultra.card.workingNote")
        let english = ((entry["localizations"] as? [String: Any])?["en"] as? [String: Any])?["stringUnit"] as? [String: Any]
        let value = try XCTUnwrap(english?["value"] as? String)
        XCTAssertEqual(value, "You can close this; we'll tell you when it's ready.", "the web's sentence")
        XCTAssertTrue(Self.promisesANotice(value))
        let card = try source("YourPods/YourPods/Views/Ultra/UltraCardCopy.swift")
        XCTAssertTrue(card.contains("defaultValue: \"You can close this; we'll tell you when it's ready.\""), "the default value is the catalog's English")
        let banner = try source(Self.bannerPath)
        XCTAssertTrue(banner.contains("store.expireNotice("), "and the app does send the notice the note promises")
    }

    private static func promisesANotice(_ text: String) -> Bool {
        text.range(of: #"(?i)tell\s+you"#, options: .regularExpression) != nil
    }

    func test_promisesANotice_matchesTheTellYouPhrase_andNotTheWorkingNote() {
        XCTAssertTrue(Self.promisesANotice("You can close this; we'll tell you when it's ready."))
        XCTAssertTrue(Self.promisesANotice("You can close this; we\u{2019}ll tell you when it\u{2019}s ready."))
        XCTAssertFalse(Self.promisesANotice("You can close this. Results appear here when they're ready."))
    }

    /// The card is drawn between the action buttons and the chapters row, only for an enabled, connected store, and keyed on the
    /// episode so its memory of the unready state starts afresh for each one.
    func test_theUnlockCard_sitsBetweenTheActionButtonsAndTheChaptersRow_forAnEnabledConnectedStore() throws {
        let raw = try source(Self.sheetPath)
        let body = try XCTUnwrap(Self.body(of: "var body: some View", in: raw), "the sheet lost its body")
        XCTAssertEqual(count(of: "ultraUnlockCard(for:subject)", in: body), 1, "the card is drawn in one place")
        let actions = try XCTUnwrap(body.range(of: "actionButtonsSection"))
        let card = try XCTUnwrap(body.range(of: "ultraUnlockCard(for:subject)"))
        let chapters = try XCTUnwrap(body.range(of: "chaptersTranscriptSection"))
        XCTAssertLessThan(actions.lowerBound, card.lowerBound, "the card comes after the action buttons")
        XCTAssertLessThan(card.lowerBound, chapters.lowerBound, "and before the Chapters and Transcript buttons")

        let slot = try XCTUnwrap(Self.body(of: "func ultraUnlockCard(for", in: raw), "the sheet lost `ultraUnlockCard(for:)`")
        XCTAssertTrue(slot.hasPrefix("ifletstore=ultraStore,store.isEnabled,store.isConnected,letsubject{"),
                      "the card is drawn for an enabled store that is connected and an episode that has a subject, and for nothing else")
        XCTAssertTrue(slot.contains("UltraUnlockCard(subject:subject,durationSec:episode.durationSeconds,feed:ultraCardFeed(for:subject,in:store))"),
                      "the card is told the subject, the feed-stated length and the podcast's feed value")
        XCTAssertTrue(slot.contains(".id(subject.keys.first?.raw"), "keyed on the episode, so its memory starts afresh for each one")
        // The sheet marks an episode opened in exactly
        // two places, `registerUltraSheet` and `loadUltraResults`, and the card (a child of the sheet) none.
        XCTAssertEqual(count(of: "markOpened(", in: Self.squeeze(raw)), 1, "the sheet marks an episode opened in one place: registerUltraSheet")
        XCTAssertFalse(try squeezed(Self.unlockCardPath).contains("markOpened"), "and the card, a child of the sheet, marks none")
    }

    // MARK: - The free example card

    /// The card is drawn directly above the unlock card, for any account, once the podcast is a showcase podcast, and it sends nothing.
    func test_theShowcaseCard_isDrawnDirectlyAboveTheUnlockCard_behindIsShowcase_andLinksToThePodcastPage() throws {
        let raw = try source(Self.sheetPath)
        let body = try XCTUnwrap(Self.body(of: "var body: some View", in: raw), "the sheet lost its body")
        XCTAssertEqual(count(of: "ultraShowcaseCard(for:subject)", in: body), 1, "the card is drawn in one place")
        XCTAssertTrue(body.contains("ultraShowcaseCard(for:subject)ultraUnlockCard(for:subject)"),
                      "directly above the unlock card, so a showcase podcast on an Ultra account shows the two together")

        let slot = try XCTUnwrap(Self.body(of: "func ultraShowcaseCard(for", in: raw), "the sheet lost `ultraShowcaseCard(for:)`")
        XCTAssertTrue(slot.hasPrefix("ifletstore=ultraStore,letsubject,store.isShowcase(feedKey:subject.feedKey){"),
                      "drawn for a subject whose podcast the session's list names, for any account: not behind the flag")
        XCTAssertTrue(slot.contains("UltraShowcaseCard(lines:UltraShowcaseCopy.lines(hasUltra:store.isEnabled,isReady:store.showcaseEpisodeIsReady(subject),title:store.showcaseTitle(feedKey:subject.feedKey)),onAbout:{aboutPodcast()})"),
                      "the card is told its lines (the account, whether the episode is ready, the listed title) and the About action")
        XCTAssertFalse(slot.contains("load"), "the slot sends nothing: the reads stay in `loadUltraResults`")

        // The About action names no Ultra symbol: it dismisses the sheet, waits as the metadata link does, then opens the podcast's page.
        let about = try XCTUnwrap(Self.body(of: "func aboutPodcast()", in: raw), "the sheet lost `aboutPodcast()`")
        XCTAssertFalse(about.lowercased().contains("ultra"), "the action names no Ultra symbol")
        XCTAssertTrue(about.contains("dismiss()DispatchQueue.main.asyncAfter(deadline:.now()+0.3){"),
                      "it dismisses first, then waits the metadata link's 0.3 s")
        XCTAssertTrue(about.contains("awaitnavigationState.openPodcastPage(feedUrl:feedUrl,subscriptions:podcastManager.subscriptions,router:.live(podcastManager:podcastManager))"),
                      "and opens the page through the navigation state, with the live router")
    }

    /// The About action reads the podcast's address while the episode is still there: a refresh or an unsubscribe can delete the model in
    /// the 0.3 s between the tap and the page (the body guards with `episodeIsGone` for the same reason), so the address is captured before
    /// `dismiss()` and the delayed closure never reads the episode. A second tap while one is opening does nothing: two taps would open the
    /// page twice (two reads, two presentations).
    func test_aboutPodcast_capturesTheAddressBeforeTheSheetCloses_andIgnoresASecondTap() throws {
        let raw = try source(Self.sheetPath)
        let about = try XCTUnwrap(Self.body(of: "func aboutPodcast()", in: raw), "the sheet lost `aboutPodcast()`")
        XCTAssertEqual(Self.aboutProblems(in: about), [], "`aboutPodcast()` reads the model late or can run twice")
        XCTAssertEqual(count(of: "@Stateprivatevarshowcase", in: Self.squeeze(raw)), 0, "no stray state")
        XCTAssertEqual(count(of: "@StateprivatevarisOpeningAbout=false", in: Self.squeeze(raw)), 1, "the re-entry flag is one `@State`, false at first")

        // Planted negatives: the form the action had, the address read after the sheet closes, and no guard.
        let oldForm = Self.squeeze("""
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                Task { await navigationState.openPodcastPage(feedUrl: episode.podcastUrl ?? "", subscriptions: podcastManager.subscriptions,
                                                             router: .live(podcastManager: podcastManager)) }
            }
            """)
        XCTAssertEqual(Self.aboutProblems(in: oldForm), ["no re-entry guard", "the address is not captured before dismiss()", "the delayed closure reads the episode"],
                       "planted: the old action is flagged three ways")
        let late = Self.squeeze("""
            guard !isOpeningAbout else { return }
            isOpeningAbout = true
            dismiss()
            let feedUrl = episode.podcastUrl ?? ""
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { Task { await navigationState.openPodcastPage(feedUrl: feedUrl) } }
            """)
        XCTAssertEqual(Self.aboutProblems(in: late), ["the address is not captured before dismiss()"], "planted: the address read after dismiss() is flagged")
        let unguarded = Self.squeeze("""
            let feedUrl = episode.podcastUrl ?? ""
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { Task { await navigationState.openPodcastPage(feedUrl: feedUrl) } }
            """)
        XCTAssertEqual(Self.aboutProblems(in: unguarded), ["no re-entry guard"], "planted: no guard is flagged")
    }

    /// What is wrong with a squeezed `aboutPodcast()` body: no guard on the flag set before anything runs, the address not read into a local
    /// before `dismiss()`, or the delayed closure reading the episode.
    private static func aboutProblems(in squeezedBody: String) -> [String] {
        var problems: [String] = []
        let dismiss = squeezedBody.range(of: "dismiss()")
        if let guardAt = squeezedBody.range(of: "guard!isOpeningAboutelse{"), let setAt = squeezedBody.range(of: "isOpeningAbout=true"),
           let dismiss, guardAt.lowerBound < setAt.lowerBound, setAt.lowerBound < dismiss.lowerBound {
            // guarded
        } else {
            problems.append("no re-entry guard")
        }
        if let capture = squeezedBody.range(of: "letfeedUrl=episode.podcastUrl??\"\""), let dismiss, capture.lowerBound < dismiss.lowerBound {
            // captured
        } else {
            problems.append("the address is not captured before dismiss()")
        }
        if let delayed = squeezedBody.range(of: "asyncAfter"), squeezedBody[delayed.upperBound...].contains("episode") {
            problems.append("the delayed closure reads the episode")
        }
        return problems
    }

    /// The sheet's body runs on every playback tick on a showcase episode, and the card reads these lookups on each pass. Each is a set or
    /// dictionary lookup by the feed key the caller already holds: none parses a URL, and none walks the list. The title map and the key
    /// set are built once, where the list is written.
    func test_theShowcaseLookups_parseNoURL_andWalkNoList_onAnyPass() throws {
        let raw = try source(Self.storePath)
        for name in ["func isShowcase(feedKey:", "func showcaseTitle(feedKey:", "func showcaseEpisodeIsReady(", "func unlockIsFree(for"] {
            let body = try XCTUnwrap(Self.body(of: name, in: raw), "the store lost `\(name)`")
            XCTAssertEqual(Self.perPassCostProblems(in: body), [], "`\(name)` costs more than a lookup on a pass")
        }
        let list = try XCTUnwrap(Self.body(of: "private(set) var showcaseFeeds: [UltraShowcaseFeed]", in: raw), "the store lost the list's observer")
        XCTAssertTrue(list.contains("showcaseFeedKeys=keys") && list.contains("showcaseTitles=titles"),
                      "the observer builds the key set and the title map once, from one pass over the list")
        XCTAssertEqual(count(of: "UltraFeedKey.key(", in: list), 1, "one parse per listed entry, when the list is written")

        // Planted negatives: each old form is flagged.
        let walk = Self.squeeze("return showcaseFeeds.first { UltraFeedKey.key($0.feedUrl) == feedKey }?.title ?? \"\"")
        XCTAssertEqual(Self.perPassCostProblems(in: walk), ["UltraFeedKey.key(", "showcaseFeeds", ".first{"], "planted: the title walk is flagged")
        let reparse = Self.squeeze("let held = episode(for: subject); guard feed(forFeedUrl: subject.podcastUrl) != nil else { return nil }")
        XCTAssertEqual(Self.perPassCostProblems(in: reparse), ["feed(forFeedUrl:"], "planted: the URL re-parse is flagged")
    }

    /// What costs more than a lookup: parsing a feed URL, reading the list, or filtering or searching a collection.
    private static func perPassCostProblems(in squeezedBody: String) -> [String] {
        ["UltraFeedKey.key(", "feed(forFeedUrl:", "showcaseFeeds", ".first{", ".filter{"].filter { squeezedBody.contains($0) }
    }

    /// The card holds no store: it is drawn from lines the sheet built. Its badge, heading and lines are one VoiceOver element inside a
    /// container, and "About this podcast" is a separate button, drawn only when there is an action to run.
    func test_theShowcaseCard_holdsNoStore_isOneCombinedElement_andAboutIsASeparateHintedButton() throws {
        let text = try squeezed(Self.showcaseCardPath)
        for needle in [
            "structUltraShowcaseCard:View{", "letlines:[String]", "letonAbout:(()->Void)?",
            "UltraBadge()", "Text(UltraShowcaseCopy.heading)", ".font(.headline)", ".font(.subheadline)", ".foregroundStyle(.secondary)",
            ".padding(12)", ".background(.quaternary,in:.rect(cornerRadius:12))",
            ".accessibilityElement(children:.combine)", ".accessibilityElement(children:.contain)",
            "ifletonAbout{", "Button(action:onAbout)", "Text(UltraShowcaseCopy.about)",
            ".accessibilityHint(UltraShowcaseCopy.aboutHint)", ".macTooltip(UltraShowcaseCopy.aboutHint)",
        ] {
            XCTAssertTrue(text.contains(needle), "the card lost `\(needle)`")
        }
        for forbidden in ["ultraStore", "UltraStore", "@Environment", ".help(", "Task{", "await", "print("] {
            XCTAssertFalse(text.contains(forbidden), "the card must not contain `\(forbidden)`: it holds no store and sends nothing")
        }
        XCTAssertEqual(count(of: ".accessibilityElement(children:.combine)", in: text), 1, "the badge, heading and lines are one element")
        XCTAssertEqual(count(of: ".accessibilityElement(children:.contain)", in: text), 1, "inside one container")
        // The container comes after the combined element in modifier order, because it wraps the whole card, About button included.
        let combine = try XCTUnwrap(text.range(of: ".accessibilityElement(children:.combine)"))
        let button = try XCTUnwrap(text.range(of: "Button(action:onAbout)"))
        let contain = try XCTUnwrap(text.range(of: ".accessibilityElement(children:.contain)"))
        XCTAssertLessThan(combine.lowerBound, button.lowerBound, "the About button is not part of the combined element")
        XCTAssertLessThan(button.lowerBound, contain.lowerBound, "the container wraps the button")
    }

    /// The unlock card reads the free flag from the store once per body, hands it to the resolver and the copy, and a free Try again passes
    /// free figures too, where the press and the Mac menu command share one helper so they cannot disagree.
    func test_theUnlockCard_readsTheFreeFlagOnce_andTellsTheResolverTheCopyAndTheRetryFigures() throws {
        let raw = try source(Self.unlockCardPath)
        let text = Self.squeeze(raw)
        XCTAssertEqual(count(of: "store.unlockIsFree(for:subject)", in: text), 2,
                       "the body reads it once, and the retry figures' helper once: nowhere else")
        XCTAssertTrue(text.contains("letfree=store.unlockIsFree(for:subject)"), "the body's read")
        XCTAssertTrue(text.contains("sawUnready:seen,attempt:store.attempt(for:subject),free:free)"), "the resolver is told")
        XCTAssertTrue(text.contains("UltraCardCopy.bodyLines(for:state,allowance:store.credits?.allowance,free:free)"), "the copy is told")
        XCTAssertTrue(text.contains(".accessibilityHint(UltraCardCopy.freeHint)") && text.contains(".accessibilityHint(UltraCardCopy.cost)"),
                      "a free card's buttons hint that nothing is used, an ordinary card's say part of the allowance is")
        let helper = try XCTUnwrap(Self.body(of: "func retryFigures(", in: raw), "the card lost its retry figures helper")
        XCTAssertTrue(helper.contains("UltraUnlockFigures.resolve(episode:episode,credits:credits,durationSec:durationSec,free:store.unlockIsFree(for:subject))"),
                      "the helper asks the figures for the free flag")
        for name in ["func press(", "func menuCommand("] {
            let member = try XCTUnwrap(Self.body(of: name, in: raw), "the card lost `\(name)`")
            XCTAssertTrue(member.contains("letretry=retryFigures(store:store,episode:episode)"), "\(name) takes its figures from the shared helper")
        }
    }

    /// A library podcast's card waits for the store's read of the podcast (nil keeps it hidden). A podcast that is not in the library
    /// sends nothing before the tap: the card is told a supported feed. The store decides the value
    /// (`UltraStore.cardFeed`, whose values `UltraOnlyLookupGateTests.test_cardFeed_table` pins, the Ultra-only mode's included); the
    /// sheet hands it its own library check.
    func test_theFeedTheCardIsTold_isTheStoresForALibraryPodcast_andALocalSupportedValueOtherwise() throws {
        let raw = try source(Self.sheetPath)
        let feed = try XCTUnwrap(Self.body(of: "func ultraCardFeed(for", in: raw), "the sheet lost `ultraCardFeed(for:in:)`")
        XCTAssertTrue(feed.contains("letinLibrary=podcastManager.subscriptions.contains(where:{UltraFeedKey.key($0.url)==subject.feedKey})"))
        XCTAssertTrue(feed.contains("returnstore.cardFeed(for:subject,inLibrary:inLibrary)"), "the store decides, told the library check")
        XCTAssertFalse(feed.contains("load"), "choosing the value sends nothing")
        let store = try source("YourPods/YourPods/State/Ultra/UltraStore.swift")
        let decide = try XCTUnwrap(Self.body(of: "static func cardFeed(", in: store), "the store lost `cardFeed(inLibrary:…)`")
        XCTAssertTrue(decide.contains("letlocal=UltraFeedInfo(supported:true,reason:nil)guardinLibraryelse{returnlocal}"),
                      "locally built for a podcast outside the library")
        XCTAssertTrue(decide.contains("ifletread{returnread.feed}"), "the store's value for a library podcast, nil until its read arrives")
    }

    /// The key carries whether the held episode is ready, which flips once per readiness and never when the
    /// results land, so the results are not read twice. No generation term: each answer would restart the reads.
    func test_theTaskKey_carriesWhetherTheEpisodeIsReady_andNoGenerationOfItsOwn() throws {
        let raw = try source(Self.sheetPath)
        let key = try XCTUnwrap(Self.body(of: "func ultraTaskKey(for", in: raw), "the sheet lost `ultraTaskKey(for:)`")
        XCTAssertTrue(key.contains("store.episode(for:subject)?.state==.ready"),
                      "the reads run again when an unlock finishes while the sheet is open")
        XCTAssertFalse(key.contains("generation"), "a term that turns false when the results land would restart the reads at every answer")
    }

    // MARK: - The unlock switch in Settings

    /// One switch, bound through the helper to the settings owner, with its footer as the hint. The view writes nothing itself: the
    /// next sync cycle's settings step sends the changed key.
    func test_theUnlockSection_isOneSwitchBoundThroughTheHelper_withAFooterAHintAndNothingElse() throws {
        let section = try squeezed(Self.unlockSettingsPath)
        XCTAssertTrue(section.contains("structUltraUnlockSettingsSection:View{"), "the section is a View")
        XCTAssertTrue(section.contains("@Environment(SettingsManager.self)privatevarsettings"), "it reads the settings owner")
        XCTAssertEqual(count(of: "Toggle(", in: section), 1, "one switch")
        XCTAssertTrue(section.contains("Toggle(Self.title,isOn:UltraUnlockSettings.instantBinding(settings))"),
                      "the switch goes through the helper whose reads and writes the tests drive")
        XCTAssertTrue(section.contains("get:{settings.ultraInstantUnlock}") && section.contains("set:{settings.ultraInstantUnlock=$0}"),
                      "the helper reads and writes the existing synced key, the way every other synced switch does")
        XCTAssertTrue(section.contains("}footer:{Text(Self.hint)}"), "the hint is the footer under the switch")
        XCTAssertEqual(count(of: ".accessibilityLabel(Self.title)", in: section), 1, "the switch is named for VoiceOver")
        XCTAssertEqual(count(of: ".accessibilityHint(Self.hint)", in: section), 1, "and says what it does: the footer is its hint")
        for forbidden in ["ultraStore", "UltraStore", "ultraRun", "Task{", "await", "refreshAndSync", "PodcastManager", "syncSettings",
                          ".onChange(", ".help(", "withAnimation", ".animation(", "print("] {
            XCTAssertFalse(section.contains(forbidden), "the section must not contain `\(forbidden)`: the call site is the gate and the sync cycle is the push")
        }
    }

    // MARK: - The gauge switch in Settings

    /// One switch, bound through the helper to the settings owner, with its footer as the hint. The view writes nothing itself: the
    /// next sync cycle's settings step sends the changed key. The section is not the gate: its one call site is.
    func test_theGaugeSection_isOneSwitchBoundThroughTheHelper_withAFooterAHintAndNothingElse() throws {
        let section = try squeezed(Self.gaugeSettingsPath)
        XCTAssertTrue(section.contains("structUltraGaugeSettingsSection:View{"), "the section is a View")
        XCTAssertTrue(section.contains("@Environment(SettingsManager.self)privatevarsettings"), "it reads the settings owner")
        XCTAssertEqual(count(of: "Toggle(", in: section), 1, "one switch")
        XCTAssertTrue(section.contains("Toggle(UltraGaugeCopy.settingsTitle,isOn:UltraGaugeSettings.binding(settings))"),
                      "the switch goes through the helper whose reads and writes the tests drive")
        XCTAssertTrue(section.contains("get:{settings.ultraGauge}") && section.contains("set:{settings.ultraGauge=$0}"),
                      "the helper reads and writes the synced key through the settings owner, the way every other synced switch does")
        XCTAssertTrue(section.contains("}footer:{Text(UltraGaugeCopy.settingsHint)}"), "the hint is the footer under the switch")
        XCTAssertEqual(count(of: ".accessibilityLabel(UltraGaugeCopy.settingsTitle)", in: section), 1, "the switch is named for VoiceOver")
        XCTAssertEqual(count(of: ".accessibilityHint(UltraGaugeCopy.settingsHint)", in: section), 1, "and says what it does: the footer is its hint")
        for forbidden in ["ultraStore", "UltraStore", "Task{", "await", "refreshAndSync", ".onChange(", ".help(", "print("] {
            XCTAssertFalse(section.contains(forbidden), "the section must not contain `\(forbidden)`: the call site is the gate and the sync cycle is the push")
        }
    }

    /// Among the views, the key is read by the switch (to draw and write it) and by the card (to skip the dialog), and by nothing else.
    func test_onlyTheCardAndTheUnlockSection_readTheInstantUnlockKey_amongTheViews() throws {
        let readers = try SourceScanning.swiftSources(under: ["YourPods/YourPods/Views"])
            .filter { Self.readsInstantUnlock($0.text) }
            .map(\.path)
        XCTAssertEqual(readers, [Self.unlockCardPath, Self.unlockSettingsPath],
                       "another view reads ultraInstantUnlock: it would act on, or draw, a setting for a listener without Ultra")
    }

    private static func readsInstantUnlock(_ source: String) -> Bool {
        String(SourceScanning.masked(source)).range(of: #"\bultraInstantUnlock\b"#, options: .regularExpression) != nil
    }

    func test_scanner_readsOnlyCodeForTheInstantUnlockKey() {
        XCTAssertTrue(Self.readsInstantUnlock("let x = settings.ultraInstantUnlock"))
        XCTAssertFalse(Self.readsInstantUnlock("// ultraInstantUnlock\nlet s = \"ultraInstantUnlock\""), "a comment and a string are not a read")
        XCTAssertFalse(Self.readsInstantUnlock("let x = ultraInstantUnlockNote"), "a longer identifier is not the key")
    }

    // MARK: - The allowance ring

    func test_theRing_isPlacedOnceInTheMiniPlayer_andOnceInTheSidebarBottomBar_andTheBarReadsNoGaugeState() throws {
        let bar = try squeezed(Self.barPath)
        XCTAssertEqual(count(of: "UltraGaugeRing(placement:.miniPlayer)", in: bar), 1, "the mini player places the ring once")
        for state in ["ultraGauge", "credits", "UltraGauge."] {
            XCTAssertFalse(bar.contains(state), "the 2 Hz bar body reads no gauge state (`\(state)`): the ring is its own view and its own gate")
        }
        let content = try squeezed(Self.contentViewPath)
        XCTAssertTrue(content.contains(".adaptiveSidebarTabStyle().tabViewSidebarBottomBar{UltraGaugeRing(placement:.sidebar)}"),
                      "the sidebar's bottom bar holds the ring on iPad and Mac")
        XCTAssertEqual(count(of: "UltraGaugeRing(", in: content), 1)
    }

    func test_theRing_gatesOnUltraTheSwitchAndTheAllowance_namesItselfForVoiceOverAndTheMac_andItsPopoverReadsNoEnvironment() throws {
        let views = try squeezed(Self.gaugeViewsPath)
        XCTAssertTrue(views.contains("UltraGaugePlacement.current(for:navigationPresentation)==placement"))
        XCTAssertTrue(views.contains("UltraGauge.ringShare(isUltra:ultraStore?.isEnabled==true,gaugeOn:settings.ultraGauge,credits:ultraStore?.credits)"))
        XCTAssertTrue(views.contains(".accessibilityLabel(UltraGaugeCopy.accessibilityLabel(percent))")
                      && views.contains(".macTooltip(UltraGaugeCopy.accessibilityLabel(percent))"), "named, with the same Mac tooltip")
        XCTAssertTrue(views.contains(".accessibilityHint(UltraGaugeCopy.openHint)"))
        XCTAssertTrue(views.contains(".presentationCompactAdaptation(.popover)"), "a popover on iPhone, not a sheet")
        XCTAssertTrue(views.contains("UltraGaugePress.next(popoverShown:showsPopover)"))
        XCTAssertTrue(views.contains("navigationState.goClosingModal(to:.ultra)"),
                      "inside the hidden-destination sheet the press closes the sheet as it opens Ultra")
        XCTAssertFalse(views.contains("navigationState.go(to:"), "go(to:) would switch tabs behind the hidden-destination sheet")
        let popover = try XCTUnwrap(views.range(of: "structUltraGaugePopover:View{"))
        XCTAssertFalse(views[popover.lowerBound...].contains("@Environment"), "a Mac popover is a window that inherits no managers")
        // A stroked circle is hit-tested on its stroke only, so a plain-style button over the bare dial answers a press on the 3 pt
        // annulus and nothing at its centre; the popover's padding and the empty space beside its shorter line are dead the same way. Each
        // label names its whole rectangle as the tap region (a headless NSHostingView click test showed 0 taps at the ring's centre).
        let ring = try XCTUnwrap(views.range(of: "structUltraGaugeRing:View{"))
        let ringSource = views[ring.lowerBound..<popover.lowerBound]
        let labelStart = try XCTUnwrap(ringSource.range(of: "label:{"), "the ring's Button has a `label: { … }`")
        let afterLabel = ringSource[labelStart.upperBound...]
        let labelEnd = try XCTUnwrap(afterLabel.range(of: "}.buttonStyle(.plain)"), "the ring's label is followed by `.buttonStyle(.plain)`")
        let ringLabel = afterLabel[..<labelEnd.lowerBound]
        XCTAssertTrue(ringLabel.contains("UltraGaugeDial(share:share,size:22)") && ringLabel.contains(".contentShape(Rectangle())"),
                      "the ring's Button label carries `.contentShape(Rectangle())`: its centre is a tap, not only the stroke")
        XCTAssertTrue(views[popover.lowerBound...].contains(".padding(12).contentShape(Rectangle())"),
                      "the popover's Button label names its padded rectangle, after the padding, as the tap region")
        // VoiceOver, in the ring's own source (the popover has a hint of its own, so the whole file would let a deletion here pass):
        // the renewal date is the value, and one activation opens Ultra without the popover, because the label and the value
        // already say what the popover says.
        XCTAssertTrue(ringSource.contains(".accessibilityAction{openUltra()}"),
                      "the ring has one VoiceOver action, and it opens Ultra: one activation, not the popover first")
        XCTAssertTrue(ringSource.contains(".accessibilityValue(UltraGaugeCopy.renewalValue(ultraStore?.credits?.refillAt))"),
                      "the ring's VoiceOver value is the renewal date (empty with no date): the label says the share, the value says when it renews")
        for forbidden in ["TimelineView", "Timer.", "Task.sleep", "withAnimation", ".animation("] {
            XCTAssertFalse(views.contains(forbidden), "no per-tick work in the ring (`\(forbidden)`)")
        }
    }

    /// Among the views, the key is read by its switch, by the ring and by Home's allowance section, and by nothing else.
    func test_onlyTheSwitchTheRingAndTheHomeSection_readTheGaugeKey_amongTheViews() throws {
        let readers = try SourceScanning.swiftSources(under: ["YourPods/YourPods/Views"])
            .filter { String(SourceScanning.masked($0.text)).range(of: #"\bultraGauge\b"#, options: .regularExpression) != nil }
            .map(\.path).sorted()
        XCTAssertEqual(readers, [Self.homeAllowancePath, Self.gaugeSettingsPath, Self.gaugeViewsPath],
                       "another view reads ultraGauge: it would draw the ring for a listener without Ultra")
    }

    func test_theHomeSection_isTheMeterOrTheRing_behindUltraAndAnAllowance_andOpensUltra() throws {
        let section = try squeezed(Self.homeAllowancePath)
        XCTAssertTrue(section.contains("ifultraStore?.isEnabled==true,letcredits=ultraStore?.credits,letshare=UltraGauge.share(credits)"))
        XCTAssertTrue(section.contains("UltraCreditMeter(credits:credits)") && section.contains("UltraGaugeDial(share:share,size:40)"))
        XCTAssertTrue(section.contains("ifsettings.ultraGauge"), "the ring in place of the bar when the switch is on")
        XCTAssertTrue(section.contains("navigationState.goClosingModal(to:.ultra)") && section.contains(".accessibilityHint(UltraGaugeCopy.openHint)"))
        XCTAssertFalse(section.contains("navigationState.go(to:"), "go(to:) would switch tabs behind the hidden-destination sheet")
        XCTAssertTrue(section.contains("Text(UltraPageCopy.allowanceHeading)") && section.contains(".accessibilityAddTraits(.isHeader)"))
        let home = try squeezed("YourPods/YourPods/Views/HomeView.swift")
        XCTAssertTrue(home.contains("HomeSectionResolver.sections(from:settingsManager.homeSectionsLayout,context:NavLayout.RenderContext(ultra:ultraStore?.isEnabled??false))"))
    }

    // MARK: - The transcript and chapters source pickers

    /// Two pickers, each over the helper whose reads and writes the tests drive. The section writes nothing itself: the helper writes the
    /// synced key and the next sync cycle's settings step sends it. It is not the gate (its one call site is), and it never names a
    /// key of the settings owner: the helper does, in this one file.
    func test_theSourceSection_isTwoPickersBoundThroughTheHelper_andPushesNothingItself() throws {
        let section = try squeezed(Self.sourceSettingsPath)
        XCTAssertTrue(section.contains("structUltraSourceSettingsSection:View{"), "the section is a View")
        XCTAssertTrue(section.contains("@Environment(SettingsManager.self)privatevarsettings"), "it reads the settings owner")
        XCTAssertEqual(count(of: "Picker(", in: section), 2, "two pickers: the transcript and the chapters")
        XCTAssertTrue(section.contains("UltraSourceSettings.globalBinding(settings,kind:.transcript)"), "the transcript picker goes through the helper")
        XCTAssertTrue(section.contains("UltraSourceSettings.globalBinding(settings,kind:.chapters)"), "and so does the chapters picker")
        XCTAssertEqual(count(of: "UltraSourceSettings.choices(for:", in: section), 2, "each lists the choices its kind has (the chapters never has mine)")
        XCTAssertTrue(section.contains("}header:{") && section.contains("}footer:{"), "a header and a footer")
        let words = try self.words(Self.sourceSettingsPath)
        XCTAssertTrue(words.contains("systemImage:\"sparkles\""), "the header carries the Ultra glyph")
        XCTAssertEqual(count(of: ".accessibilityHint(", in: section), 2, "each picker says what it does")
        XCTAssertEqual(count(of: ".accessibilityValue(", in: section), 2, "and speaks its selection")
        XCTAssertEqual(count(of: ".macTooltip(", in: section), 2, "and each has a Mac tooltip")
        XCTAssertFalse(words.contains("GlobalSetting"), "no Global Setting row: this IS the global setting")
        for key in ["ultra.podcast.hint", "ultra.source.ultra", "ultra.source.publisher", "ultra.source.mine"] {
            XCTAssertTrue(words.contains("\"\(key)\""), "the section speaks \(key)")
        }
        for word in ["transcriptTitle", "chaptersTitle", "heading", "hint"] {
            XCTAssertTrue(section.contains("UltraSourceSettings.\(word)"), "the section shows the per-podcast section's words: \(word), so it adds no key")
        }
        for forbidden in ["ultraStore", "UltraStore", "ultraRun", "Task{", "await", "refreshAndSync", "PodcastManager", "syncSettings",
                          ".onChange(", ".help(", "withAnimation", ".animation(", "print("] {
            XCTAssertFalse(section.contains(forbidden), "the section must not contain `\(forbidden)`: the call site is the gate and the sync cycle is the push")
        }
    }

    /// Among the views, the global raw keys are named in the section's file and in no other: the pickers' section is where they
    /// are found, and a view that read one would draw, or act on, a source for a listener without Ultra.
    func test_onlyTheSourceSection_namesTheGlobalSourceKeys_amongTheViews() throws {
        let readers = try SourceScanning.swiftSources(under: ["YourPods/YourPods/Views"])
            .filter { Self.namesGlobalSourceKeys($0.text) }
            .map(\.path)
        XCTAssertEqual(readers, [Self.sourceSettingsPath],
                       "another view names ultraTranscriptSourceRaw or ultraChaptersSourceRaw: it would act on, or draw, a setting for a listener without Ultra")
    }

    private static func namesGlobalSourceKeys(_ source: String) -> Bool {
        String(SourceScanning.masked(source)).range(of: #"\bultra(Transcript|Chapters)SourceRaw\b"#, options: .regularExpression) != nil
    }

    func test_scanner_readsOnlyCodeForTheGlobalSourceKeys() {
        XCTAssertTrue(Self.namesGlobalSourceKeys("let x = settings.ultraTranscriptSourceRaw"))
        XCTAssertTrue(Self.namesGlobalSourceKeys("settings.ultraChaptersSourceRaw = nil"))
        XCTAssertFalse(Self.namesGlobalSourceKeys("// ultraTranscriptSourceRaw\nlet s = \"ultraChaptersSourceRaw\""), "a comment and a string are not a read")
        XCTAssertFalse(Self.namesGlobalSourceKeys("let x = podcast.ultraTranscriptSource"), "the podcast's own override is another key")
        XCTAssertFalse(Self.namesGlobalSourceKeys("let x = ultraTranscriptSourceRawValue"), "a longer identifier is not the key")
    }

    func test_scanner_seesASourceSectionOutsideTheFlag() throws {
        let planted = """
        Form {
            if pane.shows(.playback) {
                if ultraStore?.isEnabled == true {
                    UltraUnlockSettingsSection()
                }
                UltraSourceSettingsSection()
            }
        }
        """
        XCTAssertEqual(try XCTUnwrap(Self.enclosingIfs(of: "UltraSourceSettingsSection()", in: planted)).map(\.condition), ["pane.shows(.playback)"],
                       "a section built after the flag's block is seen outside it: the gate test above would fail")
    }

    // MARK: - The per-podcast section

    /// The sheet draws the section before the Reset section, behind the store's flag and nothing else. It reads the flag through the
    /// optional key (a Mac sheet inherits nothing, so a missing key reads nil and draws no section); the seed is
    /// `UltraSheetInjectionTests`'. The section sits outside the credentials section's `if`, which is a different gate.
    func test_podcastSettings_drawTheUltraSectionOnlyBehindTheStoresFlag() throws {
        let text = try source(Self.podcastSettingsSheetPath)
        let code = Self.squeeze(text)
        XCTAssertTrue(code.contains("@Environment(\\.ultraStore)privatevarultraStore"), "the sheet reads the optional `\\.ultraStore` key")
        XCTAssertFalse(code.contains("@Environment(UltraStore.self)"), "a required environment object traps in a Mac sheet window")
        XCTAssertEqual(count(of: "UltraPodcastSettingsSection(", in: code), 1, "the section is built once")
        let ifs = try XCTUnwrap(Self.enclosingIfs(of: "UltraPodcastSettingsSection(", in: text), "the sheet builds `UltraPodcastSettingsSection(`")
        XCTAssertEqual(ifs.map(\.condition), ["ultraStore?.isEnabled==true"], "the store's flag is the only gate")
        // A deliberate change of this pin: the follow control is the section's first row, handed in as a
        // trailing closure, so the section stays store-free and the call site stays the gate. Before it, the block was the bare call.
        XCTAssertEqual(ifs.last?.body,
                       "UltraPodcastSettingsSection(settings:$podcast.effectiveSettings){ifultraStore?.isInLibrary(feedUrl:podcast.url)==true{UltraFollowControl(feedUrl:podcast.url)}}",
                       "the flag's block is the section over the podcast's own settings, with the follow control as its leading row, and nothing else")
        let section = try XCTUnwrap(code.range(of: "UltraPodcastSettingsSection("))
        let reset = try XCTUnwrap(code.range(of: "podcast.effectiveSettings=PodcastSettings()"), "the sheet's Reset section is still there")
        XCTAssertTrue(section.lowerBound < reset.lowerBound, "the section sits before the Reset section")
        let credentials = try XCTUnwrap(code.range(of: "ifpodcast.requiresAuth{"), "the credentials section is still there")
        XCTAssertTrue(credentials.lowerBound < section.lowerBound, "and after the credentials section, whose `if` is not its gate")
    }

    /// Two pickers over one helper, each led by the Global Setting row, with the same hint and a spoken selection. The section is
    /// bound to the podcast's settings by value: it holds no store (its one call site is the gate) and no global key.
    func test_thePodcastSection_isTwoPickersWithAGlobalSettingRow_aHintAndASpokenSelection() throws {
        let section = try squeezed(Self.podcastSettingsPath)
        // A deliberate change of this pin: the section is generic over its leading row.
        XCTAssertTrue(section.contains("structUltraPodcastSettingsSection<Leading:View>:View{"), "the section is a View over a leading row")
        XCTAssertTrue(section.contains("@ViewBuilderletleading:Leading"), "the leading row is a view builder slot, not a store read")
        XCTAssertTrue(section.contains("@Bindingvarsettings:PodcastSettings"), "it edits the podcast's settings by binding")
        XCTAssertEqual(count(of: "UltraSourceSettings.podcastBinding($settings,kind:", in: section), 1, "both pickers are built by one builder over the helper")
        XCTAssertTrue(section.contains("kind:.transcript") && section.contains("kind:.chapters"), "one for each kind")
        XCTAssertEqual(count(of: "Picker(", in: section), 1, "one builder, called for each kind")
        let words = try self.words(Self.podcastSettingsPath)
        XCTAssertTrue(words.contains("Text(String(localized:\"GlobalSetting\")).tag(UltraSource?.none)"),
                      "the first row is Global Setting (the sheet's existing key), tagged nil")
        for key in ["ultra.podcast.heading", "ultra.podcast.transcript", "ultra.podcast.chapters", "ultra.podcast.hint"] {
            XCTAssertTrue(words.contains("\"\(key)\""), "the section shows \(key)")
        }
        XCTAssertTrue(words.contains(".accessibilityValue(") && words.contains("?\"GlobalSetting\":("),
                      "the spoken selection starts from Global Setting")
        XCTAssertTrue(section.contains(".tag(UltraSource?.some("), "and the rows after it are tagged as optionals, or none would ever be selected")
        XCTAssertTrue(section.contains("UltraSourceSettings.choices(for:kind)"), "the rows are the choices its kind has")
        XCTAssertEqual(count(of: ".accessibilityHint(", in: section), 1, "the hint is built once for both")
        XCTAssertEqual(count(of: ".accessibilityValue(", in: section), 1, "and so is the spoken selection")
        XCTAssertTrue(section.contains("}header:{") && section.contains("}footer:{"), "a header and a footer")
        for forbidden in ["ultraStore", "UltraStore", "ultraRun", "Task{", "await", "refreshAndSync", "PodcastManager", "syncSettings",
                          ".onChange(", ".help(", "withAnimation", ".animation(", "print(", "ultraTranscriptSourceRaw", "ultraChaptersSourceRaw"] {
            XCTAssertFalse(section.contains(forbidden), "the section must not contain `\(forbidden)`: the call site is the gate and the sheet's Done is the save")
        }
    }

    // MARK: - The follow control

    /// The sheet draws the control as the section's first row, inside the flag's block and behind the library check taken at the draw. The
    /// section holds the slot first, before its pickers; it reads no store.
    func test_podcastSettings_drawsTheFollowControlFirstInItsUltraSection_behindTheFlagAndTheLibrary() throws {
        let sheet = try source(Self.podcastSettingsSheetPath)
        XCTAssertEqual(count(of: "UltraFollowControl(", in: Self.squeeze(sheet)), 1, "built once")
        let ifs = try XCTUnwrap(Self.enclosingIfs(of: "UltraFollowControl(", in: sheet), "the sheet builds `UltraFollowControl(`")
        XCTAssertEqual(ifs.map(\.condition), ["ultraStore?.isEnabled==true", "ultraStore?.isInLibrary(feedUrl:podcast.url)==true"],
                       "the flag, then the library at the draw: no other gate")
        let section = try squeezed(Self.podcastSettingsPath)
        let slot = try XCTUnwrap(section.range(of: "Section{leadingpicker("), "the section's first row is the slot, before the pickers")
        let firstPicker = try XCTUnwrap(section.range(of: "picker(UltraSourceSettings.transcriptTitle"))
        XCTAssertLessThan(slot.lowerBound, firstPicker.lowerBound, "the control comes before the pickers")
        XCTAssertFalse(section.contains("UltraFollowControl"), "and the section names no control: the call site hands it in")
    }

    /// The sheet reads one podcast's relationship in its task, behind the flag: never `podcast.episodes` in the body or the
    /// task. It reads no episode lengths: nothing estimates episodes left.
    func test_podcastSettings_loadsTheFeed_inATask_behindTheFlag() throws {
        let raw = try source(Self.podcastSettingsSheetPath)
        let sheet = Self.squeeze(raw)
        let task = try XCTUnwrap(Self.body(of: ".task", in: raw), "the sheet has a task")
        let flag = try XCTUnwrap(task.range(of: "isEnabled"), "the task checks the flag first")
        let feed = try XCTUnwrap(task.range(of: "loadFeed(feedUrl:podcast.url,fresh:false)"), "and reads the feed")
        XCTAssertLessThan(flag.lowerBound, feed.lowerBound)
        XCTAssertFalse(sheet.contains("podcast.episodes"), "the sheet never walks the show's whole relationship")
        XCTAssertFalse(sheet.contains("recentDurations") || sheet.contains("UltraRecentDurations"),
                       "no lengths are read: nothing estimates episodes left")
    }

    /// The switch is never `.disabled`. While busy, blocked, offline or rate limited it stays focusable, ignores the tap
    /// and says why in its value. The value is one helper's word in every branch, so English VoiceOver never speaks a key.
    func test_theFollowSwitch_isNeverDisabled_andSaysWhyInItsValue() throws {
        let file = try squeezed(Self.followControlPath)
        XCTAssertFalse(file.contains(".disabled("), "a disabled control drops focus; this one ignores the tap instead")
        XCTAssertEqual(count(of: ".accessibilityValue(", in: file), 1)
        XCTAssertTrue(file.contains(".accessibilityValue(UltraPageCopy.followValue(busy:busy,inert:inert,isOn:isOn))"),
                      "the spoken value is the helper's, whole")
        XCTAssertTrue(file.contains("Toggle(label,isOn:"), "a Toggle named by its label")
        // The switch decides blocked itself, from the store; `why` is only text.
        XCTAssertTrue(file.contains("letinLibrary=self.inLibrary??store.isInLibrary(feedUrl:feedUrl)") && file.contains("letblocked=!inLibrary||"),
                      "blocked is the switch's own, from the library (and from a feed Ultra cannot process)")
        XCTAssertTrue(file.contains("UltraFollowGate.isInert(busy:"), "inert is the gate's")
        XCTAssertTrue(file.contains("UltraFollowGate.shouldSend(turningOn:"), "and so is the decision to send, taken at the tap")
        XCTAssertTrue(file.contains("inLibraryNow:store.isInLibrary(feedUrl:feedUrl)"), "with the library read at the tap")
        XCTAssertTrue(file.contains("store.isFollowing(feedUrl:feedUrl)"), "nothing is optimistic: the toggle reads the store")
        XCTAssertTrue(file.contains("Task{awaitstore.setFollowing(feedUrl:feedUrl,on:"), "the send is the store's action")
        XCTAssertTrue(file.contains("AccessibilityNotification.Announcement("), "a new refusal is announced")
        XCTAssertTrue(file.contains("UltraPageCopy.paused(renewsOn:"), "the paused line")
        XCTAssertTrue(file.contains("UltraFollowGate.notes(refusal:"), "and the notes")
        for forbidden in ["Timer.", "Task.sleep", "withAnimation", ".animation(", ".help(", "print(", "@Environment(UltraStore.self)"] {
            XCTAssertFalse(file.contains(forbidden), "the follow file must not contain `\(forbidden)`")
        }
        XCTAssertTrue(try source(Self.followControlPath).contains("⟦ULTRA⟧"), "a tap that sends nothing logs itself")
    }

    /// The control: the switch labelled by the web's words, the cost line, then the standing sentence; the cost comes from the recent
    /// durations and the store's allowance.
    func test_theFollowControl_isTheSwitchThenTheCostThenTheStandingSentence() throws {
        let file = try squeezed(Self.followControlPath)
        let at = try XCTUnwrap(file.range(of: "structUltraFollowControl:View{"))
        let control = String(file[at.lowerBound...])
        let switchAt = try XCTUnwrap(control.range(of: "UltraFollowSwitch(feedUrl:feedUrl,label:UltraPageCopy.autoLabel,why:"))
        let costAt = try XCTUnwrap(control.range(of: "Text(UltraPageCopy.costUnknown)"))
        let standingAt = try XCTUnwrap(control.range(of: "UltraPageCopy.standing"))
        XCTAssertLessThan(switchAt.lowerBound, costAt.lowerBound)
        XCTAssertLessThan(costAt.lowerBound, standingAt.lowerBound)
        XCTAssertTrue(control.contains("UltraFollowGate.why(feed:store.feed(forFeedUrl:feedUrl)?.feed,inLibrary:"), "why is the gate's, over the store's feed read")
        XCTAssertFalse(control.contains("episodesLeft") || control.contains("recentDurations"), "no estimate of episodes left")
    }

    /// On iOS too, Open Ultra closes a hidden-Settings sheet (or swaps it) instead of leaving it on top.
    func test_theAllowanceSection_opensUltraThroughGoClosingModal_onIOS_andOnTheMacWithoutALifecycle() throws {
        let section = try squeezed(Self.allowanceSettingsPath)
        XCTAssertEqual(count(of: "navigationState.go(to:.ultra)", in: section), 1, "the plain go(to:) is only the Mac's lifecycle branch, which raises the main window")
        XCTAssertEqual(count(of: "navigationState.goClosingModal(to:.ultra)", in: section), 2, "the Mac fallback and iOS")
        let raw = try source(Self.allowanceSettingsPath)
        let elseBranch = try XCTUnwrap(raw.range(of: "#else"), "the iOS branch")
        let iOS = String(raw[elseBranch.upperBound...]).filter { !$0.isWhitespace }
        XCTAssertTrue(iOS.hasPrefix("navigationState.goClosingModal(to:.ultra)#endif"), "iOS: \(iOS.prefix(80))")
    }

    // MARK: - Times are approximate for this copy

    /// The arguments (code only, whitespace removed) of every `UltraRunSource(episode:` construction in `source`.
    private static func runSourceArguments(in source: String) -> [String] {
        let code = SourceScanning.masked(source)
        return SourceScanning.indices(of: "UltraRunSource(episode:", in: code).compactMap { at in
            let open = at + "UltraRunSource".count
            return SourceScanning.matching(code, open: open).map { String(code[(open + 1)..<$0]).filter { !$0.isWhitespace } }
        }
    }

    /// The constructions that build a run source from an episode without the measured length: the run block compares it with the
    /// loaded copy, so a source without it never says the times are approximate.
    private static func runSourcesWithoutMeasuredLength(in source: String) -> [String] {
        runSourceArguments(in: source).filter { $0 != "episode:episode,measuredDurationSec:measuredDurationSec" }
    }

    /// The moment and topic rows build their run source for the press, the queue menu and the share button. Each carries the length Ultra
    /// measured, which the results view takes from the result it holds and hands down through the lists to the rows.
    func test_momentsAndTopics_buildTheirRunSourceWithTheMeasuredLength() throws {
        let rows: [(path: String, view: String, row: String, minimum: Int)] = [
            (Self.topicsPath, "UltraTopicsView", "UltraTopicRow", 4),
            (Self.momentsPath, "UltraMomentsView", "UltraMomentRow", 6),
            (Self.keyPointsPath, "UltraKeyPointsView", "UltraKeyPointRow", 3),
        ]
        for row in rows {
            let raw = try source(row.path)
            let text = Self.squeeze(raw)
            XCTAssertFalse(text.contains("UltraRunSource(episode:episode)"), "\(row.path): a source built without the measured length")
            XCTAssertGreaterThanOrEqual(Self.runSourceArguments(in: raw).count, row.minimum,
                                        "\(row.path): the press, the queue menu and the share button each build one")
            XCTAssertEqual(Self.runSourcesWithoutMeasuredLength(in: raw), [], "\(row.path): every run source passes `measuredDurationSec:`")
            XCTAssertGreaterThanOrEqual(count(of: "varmeasuredDurationSec:Int?=nil", in: text), 2,
                                        "\(row.path): the list and the row each take the measured length, defaulting to none")
            XCTAssertTrue(text.contains("\(row.row)(episode:episode,") && text.contains("measuredDurationSec:measuredDurationSec"),
                          "\(row.view) hands the length to its rows")
        }
        let moments = try squeezed(Self.momentsPath)
        XCTAssertTrue(moments.contains("topic:UltraResultsLayout.wholeTopic(for:moment,in:topics),measuredDurationSec:measuredDurationSec)"),
                      "the moment row gets the length beside its topic")
        let topics = try squeezed(Self.topicsPath)
        XCTAssertTrue(topics.contains("UltraTopicRow(episode:episode,topic:topic,number:index+1,measuredDurationSec:measuredDurationSec)"),
                      "the topic row gets its number and the length")

        let results = try squeezed(Self.resultsPath)
        XCTAssertEqual(count(of: "measuredDurationSec:result.measuredDurationSec", in: results), 3,
                       "the results view hands the held result's length to the topics, the moments and the key points' cards")
        let topicsCall = try XCTUnwrap(Self.arguments(ofCall: "UltraTopicsView(", in: results))
        let momentsCall = try XCTUnwrap(Self.arguments(ofCall: "UltraMomentsView(", in: results))
        XCTAssertTrue(topicsCall.contains("measuredDurationSec:result.measuredDurationSec"), topicsCall)
        XCTAssertTrue(momentsCall.contains("measuredDurationSec:result.measuredDurationSec"), momentsCall)
        let keyPointsCall = try XCTUnwrap(Self.arguments(ofCall: "UltraKeyPointsView(", in: results))
        XCTAssertTrue(keyPointsCall.contains("measuredDurationSec:result.measuredDurationSec"), keyPointsCall)
        // The two caveats that show times take whether this copy differs; the summary's shows none.
        XCTAssertEqual(count(of: "UltraCaveatView(times:true,approximate:approximate)", in: results), 3, "the chapters, the topics and the moments")
        XCTAssertEqual(count(of: "UltraCaveatView(times:false)", in: results), 1, "the summary's caveat is unchanged")
        XCTAssertTrue(results.contains("varapproximate=false@ViewBuilderletnotes:()->Notes"),
                      "`approximate` is declared before the notes closure, so the trailing-closure call still compiles")
    }

    func test_theMeasuredLengthScan_flagsASourceWithoutIt() {
        func missing(_ source: String) -> Int { Self.runSourcesWithoutMeasuredLength(in: source).count }
        XCTAssertEqual(missing("let a = UltraRunSource(episode: episode)"), 1, "the control: the one-argument form is flagged")
        XCTAssertEqual(missing("let a = UltraRunSource(episode: episode, measuredDurationSec: nil)"), 1, "a literal nil is not the row's length")
        XCTAssertEqual(missing("let a = UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec)"), 0)
        XCTAssertEqual(missing("let a = UltraRunSource(\n episode: episode,\n measuredDurationSec: measuredDurationSec)"), 0, "across lines")
        XCTAssertEqual(missing("// UltraRunSource(episode: episode)\nlet s = \"UltraRunSource(episode: episode)\""), 0, "a comment and a string are not constructions")
        XCTAssertEqual(Self.runSourceArguments(in: "let a = UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec)").count, 1)
    }

    /// The full player's run block says the times are approximate under the joined time line, when the loaded copy's length differs from
    /// the one Ultra measured. Only the run block: the run's source holds the length, the player manager holds the loaded one, and the
    /// line consults no store (a `RunSurface` exists only while the run owns the player). The mini player's run block is unchanged.
    func test_thePlayer_showsTheApproximateLineOnlyInsideTheRunBlock() throws {
        let raw = try source(Self.playerPath)
        let text = Self.squeeze(raw)
        XCTAssertEqual(count(of: "caveatApproximate", in: text), 1, "the sentence is drawn in one place in the full player")
        let block = try XCTUnwrap(Self.body(of: "func runProgress(", in: raw), "the run block")
        XCTAssertTrue(block.contains("Text(UltraResultsCopy.caveatApproximate).font(.caption).foregroundStyle(.secondary)"), block)
        let timeline = try XCTUnwrap(block.range(of: "UltraRunTimeline("))
        let line = try XCTUnwrap(block.range(of: "Text(UltraResultsCopy.caveatApproximate)"))
        XCTAssertLessThan(timeline.lowerBound, line.lowerBound, "the line sits under the time line")
        let condition = try XCTUnwrap(block.range(of: "ifUltraTimelineShift.isShifted("), "and only when the copy is shifted")
        XCTAssertLessThan(condition.upperBound, line.lowerBound, "the condition is ahead of the line")
        let call = try XCTUnwrap(Self.arguments(ofCall: "UltraTimelineShift.isShifted(", in: block))
        XCTAssertEqual(call, "loadedDuration:playerManager.currentDuration,measuredDurationSec:surface.player.source?.measuredDurationSec,loadedMatches:true",
                       "the loaded copy's length, the run source's measured one, and a run that owns the player is this episode")
        XCTAssertFalse(block.contains("ultraStore") || block.contains("isEnabled"), "the run block consults no store and no flag")
        XCTAssertFalse(try squeezed(Self.barPath).contains("caveatApproximate"), "the mini player's run block has no room for it, and is unchanged")
    }

    /// The three chapter-sheet callers say whether the Ultra chapters' times are approximate, from the values they already hold: the
    /// player's loaded length and the coordinator's choice for the loaded item (which carries the length Ultra measured). They gain no
    /// store, no run and no flag.
    func test_thePlayers_passTheApproximateFlagFromTheCoordinatorsChoice() throws {
        let expected = "ultraCaveat:chapterCoordinator.source==.ultra?UltraCaveatView(times:true,approximate:UltraTimelineShift.isShifted("
            + "loadedDuration:playerManager.currentDuration,measuredDurationSec:chapterCoordinator.ultraChoice?.measuredDurationSec,"
            + "loadedMatches:true)):nil"
        for path in [Self.playerPath, Self.barPath, Self.homeCardPath] {
            let call = try XCTUnwrap(Self.arguments(ofCall: "ChapterListSheet(", in: try squeezed(path)), path)
            XCTAssertTrue(call.contains(expected), "\(path): \(call)")
        }
    }

    // MARK: - The auto chip

    /// The chip sits as the last row of the podcast page's header section, behind the flag and the library check (a browsed podcast
    /// gets no empty row), and a press opens the podcast's settings sheet.
    func test_podcastDetail_drawsTheAutoChipInItsHeader_andTheChipOpensTheSettings() throws {
        // From the header section itself: on iOS 27 tip 5's row can come first in the List.
        let header = try stretch(of: Self.podcastDetailPath, from: "Section{HStack(spacing:16)", upTo: "Section{Toggle(isOn:Bindable(settingsManager).hidePlayedEpisodes)")
        let call = "UltraAutoChip(feedUrl:podcast.url){showSettings=true}"
        XCTAssertEqual(count(of: "UltraAutoChip(", in: header), 1, "built once, in the header section")
        XCTAssertTrue(header.contains("ifultraStore?.isEnabled==true,ultraStore?.isInLibrary(feedUrl:podcast.url)==true{\(call)}"), header)
        XCTAssertEqual(count(of: "UltraAutoChip(", in: try squeezed(Self.podcastDetailPath)), 1, "and nowhere else on the page")
        let live = try XCTUnwrap(header.range(of: "ifpodcast.hasLiveItem{liveItemBanner}"), "the live badge is still the last row before it")
        let chip = try XCTUnwrap(header.range(of: call))
        XCTAssertLessThan(live.upperBound, chip.lowerBound, "the chip is the header's last row")
        XCTAssertTrue(try squeezed(Self.podcastDetailPath).contains("@Environment(\\.ultraStore)privatevarultraStore"), "read through the optional key")
    }

    /// A showcase podcast's page reads the podcast's states once the session's list names it, for an account without Ultra (an Ultra
    /// account's page already reads them through `UltraAutoChip`). The task is keyed on a Bool, so it runs again when the list lands.
    func test_podcastDetail_readsAShowcaseFeedsStates_inAKeyedTask_onlyWithoutUltra() throws {
        let raw = try source(Self.podcastDetailPath)
        let file = Self.squeeze(raw)
        XCTAssertEqual(count(of: ".task(id:showcaseStatesKey){awaitloadShowcaseStates()}", in: file), 1, "one keyed task, awaiting the reader")
        XCTAssertEqual(count(of: "loadShowcaseStates()", in: file), 2, "the task, and the reader's declaration; nothing else calls it")

        let key = try XCTUnwrap(Self.body(of: "var showcaseStatesKey: Bool", in: raw), "the page lost `showcaseStatesKey`")
        XCTAssertEqual(key, "ultraStore?.isEnabled!=true&&ultraStore?.mayShowResults==true&&ultraStore?.isShowcase(feedUrl:podcast.url)==true",
                       "the key is: no Ultra, a list is held, and this podcast is a showcase podcast")
        // The page body reads the key on every pass: the cheap gate comes before the check that parses the podcast's URL, so a Vault or
        // gPodder profile's page parses nothing. Planted negatives prove the order check can fail.
        XCTAssertTrue(Self.checksTheCheapGateFirst(key), "the key must read `mayShowResults` before it parses the URL")
        XCTAssertFalse(Self.checksTheCheapGateFirst(
            "ultraStore?.isEnabled!=true&&ultraStore?.isShowcase(feedUrl:podcast.url)==true&&ultraStore?.mayShowResults==true"),
                       "planted: the URL parse first is flagged")
        XCTAssertFalse(Self.checksTheCheapGateFirst("ultraStore?.isEnabled!=true&&ultraStore?.isShowcase(feedUrl:podcast.url)==true"),
                       "planted: no cheap gate at all is flagged")

        let load = try XCTUnwrap(Self.body(of: "func loadShowcaseStates() async", in: raw), "the page lost `loadShowcaseStates()`")
        let check = try XCTUnwrap(load.range(of: "showcaseStatesKey"), "the reader does not check the key")
        let read = try XCTUnwrap(load.range(of: "store.loadFeed(feedUrl:podcast.url,fresh:false)"), "the reader does not read the podcast's states")
        XCTAssertLessThan(check.lowerBound, read.lowerBound, "the key is checked before the read")
        XCTAssertEqual(count(of: "loadFeed(", in: load), 1, "one read, never fresh")
    }

    /// The library view's own unsubscribe Task sends no DELETE: under a YourPods profile the server's library rule ends the follow, and in
    /// Ultra-only mode `UltraUnfollowOutbox` ends it after the next sync (`UltraUnfollowScopeGuardTests`). Each of the three unsubscribe paths has the scheduler
    /// ask again once the library has changed, so the page and the pane stop offering a podcast that is gone.
    func test_library_refreshesUltraAfterEveryUnsubscribe() throws {
        let text = try squeezed(Self.libraryViewPath)
        XCTAssertEqual(count(of: "removeSubscription(", in: text), 3, "the three unsubscribe paths")
        var searchFrom = text.startIndex
        var seen = 0
        while let hit = text.range(of: "removeSubscription(", range: searchFrom..<text.endIndex) {
            let rest = text[hit.lowerBound...]
            let close = try XCTUnwrap(rest.firstIndex(of: "}"), "the Task closes")
            let task = String(rest[..<close])
            XCTAssertTrue(task.contains("ultraStore?.scheduler.kick()"), "removeSubscription is followed by a scheduler kick in the same Task: \(task)")
            XCTAssertFalse(task.contains("unfollow"), "an unsubscribe sends no DELETE")
            seen += 1
            searchFrom = hit.upperBound
        }
        XCTAssertEqual(seen, 3)
        // The scheduler drives every read, and its guard skips an ask while offline, rate limited or in the background.
        XCTAssertFalse(text.contains(".refresh()"), "the library never calls the store's refresh() directly; it asks the scheduler")
    }

    /// The chip draws nothing unless the store is enabled and the podcast is in the library; it reads the store through the optional
    /// key, loads the feed without asking fresh, and is a labelled button with a hint and a tooltip.
    func test_theChip_drawsNothingWithoutAnEnabledStoreAndALibraryPodcast() throws {
        let file = try squeezed(Self.autoChipPath)
        XCTAssertTrue(file.contains("@Environment(\\.ultraStore)privatevarultraStore"))
        XCTAssertTrue(file.contains("ifletstore=ultraStore,store.isEnabled,store.isInLibrary(feedUrl:feedUrl){"), "the only gate, one scan")
        XCTAssertEqual(count(of: "Button(action:onOpen)", in: file), 1)
        XCTAssertTrue(file.contains("letstate=UltraFollowMath.autoState(follow:store.follow(feedUrl:feedUrl))"))
        XCTAssertTrue(file.contains("Text(UltraPageCopy.chipLabel(state))"))
        XCTAssertTrue(file.contains(".accessibilityLabel(UltraPageCopy.chipLabel(state))"))
        XCTAssertTrue(file.contains(".accessibilityHint(UltraPageCopy.chipHint)"))
        XCTAssertTrue(file.contains(".macTooltip(UltraPageCopy.chipHint)"))
        XCTAssertTrue(file.contains("awaitstore.loadFeed(feedUrl:feedUrl,fresh:false)"))
        XCTAssertFalse(file.contains(".disabled("), "never disabled")
    }

    // MARK: - The Ultra page

    /// The page draws nothing unless the store is there and enabled, through the optional key, and its body starts afresh when the store
    /// is emptied for another account (`epoch`), so the rows drawn on this visit never carry over.
    func test_ultraPage_drawsNothingWithoutAnEnabledStore_andIsKeyedByTheEpoch() throws {
        let raw = try source(Self.pagePath)
        let file = Self.squeeze(raw)
        XCTAssertTrue(file.contains("@Environment(\\.ultraStore)privatevarultraStore"), "read through the optional key")
        let outer = try XCTUnwrap(Self.body(of: "struct UltraPageView: View", in: raw), "UltraPageView is gone")
        XCTAssertTrue(outer.contains("ifletstore=ultraStore,store.isEnabled{UltraPageBody().id(store.epoch)}"),
                      "the page is drawn only for an enabled store, and keyed by its epoch: \(outer)")
        XCTAssertFalse(outer.contains("else"), "and nothing is drawn otherwise")
        XCTAssertFalse(file.contains("NavigationStack"), "the presenters supply the stack (TabDestinationTests)")
        let inner = try XCTUnwrap(Self.body(of: "struct UltraPageBody: View", in: raw))
        XCTAssertTrue(inner.contains("@Stateprivatevardrawn"), "the rows drawn on this visit live in the keyed body")
        XCTAssertTrue(inner.contains("UltraPageSections.drawn(drawnFeeds,adding:store.follows)"))
        XCTAssertTrue(inner.contains(".onChange(of:store.follows,initial:true)"), "a follow that arrives is recorded as drawn")
    }

    /// The offline notice is the app's shared banner, whose environment the presenters already supply; the page itself names no
    /// `NetworkMonitor`, and no required `@Environment(T.self)` of any manager (a Mac sheet inherits nothing).
    func test_ultraPage_readsConnectivityFromTheStore_andDeclaresNoNetworkMonitor() throws {
        for path in [Self.pagePath, Self.limitsListPath] {
            let file = try squeezed(path)
            XCTAssertFalse(file.contains("NetworkMonitor"), "\(path) declares no network monitor")
            // The page also reads the keys it re-seeds into the episode sheet it presents, and the five managers as OPTIONALS
            // (`@Environment(T.self) … : T?` reads nil and never traps in a Mac sheet that was seeded nothing). No required object read.
            for read in file.components(separatedBy: "@Environment(").dropFirst() where !read.hasPrefix("\\.") {
                let declaration = "@Environment(" + read.prefix(70)
                XCTAssertNotNil(declaration.range(of: #"^@Environment\(\w+\.self\)privatevar\w+:\w+\?"#, options: .regularExpression),
                                "\(path) reads a required @Environment(T.self) object: \(declaration)")
            }
        }
        XCTAssertEqual(count(of: "OfflineBanner()", in: try squeezed(Self.pagePath)), 1)
    }

    func test_ultraPage_headingsCarryTheHeaderTrait() throws {
        let page = try squeezed(Self.pagePath)
        let headings = ["UltraPageCopy.name", "UltraPageCopy.allowanceHeading", "UltraPageCopy.firstTitle", "UltraPageCopy.workingHeading",
                        "UltraPageCopy.autoHeading", "UltraPageCopy.recentHeading", "UltraPageCopy.betaHeading"]
        for heading in headings {
            XCTAssertEqual(count(of: heading, in: page), 1, "\(heading) is drawn once")
        }
        XCTAssertEqual(count(of: "heading(", in: page) - count(of: "funcheading(", in: page), 6, "six section headings go through the helper")
        let helper = try XCTUnwrap(Self.body(of: "func heading(", in: try source(Self.pagePath)))
        XCTAssertTrue(helper.contains(".accessibilityAddTraits(.isHeader)"), "the helper adds the trait")
        XCTAssertTrue(page.contains("Text(UltraPageCopy.name)"))
        XCTAssertGreaterThanOrEqual(count(of: ".accessibilityAddTraits(.isHeader)", in: page), 2, "the title row and the helper")
        XCTAssertTrue(try squeezed(Self.limitsListPath).contains(".accessibilityAddTraits(.isHeader)"), "'Once processed' is a heading too")
    }

    /// Every read goes through the scheduler. A pull asks `refreshNow()`, which applies the scheduler's offline, rate-limit and
    /// background guards and returns when the read is done (the spinner is honest). Never the store's `refresh()`, and never `kick()`,
    /// which returns at once.
    func test_ultraPage_pullsThroughTheSchedulersAwaitableAsk_neverTheStoresRefresh() throws {
        let page = try squeezed(Self.pagePath)
        XCTAssertTrue(page.contains(".refreshable{awaitstore.scheduler.refreshNow()}"))
        XCTAssertFalse(page.contains(".refresh()"), "no direct refresh()")
        XCTAssertFalse(page.contains("kick()"), "kick() returns before any read, so the spinner would end at once")
    }

    /// The main window's toolbar already has a Refresh button, which syncs and ends in `scheduler.kick()`; a second one on the page would
    /// read the same to VoiceOver and do something else (spec line 1079 asked for one; the review ruled it out).
    func test_ultraPage_hasNoRefreshButtonOfItsOwn() throws {
        let page = try squeezed(Self.pagePath)
        XCTAssertFalse(page.contains(".toolbar"), "the window's Refresh is the one Refresh")
        XCTAssertFalse(page.contains("arrow.clockwise"))
    }

    /// The page reads the mini player's height off the bottom of its list (a past regression; `MiniPlayerScrollInsetGuardTests`).
    func test_ultraPage_reservesTheMiniPlayersHeight() throws {
        XCTAssertTrue(try squeezed(Self.pagePath).contains("}.miniPlayerScrollInset()"), "on the List")
    }

    /// The switch is told what the page already knows, so it does not scan the library itself for what it draws. Its tap re-reads
    /// the live library, and the decision logic stays the switch's own.
    func test_ultraPage_tellsEachSwitchWhetherItsPodcastIsListed_andTheSwitchKeepsItsLiveTapCheck() throws {
        XCTAssertTrue(try squeezed(Self.pagePath).contains("UltraFollowSwitch(feedUrl:feedUrl,label:"), "the call exists")
        XCTAssertTrue(try squeezed(Self.pagePath).contains("why:why,inLibrary:listed!=nil)"), "the page passes what the index says")
        let raw = try source(Self.followControlPath)
        let draw = try XCTUnwrap(Self.body(of: "private func content(", in: raw))
        XCTAssertTrue(draw.contains("letinLibrary=self.inLibrary??store.isInLibrary(feedUrl:feedUrl)"), "drawn state takes the told value, else the scan")
        let tap = try XCTUnwrap(Self.body(of: "private func change(", in: raw))
        XCTAssertFalse(tap.contains("self.inLibrary"), "the tap never trusts the told value")
        XCTAssertGreaterThanOrEqual(count(of: "store.isInLibrary(feedUrl:feedUrl)", in: tap), 2, "the tap re-reads the live library")
    }

    /// The library is read once per body, as an index, and every row looks itself up in it.
    func test_ultraPage_readsTheLibraryOncePerBody_notOncePerRow() throws {
        let page = try squeezed(Self.pagePath)
        XCTAssertEqual(count(of: "store.libraryIndex()", in: page), 1)
        XCTAssertFalse(page.contains("isInLibrary("), "no per-row scan of the library")
        XCTAssertFalse(page.contains("libraryTitle("), "no per-row scan of the library")
    }

    /// The switches are the follow control's, with no second decision here.
    func test_ultraPage_drawsTheFollowSwitch_forEachAutomaticRow() throws {
        let page = try squeezed(Self.pagePath)
        XCTAssertEqual(count(of: "UltraFollowSwitch(feedUrl:", in: page), 1)
        XCTAssertTrue(page.contains("ForEach(sections.autoFeeds,id:\\.self)"), "one per Automatic row")
        XCTAssertTrue(page.contains("UltraFollowGate.why("), "the why-text is the gate's")
        XCTAssertFalse(page.contains("setFollowing"), "the page never sends a follow itself")
    }

    func test_ultraPage_gatesTheAllowanceOnTheCreditsRead_andTheUsageOnThePeriod() throws {
        let page = try squeezed(Self.pagePath)
        XCTAssertTrue(page.contains("letcredits=store.credits"), "the allowance section needs the read credits")
        XCTAssertTrue(page.contains("Text(UltraPageCopy.note)"))
        XCTAssertFalse(page.contains("perEpisode"), "the note gives no figure")
        XCTAssertTrue(page.contains("periodStart:credits.periodStart"), "this period's usage is counted from the period the allowance reports")
    }

    // MARK: - A request row opens its episode

    func test_ultraPage_resolvesARequestThroughTheBoundedLookup_andChecksTheFeedKey() throws {
        let page = try squeezed(Self.pagePath)
        XCTAssertTrue(page.contains("episodeActionSync.resolveEpisode("), "the bounded lookup (MainActorLibraryTraversalGuardTests)")
        XCTAssertTrue(page.contains("resolvesToItsOwnFeed("), "a hit from another feed is dropped")
        XCTAssertFalse(page.contains("buildEpisodeIndex("), "no whole-library index")
        XCTAssertFalse(page.contains(".episodes"), "no subscriptions x episodes walk")
        XCTAssertTrue(page.contains("UltraPageSections.lookupGuid("), "the lookup asks for the trimmed guid")
    }

    func test_EDGE_aRowWhosePodcastLeftTheLibrary_isListedButNotAButton() throws {
        let row = try XCTUnwrap(Self.body(of: "private func requestRow(", in: try source(Self.pagePath)), "the row builder is gone")
        let branch = try XCTUnwrap(row.range(of: "ifinLibrary{"), "the row branches on the library")
        let firstButton = try XCTUnwrap(row.range(of: "Button"), "a library row is a Button")
        XCTAssertGreaterThan(firstButton.lowerBound, branch.lowerBound, "a Button is drawn only inside the isInLibrary branch")
        let rest = row[branch.upperBound...]
        let elseAt = try XCTUnwrap(rest.range(of: "}else{"), "and the other branch is plain text")
        let plain = rest[elseAt.upperBound...]
        XCTAssertFalse(plain.contains("Button"), "no Button on the not-in-library branch")
        XCTAssertFalse(plain.contains("queueControl("), "and no Add to Queue control")
    }

    func test_ultraPage_presentsTheEpisodeSheet_withTheAddToQueueAndInUpNextControls() throws {
        let page = try squeezed(Self.pagePath)
        XCTAssertTrue(page.contains(".sheet(item:$episodeSheet)"))
        XCTAssertTrue(page.contains("EpisodeDetailSheet(episode:item.episode)"))
        XCTAssertTrue(page.contains("UltraPageSections.addToUpNext(episode,player:playerManager)"), "Add to Up Next appends, and reports the queue's outcome")
        XCTAssertTrue(page.contains("UltraPageSections.isQueued("), "the row knows it is queued")
        XCTAssertTrue(page.contains("queuedEpisodeGuids"), "from the queue's own guid set")
        let raw = try source(Self.pagePath)
        XCTAssertTrue(raw.contains(".accessibilityLabel(\"Add to Queue\")"), "a labelled control, in the catalog's existing key")
        XCTAssertTrue(page.contains("Label(UltraPageCopy.inUpNext,"), "the queued state is a word, with the page's own drawn copy")
        XCTAssertFalse(raw.contains("queue.clip.queuedValue"), "not the clip menu's VoiceOver-only key, whose comment says it is heard, not read")
        XCTAssertTrue(page.contains("UltraPageCopy.cannotOpen") && page.contains("UltraPageCopy.addFailed"), "both failures are said inline")
        XCTAssertTrue(page.contains("Announcement("), "and announced")
    }

    /// Fix round 1: the row has the app's named VoiceOver action, only while the episode is not queued; each guard that fires logs; and a
    /// queue that did nothing says `addFailed`.
    func test_aLibraryRow_offersAddToQueueAsANamedAction_onlyWhileNotQueued_andEveryGuardLogs() throws {
        let raw = try source(Self.pagePath)
        let open = try XCTUnwrap(Self.body(of: "private func openButton(", in: raw), "the open button is its own builder")
        XCTAssertTrue(open.contains("ifqueued{button}else{button.accessibilityAction(named:"), "the action is hidden once queued: \(open)")
        XCTAssertTrue(raw.contains(".accessibilityAction(named: \"Add to Queue\") { addToQueue(request) }"), "the existing catalog key, the same add path")
        let add = try XCTUnwrap(Self.body(of: "private func addToQueue(", in: raw))
        XCTAssertTrue(add.contains("iftryawaitUltraPageSections.addToUpNext(episode,player:playerManager){return}"), "a queue that did nothing falls through to addFailed")
        XCTAssertTrue(add.contains("say(.addFailed,for:request)"))
        XCTAssertEqual(count(of: "a manager is not seeded in this window", in: raw), 2, "both manager guards log")
        XCTAssertFalse(raw.contains("draws its rows as plain text"), "an unseeded row is still a Button, and fails with its inline line")
    }

    // MARK: - The Ultra mark on rows

    private static let episodeRowPath = "YourPods/YourPods/Views/EpisodeRow.swift"
    private static let queueViewPath = "YourPods/YourPods/Views/QueueView.swift"
    private static let searchViewPath = "YourPods/YourPods/Views/PodcastSearchView.swift"
    /// Every file that builds an `EpisodeRow` (or the wrapper that does), read from a grep of the sources.
    private static let episodeRowParents = [
        "YourPods/YourPods/Views/LibraryEpisodeListView.swift", "YourPods/YourPods/Views/DownloadsView.swift",
        podcastDetailPath, "YourPods/YourPods/Views/AllRecentEpisodesView.swift", "YourPods/YourPods/Views/Home/EpisodePreviewSection.swift",
    ]

    /// The squeezed arguments of every construction of a type named `...EpisodeRow` or `QueueItemRow` in `source`: the row itself and the
    /// `DownloadObserving...EpisodeRow` wrappers around it. An identifier that starts lower-case (`playEpisodeRow(`) is a method, not a row.
    private static func rowConstructions(in source: String) -> [String] {
        let chars = SourceScanning.masked(source)
        var out: [String] = []
        for needle in ["EpisodeRow(", "QueueItemRow("] {
            for at in SourceScanning.indices(of: needle, in: chars) {
                var start = at
                while start > 0, SourceScanning.isIdentifier(chars[start - 1]) { start -= 1 }
                guard chars[start].isUppercase else { continue }
                let open = at + needle.count - 1
                guard let close = SourceScanning.matching(chars, open: open) else { continue }
                out.append(String(chars[(open + 1)..<close]).filter { !$0.isWhitespace })
            }
        }
        return out
    }

    /// The text of a `struct name` by balanced braces, code only.
    private static func structBody(_ declaration: String, in source: String) -> String? {
        let chars = SourceScanning.masked(source)
        guard let at = SourceScanning.indices(of: declaration, in: chars).first else { return nil }
        guard let open = chars[at...].firstIndex(of: "{"), let close = SourceScanning.matching(chars, open: open) else { return nil }
        return String(chars[open...close])
    }

    func test_rows_readNoStore_andEveryParentPassesTheMark() throws {
        XCTAssertFalse(try squeezed(Self.episodeRowPath).contains("ultraStore"), "EpisodeRow is told its mark and never asks a store")
        let queue = try source(Self.queueViewPath)
        let itemRow = try XCTUnwrap(Self.structBody("struct QueueItemRow: View", in: queue), "QueueItemRow moved")
        XCTAssertFalse(itemRow.contains("ultraStore"), "QueueItemRow is told its mark and never asks a store")

        for path in Self.episodeRowParents {
            let calls = Self.rowConstructions(in: try source(path))
            XCTAssertFalse(calls.isEmpty, "\(path) builds no row any more: the parent list is stale")
            for call in calls {
                XCTAssertTrue(call.contains("ultraMark:"), "\(path): a row built without the mark: \(call.prefix(80))")
            }
        }

        // Up Next marks its rows; the Now Playing row already shows the playing state and gets none.
        let queueCalls = Self.rowConstructions(in: queue)
        XCTAssertEqual(queueCalls.count, 2, "QueueView builds two QueueItemRows")
        let nowPlaying = queueCalls.filter { $0.contains("isNowPlaying:true") }
        let upNext = queueCalls.filter { !$0.contains("isNowPlaying:true") }
        XCTAssertEqual(nowPlaying.count, 1)
        XCTAssertEqual(upNext.count, 1)
        XCTAssertFalse(nowPlaying.joined().contains("ultraMark"), "the Now Playing row gets no mark")
        XCTAssertTrue(upNext.joined().contains("ultraMark:"), "the Up Next row passes its mark")

        // A new parent must be listed here, or it would ship rows with no mark.
        let known = Set(Self.episodeRowParents + [Self.queueViewPath])
        for file in try SourceScanning.swiftSources(under: ["YourPods/YourPods"]) where !known.contains(file.path) {
            XCTAssertTrue(Self.rowConstructions(in: file.text).isEmpty, "\(file.path) builds a row: add it to the parents, with its mark")
        }
        XCTAssertFalse(try squeezed(Self.searchViewPath).contains("ultraMark"), "a search result is not in the library: no mark")
    }

    /// The mark is computed where the list is built, and only through the store's flag-first call, so a listener without Ultra pays
    /// one flag test per row. A parent's call names no subject type the store has not been asked about first.
    func test_everyParent_asksTheStoreForTheMark_throughTheFlagFirstCall() throws {
        for path in Self.episodeRowParents {
            let raw = try source(path)
            let code = try squeezed(path)
            XCTAssertTrue(raw.contains("@Environment(\\.ultraStore) private var ultraStore"), "\(path) reads the store by the optional key")
            XCTAssertTrue(code.contains("ultraStore?.mark(for:UltraSubject(episode:"), "\(path) asks \u{2018}mark(for:)\u{2019} with a subject built inside the call")
            XCTAssertFalse(code.contains("ultraStore?.isEnabled==true?ultraStore?.mark"), "\(path): the store tests its own flag")
        }
        let queue = try source(Self.queueViewPath)
        let upNext = try XCTUnwrap(Self.structBody("private struct UpNextQueueRow: View", in: queue), "UpNextQueueRow moved")
        let list = try XCTUnwrap(Self.structBody("struct QueueView: View", in: queue), "QueueView moved")
        let nowPlaying = try XCTUnwrap(Self.structBody("private struct NowPlayingQueueRow: View", in: queue), "NowPlayingQueueRow moved")
        let clip = try XCTUnwrap(Self.structBody("private struct UpNextClipRow: View", in: queue), "UpNextClipRow moved")
        XCTAssertTrue(list.filter { !$0.isWhitespace }.contains("ultraMark:ultraStore?.mark(for:UltraSubject(queueItem:item))"),
                      "the list body asks for each Up Next row's mark")
        XCTAssertFalse(upNext.contains("mark(for") || upNext.contains("ultraStore"),
                       "UpNextQueueRow reads activeDownloads: it is handed its mark, never computes it")
        XCTAssertTrue(upNext.filter { !$0.isWhitespace }.contains("letultraMark:UltraMarkState?"), "and takes it as a let")
        XCTAssertFalse(nowPlaying.contains("mark(for"), "the Now Playing row reads position every tick: it gets no mark")
        XCTAssertFalse(clip.contains("mark(for"), "a clip row is not an episode: no mark")
    }

    /// A body that reads `activeDownloads` re-runs on every download-progress tick, several times a second: it must never work out a
    /// mark. The mark is a `let` handed in by a list body that reads no download state.
    func test_noBodyThatReadsActiveDownloads_asksForAMark() throws {
        let rowStructs: Set<String> = ["UpNextQueueRow", "NowPlayingQueueRow", "QueueItemRow"]
        var scanned = 0
        for path in Self.episodeRowParents + [Self.queueViewPath] {
            let text = SourceScanning.masked(try source(path))
            for at in SourceScanning.indices(of: "struct ", in: text) {
                if at > 0, SourceScanning.isIdentifier(text[at - 1]) { continue }   // "construct "
                var end = at + "struct ".count
                while end < text.count, SourceScanning.isIdentifier(text[end]) { end += 1 }
                let name = String(text[(at + "struct ".count)..<end])
                guard name.hasPrefix("DownloadObserving") || rowStructs.contains(name),
                      let open = text[at...].firstIndex(of: "{"), let close = SourceScanning.matching(text, open: open) else { continue }
                let body = String(text[open...close])
                if body.contains("activeDownloads") { scanned += 1 }
                XCTAssertFalse(body.contains("mark(for"), "\(path): \(name) computes a mark")
            }
        }
        XCTAssertGreaterThanOrEqual(scanned, 5, "the scan found only \(scanned) row structs that read activeDownloads: it has stopped matching")
    }

    private static func badgeCandidates(in text: String) -> [String] {
        let chars = Array(text)
        return SourceScanning.indices(of: "badgeLine(", in: chars).compactMap { at -> String? in
            let open = at + "badgeLine(".count - 1
            return SourceScanning.matching(chars, open: open).map { String(chars[at...$0]) }
        }
    }

    /// The mark is the first thing a narrow row gives up, before the date shortens or the Queued pill goes. A row with no mark builds
    /// exactly the four original candidates.
    func test_episodeRowsBadgeLadder_dropsTheMarkBeforeWrapping() throws {
        let raw = try source(Self.episodeRowPath)
        let ladder = try XCTUnwrap(Self.body(of: "private var metadataBadges", in: raw), "metadataBadges was renamed")
        let parts = ladder.components(separatedBy: "}else{")
        XCTAssertEqual(parts.count, 2, "one branch with a mark, one without: \(ladder.prefix(120))")
        guard parts.count == 2 else { return }
        XCTAssertTrue(parts[0].hasPrefix("ifultraMark!=nil{"), "the long ladder is built only for a row that has a mark")

        let withMark = Self.badgeCandidates(in: parts[0])
        var carrying = 0
        for (index, candidate) in withMark.enumerated() where candidate.contains("showsUltraMark:true") {
            carrying += 1
            let twin = candidate.replacingOccurrences(of: "showsUltraMark:true", with: "showsUltraMark:false")
            XCTAssertTrue(index + 1 < withMark.count && withMark[index + 1] == twin,
                          "the candidate \(candidate) is not followed by itself without the mark")
        }
        XCTAssertEqual(carrying, 4, "every width step first tries to draw the mark")
        XCTAssertEqual(withMark.count, 8)
        XCTAssertEqual(withMark.last?.contains("showsUltraMark:false"), true, "the last candidate, which renders when nothing fits, has no mark")

        let without = Self.badgeCandidates(in: parts[1])
        XCTAssertEqual(without.count, 4, "no mark: the four original candidates")
        XCTAssertTrue(without.allSatisfy { $0.contains("showsUltraMark:false") }, "and none of them draws a mark")
        XCTAssertEqual(without, stride(from: 1, to: withMark.count, by: 2).map { withMark[$0] },
                       "the original steps are the mark-less twins of the long ladder, in order")
        XCTAssertTrue(ladder.contains(".lineLimit(1)"))
    }

    func test_theQueueRow_fitsItsMetadataLine_orDropsTheMark_andDrawsTheOldLineWithoutOne() throws {
        let queue = try source(Self.queueViewPath)
        let itemRow = try XCTUnwrap(Self.structBody("struct QueueItemRow: View", in: queue))
        let code = itemRow.filter { !$0.isWhitespace }
        XCTAssertTrue(code.contains("ifultraMark!=nil{ViewThatFits(in:.horizontal){metadataLine(showsMark:true)metadataLine(showsMark:false)}.lineLimit(1)}else{metadataLine(showsMark:false)}"),
                      "a mark: two candidates, the second without it, held to one line; no mark: the one original line")
    }

    func test_theMark_isTextOnly_withAnUntranslatedProductName_andNoStore() throws {
        let code = try squeezed(Self.markPath)
        XCTAssertFalse(code.contains("ultraStore"))
        XCTAssertTrue(code.contains(".fixedSize()"), "a pill renders whole or not at all")
        XCTAssertTrue(code.contains("UltraReasonCopy.stageWord(for:"), "the working mark is the stage word")
        XCTAssertTrue(try words(Self.markPath).contains("ultra.mark.working"), "the working pill names Ultra beside the stage word")
        XCTAssertFalse(code.contains("Image("), "text only: no glyph to be missed")
    }

    // MARK: - Notices on screen, the New markers and the sheet's registration

    /// The banner is drawn once, at the root, above everything the tabs draw; the tab bar names new results with a word, only for the
    /// Ultra tab, and only while the store says a ready result is unopened (`hasNew` is false whenever Ultra is off).
    func test_contentView_drawsTheNoticeBannerAtTheRoot_andBadgesTheUltraTabWithAWord() throws {
        let content = try squeezed(Self.contentViewPath)
        XCTAssertEqual(count(of: "UltraNoticeBanner()", in: content), 1, "one banner, at the root")
        XCTAssertEqual(count(of: ".overlay(alignment:.top){UltraNoticeBanner()}", in: content), 1, "in a root overlay at the top")
        XCTAssertEqual(count(of: ".badge(", in: content), 1, "one badge")
        XCTAssertTrue(content.contains(".badge(destination==.ultra&&ultraStore?.hasNew==true?Text(UltraPageCopy.newMark):nil)"),
                      "the word, only on the Ultra tab, only while hasNew")
        let raw = try source(Self.contentViewPath)
        let loop = try XCTUnwrap(Self.body(of: "ForEach(visibleTabs)", in: raw), "the tab loop")
        XCTAssertTrue(loop.contains(".badge("), "the badge is in the tab loop, on each tab's content")
        XCTAssertFalse(content.contains("ultraStore?.requests"), "the tab bar never observes the 200-row list; hasNew is the stored flag")
    }

    // MARK: - The Mac menu

    private static let nowPlayingBarPath = "YourPods/YourPods/Views/Components/NowPlayingBar.swift"
    private static let playerViewPath = "YourPods/YourPods/Views/PlayerView.swift"

    func test_contentView_publishesTheMenuFlagFromTheStore() throws {
        let content = try squeezed(Self.contentViewPath)
        XCTAssertEqual(count(of: ".focusedSceneValue(\\.ultraMenuEnabled,ultraStore?.isEnabled==true)", in: content), 1,
                       "the menu's flag is the store's flag, read through the optional key, published once from the root")
    }

    func test_theCard_publishesItsPressAsTheMenuCommand_onlyWhenItWouldAct() throws {
        let raw = try source(Self.unlockCardPath)
        let code = Self.squeeze(raw)
        XCTAssertEqual(count(of: ".focusedSceneValue(\\.ultraUnlockCommand,", in: code), 1)
        let body = try XCTUnwrap(Self.body(of: "var body: some View", in: raw), "the card lost its body")
        XCTAssertTrue(body.contains(".focusedSceneValue(\\.ultraUnlockCommand,menuCommand(state,store:store,episode:episode))"),
                      "published beside the card the listener sees, from the state the card resolved")
        let command = try XCTUnwrap(Self.body(of: "func menuCommand(", in: raw), "the card lost `menuCommand`")
        XCTAssertTrue(command.contains("UltraUnlockAction.decide("), "the command exists exactly when a click would act")
        XCTAssertTrue(command.contains("instant:settings.ultraInstantUnlock"), "with the same confirmation setting as a click")
        XCTAssertTrue(command.contains("retryFigures:retry)!=.noneelse{returnnil}"), "no action, no command: the guard is exactly `!= .none`")
        XCTAssertTrue(command.contains("UltraMenuCommand{"), "the value is the typed command")
        XCTAssertTrue(command.contains("press(state,store:store,episode:episode)"),
                      "it runs the card's own press, so the dialog and ultraInstantUnlock apply as for a click")
        XCTAssertTrue(command.contains("returnnil"), "nil otherwise")
        // An episode sheet is its own window on the Mac and inherits no focused scene values from the root, so the card that
        // publishes the command also publishes the gate. It can say `true`: the branch below draws only for an enabled store.
        XCTAssertTrue(body.contains("ifletstore=ultraStore,store.isEnabled,store.isConnected{"), "the card draws only for an enabled store")
        XCTAssertEqual(count(of: ".focusedSceneValue(\\.ultraMenuEnabled,true)", in: body), 1,
                       "the sheet window republishes the menu's gate beside the unlock command")
        // `true` is only honest inside the gate: a wrapper outside the `if` would publish it for a store that is off.
        let gate = "ifletstore=ultraStore,store.isEnabled,store.isConnected{"
        XCTAssertEqual(count(of: ".focusedSceneValue(\\.ultraMenuEnabled,true)", in: try XCTUnwrap(Self.braceBlock(after: gate, in: body), "the gate's braces")), 1,
                       "the menu gate is published inside the `isEnabled` branch, not by a wrapper around it")
    }

    /// The text between the braces that open right after `gate` in `body` (already squeezed), balanced; nil when `gate` is absent.
    private static func braceBlock(after gate: String, in body: String) -> String? {
        guard let start = body.range(of: gate) else { return nil }
        var depth = 1
        var inside = ""
        for character in body[start.upperBound...] {
            if character == "{" { depth += 1 } else if character == "}" {
                depth -= 1
                if depth == 0 { return inside }
            }
            inside.append(character)
        }
        return nil
    }

    /// The gate's block reader can fail: a call placed by a wrapper after the `if`'s closing brace is not inside it.
    func test_braceBlock_readsOnlyTheGatesOwnBraces() {
        let gate = "ifletstore=ultraStore{"
        XCTAssertEqual(Self.braceBlock(after: gate, in: "ifletstore=ultraStore{card{a}.m(true)}"), "card{a}.m(true)")
        XCTAssertEqual(Self.braceBlock(after: gate, in: "Group{ifletstore=ultraStore{card}}.m(true)"), "card", "the wrapper's call is outside")
        XCTAssertFalse(Self.braceBlock(after: gate, in: "Group{ifletstore=ultraStore{card}}.m(true)")?.contains(".m(true)") == true)
        XCTAssertNil(Self.braceBlock(after: gate, in: "card.m(true)"), "no gate, no block")
    }

    func test_thePlayers_publishStopOnlyWhileARunOwnsThem() throws {
        for path in [Self.nowPlayingBarPath, Self.playerViewPath] {
            let raw = try source(path)
            let code = Self.squeeze(raw)
            XCTAssertEqual(count(of: ".focusedSceneValue(\\.ultraStopCommand,ultraStopCommand)", in: code), 1, "\(path) publishes Stop once")
            let command = try XCTUnwrap(Self.body(of: "var ultraStopCommand:", in: raw), "\(path) lost `ultraStopCommand`")
            XCTAssertTrue(command.contains("guardletultraRun,runOwnsPlayer,letrun=ultraRun.runelse{returnnil}"),
                          "\(path): nil unless a run owns the player")
            XCTAssertTrue(command.contains("UltraStopCommand(kind:run.kind){ultraRun.stop()}"), "\(path): the command names the run's kind and stops it")
        }
        // The full player is a sheet window on the Mac and inherits nothing from the root: it republishes the gate with Stop.
        let player = try squeezed(Self.playerViewPath)
        XCTAssertEqual(count(of: ".focusedSceneValue(\\.ultraMenuEnabled,ultraStore?.isEnabled==true)", in: player), 1,
                       "PlayerView republishes the menu's gate from the store, beside Stop")
        XCTAssertTrue(player.contains(".focusedSceneValue(\\.ultraMenuEnabled,ultraStore?.isEnabled==true).focusedSceneValue(\\.ultraStopCommand,ultraStopCommand)"),
                      "the two publishes sit together")
    }

    /// The banner: drawn only for an enabled store with a notice at the head of its queue; the text is one element and Open and
    /// Dismiss are their own (VoiceOver and Full Keyboard Access reach each); it announces once per head; Open goes through the
    /// navigation state's `go(to:)`, after handing the request to the page.
    func test_theBanner_postsAnAnnouncement_hasDismiss_andOpensThroughTheNavigationState() throws {
        let raw = try source(Self.bannerPath)
        let code = Self.squeeze(raw)
        XCTAssertTrue(code.contains("@Environment(\\.ultraStore)privatevarultraStore"), "read through the optional key")
        XCTAssertFalse(code.contains("@Environment(UltraStore.self)"))
        let body = try XCTUnwrap(Self.body(of: "var body: some View", in: raw), "the banner has a body")
        XCTAssertTrue(body.hasPrefix("ifletstore=ultraStore,store.isEnabled,lethead=store.notices.first{"),
                      "the dark gate: nothing is drawn unless the store is there, enabled, and has a head notice: \(body)")
        XCTAssertFalse(body.contains("else"), "and nothing is drawn otherwise")
        XCTAssertTrue(raw.contains(".task(id: \"\\(head.id)|\\(covered)\") {"), "one task per head and per covered state")
        XCTAssertTrue(code.contains("awaitstore.expireNotice(head)"), "the lifetime is the store's (an injected sleeper), not a timer here")
        XCTAssertTrue(code.contains("AccessibilityNotification.Announcement(") && code.contains(".post()"), "the notice is announced")
        XCTAssertTrue(code.contains("UltraPageCopy.noticeText("), "the sentence is the copy's")
        XCTAssertTrue(code.contains(".accessibilityElement(children:.combine)"), "the text reads as one element")
        XCTAssertTrue(code.contains(".accessibilityElement(children:.contain)"), "the container keeps its buttons as elements of their own")
        XCTAssertFalse(code.contains(".accessibilityElement(children:.ignore)"), "never .ignore: Open and Dismiss would vanish for VoiceOver and Full Keyboard Access")
        XCTAssertGreaterThanOrEqual(count(of: "Button", in: code), 2, "Open and Dismiss are both Buttons")
        XCTAssertTrue(raw.contains("Image(systemName: \"xmark\")"), "Dismiss is the xmark")
        XCTAssertTrue(raw.contains(".accessibilityLabel(\"Dismiss\")") && raw.contains(".macTooltip(\"Dismiss\")"), "labelled and with a Mac tooltip, in the existing key")
        XCTAssertTrue(code.contains("store.dismissNotice()"))
        XCTAssertTrue(code.contains("UltraPageCopy.noticeOpen"), "Open's word")
        XCTAssertTrue(code.contains("ifhead.opensThePage{"), "Open is drawn by the notice's own rule (UltraNotice.opensThePage)")
        XCTAssertFalse(code.contains("funcopens("), "the banner keeps no second copy of the rule")
        XCTAssertTrue(code.contains("ifletid=notice.requestIDToOpen{store.requestOpen(id:id)}"),
                      "Open hands over the request a ready or failed notice names")
        // Open: the request first, then the navigation, then the notice goes.
        let request = try XCTUnwrap(code.range(of: "store.requestOpen(id:"))
        let go = try XCTUnwrap(code.range(of: "navigationState.go(to:.ultra)"), "Open goes to Ultra through the navigation state, so a hidden tab is presented")
        let dismiss = try XCTUnwrap(code.range(of: "store.dismissNotice()", range: go.upperBound..<code.endIndex))
        XCTAssertLessThan(request.lowerBound, go.lowerBound)
        XCTAssertLessThan(go.lowerBound, dismiss.lowerBound)
        XCTAssertFalse(code.contains("goClosingModal"), "the banner is not in a hidden-destination sheet")
        // A Mac sheet window inherits no environment: the one manager is an optional read.
        for read in code.components(separatedBy: "@Environment(").dropFirst() where !read.hasPrefix("\\.") {
            XCTAssertNotNil(("@Environment(" + read.prefix(70)).range(of: #"^@Environment\(\w+\.self\)privatevar\w+:\w+\?"#, options: .regularExpression),
                            "a required @Environment(T.self) object: \(read.prefix(70))")
        }
        for forbidden in ["withAnimation", ".animation(", "Task.sleep", "Timer.", ".help(", "print("] {
            XCTAssertFalse(code.contains(forbidden), "the banner must not contain `\(forbidden)`: it has no animation")
        }
    }

    /// The 8-second lifetime runs only while the root is uncovered. The banner is an overlay of the root view,
    /// so a presented sheet (an episode sheet, or the hidden-destination modal) sits above it; a clock that ran there would expire a
    /// notice nobody saw, and nothing queues it again. Share and deep-link sheets are not counted.
    func test_theBanner_startsItsClockOnlyWhileTheRootIsUncovered() throws {
        let raw = try source(Self.bannerPath)
        let code = Self.squeeze(raw)
        XCTAssertTrue(code.contains("letcovered=store.hasOpenSheet||navigationState?.modalDestination!=nil||navigationState?.isFullPlayerPresented==true"),
                      "covered is an open Ultra sheet, a modal destination, or the full player opened from the mini player")
        XCTAssertTrue(raw.contains(".task(id: \"\\(head.id)|\\(covered)\")"), "the task restarts when the root is covered or uncovered")
        let guardAt = try XCTUnwrap(code.range(of: "guard!coveredelse{"), "the clock is skipped while covered")
        let expire = try XCTUnwrap(code.range(of: "awaitstore.expireNotice(head)"))
        XCTAssertLessThan(guardAt.lowerBound, expire.lowerBound, "the covered check comes before the clock")
        XCTAssertTrue(String(code[guardAt.upperBound...].prefix(80)).contains("return}"), "and returns")
        let announce = try XCTUnwrap(code.range(of: "Announcement("))
        XCTAssertLessThan(announce.lowerBound, guardAt.lowerBound, "the announcement is not held back by the cover (VoiceOver still hears it)")
        XCTAssertEqual(count(of: "navigationState?.modalDestination", in: code), 1)
        XCTAssertTrue(code.contains(".accessibilityHint(UltraPageCopy.noticeOpenHint)"), "Open says where it goes")
    }

    /// The mini player's artwork (or title) presents `PlayerView` from `NowPlayingBar`'s own `showFullPlayer`, which sets
    /// neither `modalDestination` nor a store token, so the banner's clock ran unseen behind it. The flag is published by the presented
    /// player itself, in both presentation closures (the iOS `.fullScreenCover` and the Mac `.sheet`): `onAppear` sets it, `onDisappear`
    /// clears it. Not at the bar level: a bar whose destination is deselected (Mac Command-1 to -9, the Go menu, Siri, a synced layout
    /// change) disappears while the player stays up, and must not clear it. Not in `PlayerView.swift`, which the Player tab hosts too.
    func test_theMiniPlayerBar_publishesItsFullPlayerPresentation_fromBothPresentationClosures() throws {
        let bar = try squeezed(Self.nowPlayingBarPath)
        let appear = ".onAppear{navigationState.isFullPlayerPresented=true}"
        let disappear = ".onDisappear{navigationState.isFullPlayerPresented=false}"
        XCTAssertEqual(count(of: appear, in: bar), 2, "one onAppear per presentation closure")
        XCTAssertEqual(count(of: disappear, in: bar), 2, "one onDisappear per presentation closure")
        XCTAssertEqual(count(of: "isFullPlayerPresented=", in: bar), 4, "the bar writes the flag in these four places only")
        for gate in [".fullScreenCover(isPresented:$showFullPlayer){", ".sheet(isPresented:$showFullPlayer){"] {
            let block = try XCTUnwrap(Self.braceBlock(after: gate, in: bar), "\(gate) is missing")
            XCTAssertTrue(block.hasPrefix("PlayerView()"), "\(gate) presents the player")
            XCTAssertEqual(count(of: appear, in: block), 1, "\(gate) sets the flag when the player appears")
            XCTAssertEqual(count(of: disappear, in: block), 1, "\(gate) clears it when the player goes")
        }
        XCTAssertFalse(bar.contains(".onChange(of:showFullPlayer)"), "no bar-level writer follows showFullPlayer")
        XCTAssertFalse(bar.contains("ultraStore?.isFullPlayerPresented"), "the flag is the navigation state's, never the store's")
        let player = try squeezed(Self.playerPath)
        XCTAssertFalse(player.contains("isFullPlayerPresented"), "PlayerView stays out of it: the Player tab hosts it too")
        let nav = try squeezed("YourPods/YourPods/State/NavigationState.swift")
        XCTAssertTrue(nav.contains("varisFullPlayerPresented=false"), "a plain stored flag with no store dependency")
    }

    /// The Settings row and the page's rows say "New" in a word. The row is one VoiceOver element ("Open Ultra, New").
    func test_theSettingsOpenRow_andThePageRows_sayNew() throws {
        let settings = try squeezed(Self.allowanceSettingsPath)
        XCTAssertTrue(settings.contains("ultraStore?.hasNew==true"), "the row names new results while the store says there are some")
        XCTAssertTrue(settings.contains("UltraPageCopy.newMark"), "in a word")
        XCTAssertTrue(settings.contains(".accessibilityElement(children:.combine)"), "the title and the word read as one element")
        let page = try squeezed(Self.pagePath)
        XCTAssertTrue(page.contains("store.isNew(request)"), "a row asks the store")
        XCTAssertGreaterThanOrEqual(count(of: "UltraPageCopy.newMark", in: page), 1)
        // The mark is a capsule of text: no colour alone, no glyph.
        XCTAssertTrue(page.contains("Capsule()"))
        let row = try XCTUnwrap(Self.body(of: "private func requestRow(", in: try source(Self.pagePath)))
        XCTAssertTrue(row.contains("isNew"), "the row takes whether it is new")
    }

    /// The page's open task is keyed on the store's growing counter and on whether the list has landed, never on the id it clears,
    /// and it takes the id before anything awaits.
    func test_thePage_takesTheRequestToOpenOnce_evenWhenTheListLandsAfterThePageOpens() throws {
        let raw = try source(Self.pagePath)
        let code = Self.squeeze(raw)
        XCTAssertTrue(raw.contains(".task(id: \"\\(store.openToken)|\\(store.requestsLoaded)\") {"),
                      "the task id carries both the counter and the loaded flag; the flag lets a page opened before the list lands act when it does")
        XCTAssertNil(raw.range(of: #"\.task\(id:[^\n]*requestToOpen"#, options: .regularExpression),
                     "a task that edits its own id is cancelled and restarted: the id is never the value the task clears")
        let guardAt = try XCTUnwrap(code.range(of: "{guardstore.requestsLoaded,letid=store.takeRequestToOpen()else{return}"),
                                    "the task's first statement waits for the list, then takes the id: nothing awaits before it")
        XCTAssertTrue(String(code[..<guardAt.lowerBound].suffix(60)).contains(".task(id:"), "and it is the open task's first statement")
        let task = String(code[guardAt.lowerBound...].prefix(600))
        XCTAssertTrue(task.contains("open(request)"), "the matching request opens through the row's own open")
        let call = try XCTUnwrap(task.range(of: "open(request)"))
        let lookup = String(task[..<call.lowerBound])
        XCTAssertFalse(lookup.contains(".state"), "the handed-over id is looked up whatever its state: a failure's Open reaches its card as a ready one does")
        XCTAssertEqual(count(of: "store.takeRequestToOpen()", in: code), 1, "taken in one place")
        let open = try XCTUnwrap(Self.body(of: "private func open(_ request: UltraRequest)", in: raw))
        XCTAssertFalse(open.contains("await"), "open(_:) finishes before its first suspension")
        XCTAssertGreaterThanOrEqual(count(of: "Self.log.", in: String(task)), 1, "an id no longer listed is dropped and logged")
    }

    /// The episode sheet registers itself with the store's open-sheet set: a token per sheet instance, the open branch behind the
    /// flag, the close branch not (a sheet whose store went off must still remove its token).
    func test_theSheet_registersAndUnregisters_withItsOwnToken() throws {
        let raw = try source(Self.sheetPath)
        let code = Self.squeeze(raw)
        let register = try XCTUnwrap(Self.body(of: "func registerUltraSheet(open:", in: raw), "the sheet lost registerUltraSheet")
        XCTAssertTrue(register.hasPrefix("guardopenelse{ultraStore?.sheetClosed(token:sheetToken)return}"),
                      "the close branch comes first and is not gated on the flag or the subject: \(register)")
        XCTAssertTrue(register.contains("store.isEnabled"))
        XCTAssertTrue(register.contains("store.sheetOpened(subject,token:sheetToken)") && register.contains("store.markOpened(subject)"))
        XCTAssertTrue(code.contains("@Stateprivatevarsheet"), "a token per sheet instance")
        XCTAssertTrue(code.contains("privatevarsheetToken=UUID()") || code.contains("privatevarsheetToken:UUID=UUID()"))
        XCTAssertTrue(code.contains("registerUltraSheet(open:true,for:subject)") && code.contains("registerUltraSheet(open:false,for:subject)"),
                      "called from the appearance and the disappearance")
        let appear = try XCTUnwrap(code.range(of: ".onAppear{isVisible=true"))
        let register1 = try XCTUnwrap(code.range(of: "registerUltraSheet(open:true,for:subject)"))
        XCTAssertLessThan(appear.lowerBound, register1.lowerBound)
        let load = try XCTUnwrap(Self.body(of: "func loadUltraResults(for", in: raw))
        // The load's own guard is the read rule; the registration it calls keeps its `isEnabled` gate (asserted above).
        let gate = try XCTUnwrap(load.range(of: "store.showsResults(for:subject)"))
        XCTAssertFalse(load.contains("markOpened("), "the load registers (which marks); it never marks on its own")
        let loadRegister = try XCTUnwrap(load.range(of: "ifisVisible&&!Task.isCancelled{registerUltraSheet(open:true,for:subject)}"),
                                      "a sheet already open when Ultra turns on registers, so its episode is not announced")
        XCTAssertLessThan(gate.lowerBound, loadRegister.lowerBound, "after the load's guard")
        XCTAssertFalse(load[..<loadRegister.lowerBound].contains("await"), "before the first await, in the task's synchronous prefix")
    }

    // MARK: - The ULTRA badge on the account header

    /// Both headers (the Settings form's section header and the phone home's summary) resolve with the store's flag, and draw their
    /// title through the one `AccountHeaderTitle`, which draws the badge only when the resolved header says so. A header that passed a
    /// constant would never show the badge; one that drew `UltraBadge` itself would show it without the account having Ultra.
    func test_bothAccountHeaders_passTheFlag_andDrawTheTitleThroughTheBadgeHelper() throws {
        for path in [Self.settingsViewPath, Self.settingsHomePath] {
            let text = try squeezed(path)
            XCTAssertEqual(count(of: "SettingsAccountHeader.resolve(", in: text), 1, path)
            XCTAssertTrue(text.contains("isUltra:ultraStore?.isEnabled??false"), "\(path): the header resolves with the dark gate's flag")
            XCTAssertFalse(text.contains("isUltra:false"), path)
            XCTAssertTrue(text.contains("AccountHeaderTitle(header)"), "\(path): the title is drawn through the helper")
            XCTAssertFalse(text.contains("UltraBadge("), "\(path): only the helper draws the badge")
        }
    }

    func test_theBadge_isDrawnOnlyWhenTheResolvedHeaderSaysSo_andIsOneAccessibleElementNamedUltra() throws {
        let raw = try source(Self.badgePath)
        let text = Self.squeeze(raw)
        let title = try XCTUnwrap(Self.body(of: "struct AccountHeaderTitle", in: raw), "AccountHeaderTitle is missing")
        XCTAssertEqual(count(of: "UltraBadge()", in: title), 1)
        XCTAssertTrue(title.contains("ifheader.showsUltraBadge{UltraBadge()}"), "the badge sits behind the resolved flag and nothing else")
        XCTAssertTrue(title.contains(".accessibilityElement(children:.combine)"), "the title and the badge are one element")
        // String text is blanked in `text`, so the two literals are read from the raw source.
        XCTAssertTrue(raw.contains("Text(verbatim: \"ULTRA\")"), "the capitals are not a catalog string")
        XCTAssertTrue(raw.contains("Image(systemName: \"sparkles\")") && text.contains(".accessibilityHidden(true)"), "the symbol is decoration")
        XCTAssertTrue(text.contains(".accessibilityLabel(UltraPageCopy.name)"), "VoiceOver says the product's name, not the letters")
        XCTAssertTrue(text.contains(".macTooltip(UltraPageCopy.name)"))
        let badge = try XCTUnwrap(Self.body(of: "struct UltraBadge", in: raw), "UltraBadge is missing")
        XCTAssertTrue(badge.contains(".accessibilityElement(children:.ignore).accessibilityLabel(UltraPageCopy.name)"),
                      "used alone, the badge is one element with its label: its child capitals are not a second one")
        XCTAssertTrue(badge.contains(".background(Capsule().fill(Color.secondary.opacity(0.2))).fixedSize()"),
                      "the capsule keeps its size in a squeezed header and is never truncated")
        XCTAssertTrue(try squeezed(Self.accountHeaderPath).contains("showsUltraBadge"), "the flag is resolved by the pure helper")
    }

    // MARK: - The episode map's picture

    /// The picture is ONE image: no child is read, no value or action is offered, nothing is announced, and the Mac tooltip says
    /// what VoiceOver says. The label is built once, outside the view, by `UltraEpisodeMapText`: the tick-driven view only
    /// reads the finished string, so a lit map formats nothing per playback tick.
    func test_theMap_isOneImage_namedByItsText_withAMacTooltip() throws {
        let raw = try source(Self.mapPath)
        let view = try XCTUnwrap(Self.body(of: "struct UltraEpisodeMapView", in: raw), "UltraEpisodeMapView is missing")
        for needle in [".accessibilityElement(children:.ignore)", ".accessibilityAddTraits(.isImage)",
                       ".accessibilityLabel(text.label)", ".macTooltip(text.label)"] {
            XCTAssertTrue(view.contains(needle), "the map view lost `\(needle)`")
        }
        for banned in [".accessibilityValue(", ".accessibilityAction", "AccessibilityNotification", ".accessibilityHint("] {
            XCTAssertFalse(view.contains(banned), "the map is an illustration: no `\(banned)`")
        }
        // The view formats nothing; the text value built outside it does, once.
        for banned in ["UltraEpisodeMapCopy", "UltraDurationWords", "DurationFormatting", "String(localized", ".formatted("] {
            XCTAssertFalse(view.contains(banned), "the view only draws; `\(banned)` belongs in UltraEpisodeMapText")
        }
        let text = try XCTUnwrap(Self.body(of: "struct UltraEpisodeMapText", in: raw), "UltraEpisodeMapText is missing")
        XCTAssertEqual(count(of: "UltraEpisodeMapCopy.label(", in: Self.squeeze(raw)), 1, "exactly one call site builds the label")
        XCTAssertTrue(text.contains("UltraEpisodeMapCopy.label("), "and it is the text value's initialiser")
        XCTAssertTrue(text.contains("label=UltraEpisodeMapCopy.label("),
                      "`text.label` is approved by LocalizationAccessibilityGuardTests because this is its one assignment")
    }

    /// Nothing keyed by value, and the tracks are canvases (a 100-lane topic list is 100 canvases, not 10,000 views).
    func test_theMap_drawsTracksInCanvases_andKeysNothingByValue() throws {
        let map = try squeezed(Self.mapPath)
        XCTAssertTrue(map.contains("Canvas"), "tracks are drawn in canvases")
        XCTAssertFalse(map.contains("id:\\.self"), "a span, a second or a string is never an identity")
    }

    /// Every second that reaches a formatter is a whole number in `0...maxSec` first.
    func test_theMapAndItsCopy_clampEverySecondBeforeFormattingIt() throws {
        let map = try squeezed(Self.mapPath)
        let clock = "DurationFormatting.timestamp("
        XCTAssertGreaterThanOrEqual(count(of: clock, in: map), 1, "the axis labels are formatted here")
        XCTAssertEqual(count(of: clock + "TimeInterval(UltraResultsLayout.wholeSeconds(", in: map), count(of: clock, in: map),
                       "every axis clock reads clamped whole seconds")
        XCTAssertFalse(map.contains("UltraDurationWords.string("), "the duration words are the copy's, not the picture's")
        let copy = try squeezed(Self.mapCopyPath)
        XCTAssertEqual(count(of: "UltraDurationWords.string(", in: copy), 1, "one place formats a duration")
        XCTAssertEqual(count(of: "UltraDurationWords.string(wholeSeconds:UltraResultsLayout.wholeSeconds(", in: copy), 1,
                       "and it clamps first")
        // The strip formats nothing itself either: its words come from the copy, through the same clamp.
        let strip = try squeezed(Self.stripPath)
        XCTAssertFalse(strip.contains("DurationFormatting.timestamp("), "the strip draws no clock")
        XCTAssertFalse(strip.contains("UltraDurationWords.string("), "the duration words are the copy's, not the strip's")
    }

    /// The picture's text stops at .xxxLarge, and at an accessibility size a label stacks above its track.
    func test_theMap_scalesItsTextToXXXLarge_andStacksItsLabelsAtAccessibilitySizes() throws {
        let map = try squeezed(Self.mapPath)
        XCTAssertTrue(map.contains(".dynamicTypeSize(...DynamicTypeSize.xxxLarge)"))
        XCTAssertTrue(map.contains("@ScaledMetric(relativeTo:.caption2)"))
        XCTAssertTrue(map.contains("isAccessibilitySize"))
        XCTAssertTrue(map.contains("@Environment(\\.dynamicTypeSize)"))
        // The cap is on the picture's rows alone. The heading and total line (`topLine`) and the sentence (in `body`)
        // scale normally, so a low-vision reader keeps the prose that says what the capped picture shows.
        let raw = try source(Self.mapPath)
        XCTAssertEqual(count(of: ".dynamicTypeSize(...", in: map), 1, "one cap, nowhere else")
        let card = try XCTUnwrap(Self.body(of: "private var card: some View", in: raw), "the card is missing")
        XCTAssertTrue(card.contains("ifisFull,!text.axis.isEmpty{axisRow}}.dynamicTypeSize(...DynamicTypeSize.xxxLarge)}.padding("),
                      "the cap closes the rows VStack: it is not on the card, and topLine is outside it")
        XCTAssertTrue(card.hasPrefix("VStack(alignment:.leading,spacing:0){topLineVStack(alignment:.leading,spacing:6){"),
                      "topLine is a sibling of the capped rows, not inside them")
        let body = try XCTUnwrap(Self.body(of: "var body: some View", in: raw), "the view's body is missing")
        XCTAssertFalse(body.contains(".dynamicTypeSize("), "the sentence is outside the picture: uncapped")
        let topLine = try XCTUnwrap(Self.body(of: "private var topLine: some View", in: raw), "topLine is missing")
        XCTAssertFalse(topLine.contains(".dynamicTypeSize("), "the heading and the total line are uncapped")
    }

    /// Every fill is the palette's, through the one colour initialiser. No literal colour, no second sRGB constructor.
    func test_theMap_paintsOnlyPaletteColours() throws {
        let raw = try source(Self.mapPath)
        let map = Self.squeeze(raw)
        XCTAssertEqual(count(of: ".sRGB", in: map), 1, "one colour initialiser")
        let initBody = try XCTUnwrap(Self.body(of: "init(ultraMapHex", in: raw), "Color(ultraMapHex:) is missing")
        XCTAssertTrue(initBody.contains(".sRGB"), "and it is the one that builds the colour")
        for banned in ["Color(red:", "Color(white:", "Color(hue:", "#colorLiteral", "UIColor(", "NSColor(", "Color(uiColor"] {
            XCTAssertFalse(map.contains(banned), "a literal colour: `\(banned)`")
        }
        for needle in ["UltraEpisodeMapPalette.lane(", "UltraEpisodeMapPalette.card(", "UltraEpisodeMapPalette.fill(",
                       "UltraEpisodeMapPalette.moment(", "colorSchemeContrast", "Color(ultraMapHex:"] {
            XCTAssertTrue(map.contains(needle), "the map no longer paints with `\(needle)`")
        }
        XCTAssertTrue(map.contains("Color.secondary") && map.contains("Color.primary"), "ticks, numbers and the playhead are system colours")
        // Under Increase Contrast the card's edge is the system secondary colour. No render test
        // exercises the branch, so the ternary is pinned.
        XCTAssertTrue(map.contains("contrast==.increased?Color.secondary:Color.primary.opacity(0.06)"),
                      "the card edge is Color.secondary under Increase Contrast")
    }

    // MARK: - The episode map's section and live host

    /// The results view builds the map once, as the first thing in its panel, and only for a tab the layout gives rows to: Summary
    /// and Show notes draw none, so the gate is the layout's answer and nothing else.
    func test_theMap_isBuiltOnceByTheResultsView_firstInThePanel_gatedOnItsRows() throws {
        let raw = try source(Self.resultsPath)
        XCTAssertEqual(count(of: "UltraEpisodeMapSection(", in: Self.squeeze(raw)), 1, "one mount")
        let panel = try XCTUnwrap(Self.body(of: "var panel", in: raw), "the results view lost `panel`")
        let mount = "{ifletrows=UltraResultsLayout.mapRows(for:current){UltraEpisodeMapSection("
        let at = try XCTUnwrap(panel.range(of: mount), "the panel no longer starts with the map, gated on `mapRows(for: current)`")
        XCTAssertEqual(panel.distance(from: panel.startIndex, to: at.lowerBound), panel.firstIndex(of: "{").map { panel.distance(from: panel.startIndex, to: $0) },
                       "the map is the first statement inside the panel's VStack")
        XCTAssertTrue(panel.contains("UltraEpisodeMapSection(episode:episode,result:result,topics:topics,moments:moments,rows:rows).equatable()"),
                      "the mount is `.equatable()`: the sheet re-renders per tick while this episode plays, and the map's text is built in its body")
        let summary = try XCTUnwrap(panel.range(of: "summarySection"), "the panel lost its summary")
        XCTAssertLessThan(at.lowerBound, summary.lowerBound, "the map sits before the summary section")
        // The lane's number is its place in the list, so the map and the Topics list must be handed the same array.
        // The mount above takes `topics:topics`; the list takes it too, and `topics` has one definition.
        let topicsCall = try XCTUnwrap(Self.arguments(ofCall: "UltraTopicsView(", in: Self.squeeze(raw)))
        XCTAssertTrue(topicsCall.contains("topics:topics,"), "the Topics list is handed the same `topics` as the map: \(topicsCall)")
        XCTAssertEqual(count(of: "privatevartopics:[UltraTopic]{UltraResultsLayout.drawableTopics(result.topics??[])}", in: Self.squeeze(raw)), 1,
                       "`topics` is the drawable list, defined once")
    }

    /// The store is not the map's to read (the dark gate is the results view's), and one view alone reads the player's position: the
    /// live host, built only while a run is lit, so a map at rest observes no playback tick.
    func test_noMapFile_namesTheStore_andOnlyTheLiveHostReadsThePlayer() throws {
        let raw = try source(Self.mapPath)
        let map = Self.squeeze(raw)
        XCTAssertFalse(map.contains("ultraStore"), "the map file never names the store")
        let host = try XCTUnwrap(Self.body(of: "struct UltraEpisodeMapLiveHost", in: raw), "the live host is missing")
        for token in ["PlayerManager", "playerManager", "currentPosition"] {
            XCTAssertGreaterThanOrEqual(count(of: token, in: host), 1, "the live host reads the player: `\(token)`")
            XCTAssertEqual(count(of: token, in: map), count(of: token, in: host), "`\(token)` occurs outside the live host")
        }
        let section = try XCTUnwrap(Self.body(of: "struct UltraEpisodeMapSection", in: raw), "the section is missing")
        XCTAssertTrue(section.contains("@Environment(\\.ultraRun)privatevarultraRun"), "the section reads the run through the optional key")
    }

    /// The live host is built only for a run of this screen that is lighting one of this result's clips. Idle, failed,
    /// an Up Next run, or another episode's clip all draw the plain map.
    func test_theLiveHost_isBuiltOnlyForALiveRunOfThisResult() throws {
        let raw = try source(Self.mapPath)
        let section = try XCTUnwrap(Self.body(of: "struct UltraEpisodeMapSection", in: raw), "the section is missing")
        XCTAssertEqual(count(of: "UltraEpisodeMapLiveHost(", in: section), 1, "one place builds the live host")
        let host = try XCTUnwrap(section.range(of: "UltraEpisodeMapLiveHost("))
        let before = String(section[..<host.lowerBound])
        XCTAssertTrue(before.contains("UltraEpisodeMap.mapRun("), "the run is turned into plain values first")
        XCTAssertTrue(before.contains("!=.rest"), "and the host is built only when the live state is not rest")
        XCTAssertTrue(before.contains("UltraEpisodeMap.live("), "the check is the live function's")
        // The run player's real origin is what keeps an Up Next clip of this episode from lighting the open sheet's map.
        // With `origin: .screen` here every pure test stays green, so the call site is pinned on its own.
        XCTAssertTrue(before.contains("UltraEpisodeMap.mapRun(status:$0.status,origin:$0.origin,run:$0.run,partIndex:$0.partIndex)"),
                      "the section hands the run player's own origin to `mapRun`, never a constant")
        XCTAssertFalse(section.contains("currentPosition"), "the section never reads a position")
    }

    /// The two "not drawn" lines are written once per episode and tab, from a task keyed on that, and never from a body. A
    /// section that draws nothing has no view for a modifier (a `.task` on an empty body never fires, and a zero-size stand-in would add
    /// the panel's 20 pt of spacing), so the results view, which is always there, keys it.
    func test_theNotDrawnLines_areWrittenFromAKeyedTask_neverFromABody() throws {
        let map = try source(Self.mapPath)
        XCTAssertEqual(count(of: "\"\u{27E6}ULTRA\u{27E7} map: not drawn (no length)\"", in: map), 1)
        XCTAssertEqual(count(of: "\"\u{27E6}ULTRA\u{27E7} map: not drawn (nothing to draw)\"", in: map), 1)
        let results = try source(Self.resultsPath)
        let squeezed = Self.squeeze(results)
        XCTAssertEqual(count(of: ".task(id:mapNotDrawn){", in: squeezed), 1, "one keyed task writes the line")
        XCTAssertTrue(squeezed.contains("mapNotDrawn?.reason.log()"), "and it writes the keyed reason")
        XCTAssertEqual(count(of: ".log()", in: squeezed), 1, "nothing else in the results view logs a reason")
        let body = try XCTUnwrap(Self.body(of: "var body: some View", in: results), "the results view's body is missing")
        XCTAssertFalse(body.contains(".log()"), "the body logs nothing itself")
        let panel = try XCTUnwrap(Self.body(of: "var panel", in: results), "the panel is missing")
        XCTAssertTrue(panel.hasSuffix(".task(id:mapNotDrawn){mapNotDrawn?.reason.log()}"), "the only line the panel writes is the keyed task's")
        let key = try XCTUnwrap(Self.body(of: "var mapNotDrawn", in: results), "the key is missing")
        XCTAssertFalse(key.contains(".log()"), "computing the key writes nothing")
        let section = try XCTUnwrap(Self.body(of: "struct UltraEpisodeMapSection", in: map), "the section is missing")
        XCTAssertFalse(section.contains("not drawn") || section.contains(".log()"), "the section writes no reason: it has no view when it draws nothing")
    }

    // MARK: - The episode strip

    /// The strip is mounted once, in the full player's run block, directly after the joined time line (the web's order), and nowhere
    /// else: not in the mini player, not in the results view, not in the map.
    func test_theStrip_isMountedOnlyUnderTheFullPlayersRunTimeline() throws {
        let player = try XCTUnwrap(Self.body(of: "func runProgress(", in: try source(Self.playerPath)), "PlayerView lost `runProgress`")
        XCTAssertTrue(player.contains("UltraEpisodeMap.strip(origin:surface.player.origin"), "the strip's model is built from the run player's origin")
        XCTAssertEqual(count(of: "UltraEpisodeStrip(", in: player), 1, "one mount")
        let timeline = try XCTUnwrap(player.range(of: "UltraRunTimeline("), "the joined time line is missing")
        let strip = try XCTUnwrap(player.range(of: "UltraEpisodeStrip("))
        XCTAssertLessThan(timeline.lowerBound, strip.lowerBound, "the strip comes after the time line")
        let jumpNote = try XCTUnwrap(player.range(of: ".overlay{UltraJumpNoteLine("), "the time line's jump-note overlay is missing")
        XCTAssertLessThan(jumpNote.lowerBound, strip.lowerBound, "and after the whole modifier chain of the time line")
        if let caveat = player.range(of: "UltraTimelineShift.isShifted(") {
            XCTAssertLessThan(strip.lowerBound, caveat.lowerBound, "and before the approximate-times line")
        }
        for path in [Self.barPath, Self.resultsPath, Self.mapPath] {
            XCTAssertEqual(count(of: "UltraEpisodeStrip(", in: try squeezed(path)), 0, "\(path) mounts no strip")
        }
    }

    /// The strip is ONE image for VoiceOver and keeps its colours in both appearances. The words are built once, outside the tick-driven
    /// strip: a child view whose inputs are `(kind, partCount, runSec, lengthSec)` is mounted `.equatable()`, so SwiftUI skips
    /// its body while they are equal. That child is the one element (`.ignore`, the long label, `.isImage`); the strip combines it with
    /// the hidden track, so VoiceOver lands on the plate once.
    func test_theStrip_isOneImage_inFixedColours() throws {
        let raw = try source(Self.stripPath)
        let file = Self.squeeze(raw)
        let view = try XCTUnwrap(Self.body(of: "struct UltraEpisodeStrip", in: raw), "UltraEpisodeStrip is missing")
        for needle in [".accessibilityElement(children:.combine)", "UltraStripLabelLine(", ".equatable()", ".accessibilityHidden(true)",
                       "UltraEpisodeMapPalette.Strip.", ".dynamicTypeSize(...DynamicTypeSize.xxxLarge)"] {
            XCTAssertTrue(view.contains(needle), "the strip lost `\(needle)`")
        }
        for banned in ["UltraEpisodeMapCopy", "UltraDurationWords", "DurationFormatting", "String(localized", ".formatted(", ".accessibilityLabel("] {
            XCTAssertFalse(view.contains(banned), "the tick-driven strip only draws; `\(banned)` belongs in the label line's text")
        }
        let line = try XCTUnwrap(Self.body(of: "struct UltraStripLabelLine", in: raw), "UltraStripLabelLine is missing")
        for needle in [".accessibilityElement(children:.ignore)", ".accessibilityAddTraits(.isImage)", ".accessibilityLabel(text.accessibility)"] {
            XCTAssertTrue(line.contains(needle), "the label line lost `\(needle)`")
        }
        let text = try XCTUnwrap(Self.body(of: "struct UltraStripText", in: raw), "UltraStripText is missing")
        XCTAssertEqual(count(of: "UltraEpisodeMapCopy.stripAccessibilityLabel(", in: file), 1, "exactly one call site builds the long label")
        XCTAssertTrue(text.contains("accessibility=UltraEpisodeMapCopy.stripAccessibilityLabel("),
                      "`text.accessibility` is approved by LocalizationAccessibilityGuardTests because this is its one assignment")
        for banned in [".accessibilityValue(", ".accessibilityAction", "AccessibilityNotification", ".accessibilityHint("] {
            XCTAssertFalse(file.contains(banned), "the strip is an illustration: no `\(banned)`")
        }
        for banned in ["colorScheme", "onTapGesture", "Gesture", "Color.white", "Color(red:", "Color(white:", "UIColor(", "NSColor("] {
            XCTAssertFalse(file.contains(banned), "fixed colours, no touch: `\(banned)`")
        }
        // Both files take values only: the dark gate is the player's, and the strip never reaches for a store or the player.
        for path in [Self.stripPath, Self.mapCopyPath] {
            let code = try squeezed(path)
            for banned in ["ultraStore", "ultraRun", "PlayerManager", "playerManager"] {
                XCTAssertFalse(code.contains(banned), "\(path) names `\(banned)`: it takes values only")
            }
        }
    }

    // MARK: - The thumbs under the summary, the chapters, the topics and the moments

    /// Each AI-made section's thumbs sit right after its caveat, drawn only when the held answer can be rated
    /// (`UltraVoteTarget.forRating`); the caveat view is unchanged. The sheet hands the book to the results from its own store, and
    /// each section's language while the translation shows (per section, as on the web), computed in the results slot, never
    /// through the overlay.
    func test_eachAIMadeSection_drawsItsThumbs_rightAfterItsCaveat_onlyForARateableAnswer() throws {
        let results = try squeezed(Self.resultsPath)
        XCTAssertTrue(results.contains("UltraCaveatView(times:false)ratingRow(.summary,shownLanguage:shownLanguages.summary)"))
        XCTAssertTrue(results.contains("UltraCaveatView(times:true,approximate:approximate)ratingRow(.topics,shownLanguage:shownLanguages.topics)"))
        XCTAssertTrue(results.contains("UltraCaveatView(times:true,approximate:approximate)ratingRow(.moments,shownLanguage:shownLanguages.moments)"))
        // The All tab's chapters section ends with its caveat and the chapters thumbs, as the web's All tab rates its four sections.
        let chapters = try XCTUnwrap(Self.body(of: "var chaptersSection", in: try source(Self.resultsPath)), "the results view lost its chapters section")
        XCTAssertTrue(chapters.contains("UltraCaveatView(times:true,approximate:approximate)ratingRow(.chapters,shownLanguage:chapterShownLanguage)"),
                      "the chapters section must end with its caveat and then the chapters thumbs, in the language of the chapter titles on screen")
        XCTAssertTrue(results.contains("iflettarget=UltraVoteTarget.forRating(subject:subject,result:result,kind:kind){UltraRatingRow(target:target,shownLanguage:shownLanguage)}"))
        XCTAssertEqual(results.components(separatedBy: "UltraRatingRow(").count - 1, 1, "one builder for the four sections")
        XCTAssertTrue(results.contains("varshownLanguages=UltraShownLanguages()varapproximate=false@ViewBuilderletnotes:()->Notes"),
                      "declared before `approximate`, so `approximate` and the notes closure stay next to each other")
        let sheet = try squeezed(Self.sheetPath)
        XCTAssertTrue(sheet.contains("resultsOrDescription(for:subject).environment(\\.ultraTextOverlay,translation.showsTranslation?translation.ultraOverlay:nil).environment(\\.ultraVotes,ultraStore?.voteBook)"))
        let slot = try XCTUnwrap(Self.body(of: "func resultsOrDescription(for", in: try source(Self.sheetPath)))
        XCTAssertTrue(slot.contains("shownLanguages:UltraShownLanguages.shown(translation.showsTranslation?translation.translated?.ultra:nil,in:translation.target),approximate:"),
                      "the languages are computed in the slot (an allowed construct of the dark guard), per section as on the web, and passed before `approximate`")
        // The chapters thumbs follow the chapter titles, not the Ultra overlay: a translation made before an Ultra result existed still
        // translates the titles (no `ultraOverlay`), and the Chapters sheet's thumbs vote in that language too, so both surfaces write the same row.
        XCTAssertTrue(slot.contains("chapterShownLanguage:translation.showsTranslation&&!translation.chapterTitleOverlay.isEmpty?translation.target:nil,"),
                      "the chapters thumbs' language is the Chapters sheet's rule: the translation's, while translated chapter titles show")
        XCTAssertTrue(results.contains("varchapterTitles:[Double:String]=[:]varchapterShownLanguage:String?=nil"),
                      "declared right after `chapterTitles`, so the trailing-closure call still compiles")
    }

    // MARK: - The scanner can fail (planted source)

    func test_scanner_ignoresAWordInAComment_andReadsAFunctionBodyByBraces() {
        let planted = """
        struct S {
            // .seconds(15) in a comment, and store.isEnabled
            private var a: Int { 1 }
            func loadThing(_ x: Int) async {
                guard let store = ultraStore, store.isEnabled else { return }
                await store.loadFeed(feedUrl: x, fresh: true)
            }
            func other() { let s = ".seconds(15)" }
        }
        """
        XCTAssertFalse(Self.squeeze(planted).contains(".seconds(15)"), "a comment and a string literal are not code")
        let body = Self.body(of: "func loadThing(", in: planted)
        XCTAssertEqual(body, "guardletstore=ultraStore,store.isEnabledelse{return}awaitstore.loadFeed(feedUrl:x,fresh:true)")
        XCTAssertNil(Self.body(of: "func missing(", in: planted))
        XCTAssertEqual(Self.body(of: "var a: Int", in: planted), "1")
    }
}
