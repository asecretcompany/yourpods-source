// YourPodsTests/ImportWiringTests.swift
import XCTest
@testable import YourPods

/// Every entry point reaches the one importer. Source scans, because a missed wire fails silently.
final class ImportWiringTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func test_theAppCreatesOneImporter_andInjectsItInBothScenes() throws {
        let app = try source("YourPods/YourPods/YourPodsApp.swift")
        XCTAssertEqual(app.components(separatedBy: "PodcastImporter(library:").count - 1, 1, "one importer")
        XCTAssertEqual(app.components(separatedBy: ".environment(\\.podcastImporter, podcastImporter)").count - 1, 2,
                       "the main window and the Mac Settings scene")
        XCTAssertTrue(app.contains("if url.isFileURL"), "Open in YourPods routes files to the importer")
        XCTAssertTrue(app.contains("MacWindowHost(importer: podcastImporter"))
    }

    /// The review header's progress bar repeats the "Checked n of m" line under it, so
    /// VoiceOver skips the bar and reads the line once, instead of stopping on an unlabelled bar first.
    func test_theReviewHeadersProgressBar_isNotAnExtraVoiceOverStop() throws {
        let view = try source("YourPods/YourPods/Views/Import/ImportReviewView.swift")
        let bar = try XCTUnwrap(view.range(of: "ProgressView(value: Double(review.checkedCount)"))
        let next = view[bar.upperBound...].prefix(200)
        XCTAssertTrue(next.contains(".accessibilityHidden(true)"), "the header's ProgressView is an unlabelled VoiceOver stop")
    }

    func test_theRootPresentsTheReview_andAProfileSwitchCancelsIt() throws {
        let content = try source("YourPods/YourPods/Views/ContentView.swift")
        XCTAssertTrue(content.contains("ImportReviewView(importer:"))
        XCTAssertTrue(content.contains("podcastImporter?.profileDidChange()"))
        XCTAssertEqual(content.components(separatedBy: ".environment(\\.podcastImporter, podcastImporter)").count - 1, 3,
                       "the onboarding cover, the Mac onboarding sheet and the modal sheet")
        // The source screen holds its review against a swipe or Esc, and so must this sheet, which is what
        // Open in YourPods, a Shortcut and a Mac drop present: a 142-row selection must not be lost to an accidental swipe.
        let review = try XCTUnwrap(sheetParts(in: content, around: "ImportReviewView(importer:"))
        XCTAssertTrue(review.content.contains(".interactiveDismissDisabled()"),
                      "the root review sheet can be swiped or Esc'd away mid-selection; Cancel and Add are its only ways out")
    }

    func test_everyEntryPoint_usesTheImporter() throws {
        XCTAssertTrue(try source("YourPods/YourPods/Views/OnboardingView.swift").contains("OnboardingImportRule.shouldOffer("))
        XCTAssertTrue(try source("YourPods/YourPods/Views/Home/QuickActionsSection.swift").contains("ImportSourceView(importer:"))
        let settings = try source("YourPods/YourPods/Views/SettingsView.swift")
        XCTAssertTrue(settings.contains("ImportSourceView(importer:"), "iOS Settings opens the source screen")
        XCTAssertTrue(settings.contains("podcastImporter?.openFile(at:"), "the Mac's Settings keeps the file panel")
        XCTAssertTrue(try source("YourPods/YourPods/Mac/MacWindowHost.swift").contains("importer.openFile(at:"))
        XCTAssertTrue(try source("YourPods/YourPods/Views/LibraryView.swift").contains("ImportProgressBanner("), "the Library hosts the banner")
        // Add Podcasts and the empty Library offer the import through the shared presenter and the
        // shared label, never the raw key and never a second copy of the source screen.
        for path in ["YourPods/YourPods/Views/PodcastSearchView.swift", "YourPods/YourPods/Views/LibraryView.swift"] {
            let code = String(SourceScanning.masked(try source(path), keepStrings: true))
            XCTAssertTrue(code.contains(".importSourceSheet(isPresented:"), "\(path): presents the shared import sheet")
            XCTAssertTrue(code.contains("ImportStrings.importFromAnotherApp"), "\(path): reads the one shared label")
            XCTAssertTrue(code.contains("square.and.arrow.down"), "\(path): the import icon")
            XCTAssertTrue(code.contains(".accessibilityHint(ImportStrings.opensImportScreen)"), "\(path): VoiceOver hint")
            XCTAssertFalse(code.contains("import.entry.fromAnotherApp"), "\(path): reads the label through ImportStrings, never the raw key")
            XCTAssertFalse(code.contains("ImportSourceView("), "\(path): the shared presenter is the only way to the source screen")
        }
    }

    /// Placement: Add Podcasts puts the button above Add by Link, and the Library offers it only where its empty state
    /// shows today (the podcast lens, with no subscriptions), in that state's actions.
    func test_theImportButtons_sitWhereThePlanPutsThem() throws {
        let search = String(SourceScanning.masked(try source("YourPods/YourPods/Views/PodcastSearchView.swift"), keepStrings: true))
        let label = try XCTUnwrap(search.range(of: "ImportStrings.importFromAnotherApp"), "Add Podcasts has no import button")
        let card = try XCTUnwrap(search.range(of: "AddByLinkCard()"), "Add Podcasts lost Add by Link")
        XCTAssertLessThan(label.lowerBound, card.lowerBound, "the import button sits above Add by Link")

        let library = SourceScanning.masked(try source("YourPods/YourPods/Views/LibraryView.swift"), keepStrings: true)
        let text = String(library)
        XCTAssertEqual(text.components(separatedBy: "ImportStrings.importFromAnotherApp").count - 1, 1,
                       "the Library offers the import in one place only")
        let condition = "if podcastManager.subscriptions.isEmpty && effectiveLens == .podcasts {"
        let at = try XCTUnwrap(SourceScanning.indices(of: condition, in: library).first, "the empty state's condition changed")
        let open = try XCTUnwrap(library[at...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(library, open: open), "the empty state's braces don't balance")
        let block = String(library[open...close])
        XCTAssertTrue(block.contains("ContentUnavailableView"), "still the empty state")
        XCTAssertTrue(block.contains("ImportStrings.importFromAnotherApp"), "the import is in the podcast lens's empty state")
        XCTAssertTrue(block.contains("actions:"), "the import is one of the empty state's actions")
    }

    /// The empty Library state is the stack-wide, centred, non-scrolling overlay it always was (a scroll view
    /// over the list would change touch handling and pull-to-refresh, which can't be checked here), and at accessibility text sizes
    /// it drops its icon (title only): with the action under it, the taller state pushed the icon over the filter chips. The key,
    /// description and hint are the same at every size. The shared import sheet is attached outside the conditional content,
    /// so a library that fills while the sheet is open can't tear it down.
    func test_theLibraryEmptyState_dropsItsIconAtAccessibilitySizes_isNoScrollView_andTheSheetIsOutsideIt() throws {
        let library = SourceScanning.masked(try source("YourPods/YourPods/Views/LibraryView.swift"), keepStrings: true)
        let text = String(library)
        XCTAssertTrue(text.contains("@Environment(\\.dynamicTypeSize) private var dynamicTypeSize"), "the Library reads the text size")
        let condition = "if podcastManager.subscriptions.isEmpty && effectiveLens == .podcasts {"
        let at = try XCTUnwrap(SourceScanning.indices(of: condition, in: library).first, "the empty state's condition changed")
        let open = try XCTUnwrap(library[at...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(library, open: open), "the empty state's braces don't balance")
        let block = String(library[open...close])
        XCTAssertTrue(block.contains("dynamicTypeSize.isAccessibilitySize"), "the empty state asks whether the text size is an accessibility size")
        XCTAssertTrue(block.contains(".labelStyle(.titleOnly)"), "at those sizes the label is title only")
        XCTAssertEqual(block.components(separatedBy: #"Label("No Podcasts", systemImage: "waveform")"#).count - 1, 2,
                       "the same \"No Podcasts\" label, with its icon, below accessibility sizes and title only above")
        XCTAssertTrue(block.contains("emptyLibraryHint"), "the description is unchanged")
        XCTAssertFalse(block.contains("ScrollView"), "the empty state is not a scroll view over the list")
        XCTAssertFalse(block.contains(".refreshable"), "the empty state adds no refresh of its own")
        XCTAssertFalse(text.contains("refreshLibrary"), "no fourth copy of the sync call")

        // It is the overlay it was: attached to the whole stack, after the stack's navigation destinations.
        let overlayAt = try XCTUnwrap(SourceScanning.indices(of: ".overlay", in: library).last(where: { $0 < at }),
                                      "the empty state is no overlay")
        let overlayOpen = try XCTUnwrap(library[overlayAt...].firstIndex(of: "{"))
        let overlayClose = try XCTUnwrap(SourceScanning.matching(library, open: overlayOpen))
        XCTAssertTrue(String(library[max(0, overlayAt - 300)..<overlayAt]).contains(".navigationDestination("),
                      "the overlay is no longer on the stack's modifier chain")

        // The sheet is attached outside the conditional (and outside the overlay).
        let sheets = SourceScanning.indices(of: ".importSourceSheet(isPresented:", in: library)
        XCTAssertEqual(sheets.count, 1)
        let sheet = try XCTUnwrap(sheets.first)
        XCTAssertFalse((overlayOpen...overlayClose).contains(sheet), ".importSourceSheet is inside the overlay")
        XCTAssertFalse((open...close).contains(sheet), ".importSourceSheet is inside the empty state's condition")
    }

    // MARK: - Where the import sheet's moves end

    /// `NavigationState` the way the app seeds it: `hidden` tabs are absent from the tab bar, so a request for one presents it in
    /// the hidden-destination sheet; `modal` is what that sheet already shows.
    private func navigation(hidden: Set<TabDestination> = [], modal: TabDestination? = nil) -> NavigationState {
        let visible = [TabDestination.home, .library, .upNext, .addPodcasts, .settings].filter { !hidden.contains($0) }
        let state = NavigationState(startPage: "home", visible: visible)
        state.modalDestination = modal
        return state
    }

    /// The presenter's moves, against a real `NavigationState`. A host that IS the destination stays open: `goClosingModal`
    /// would close it (it re-presents the same destination and then closes "what it showed before"), which took an Add's
    /// progress banner away from a hidden Library and a search away from a hidden Add Podcasts.
    func test_theMoves_stayOnTheHostThatIsTheDestination_andOtherwiseNavigateAndCloseTheHostSheet() {
        let rows: [(why: String, hidden: Set<TabDestination>, modal: TabDestination?, add: Bool,
                    tab: TabDestination, modalAfter: TabDestination?, query: String?)] = [
            ("Add from a hidden Library shown in its own sheet stays on it",
             [.library], .library, true, .home, .library, nil),
            ("a search from a hidden Add Podcasts shown in its own sheet stays on it, query applied",
             [.addPodcasts], .addPodcasts, false, .home, .addPodcasts, "Serial"),
            ("Add from Home as a tab selects Library",
             [], nil, true, .library, nil, nil),
            ("a search from Home as a tab selects Add Podcasts, query applied",
             [], nil, false, .addPodcasts, nil, "Serial"),
            ("Add from Home in the hidden sheet closes it and selects Library",
             [.home], .home, true, .library, nil, nil),
            ("a search from Home in the hidden sheet closes it and selects Add Podcasts, query applied",
             [.home], .home, false, .addPodcasts, nil, "Serial"),
            ("Add from a hidden Add Podcasts shown in its own sheet closes it and selects Library",
             [.addPodcasts], .addPodcasts, true, .library, nil, nil),
            ("a search from a hidden Library shown in its own sheet closes it and selects Add Podcasts, query applied",
             [.library], .library, false, .addPodcasts, nil, "Serial"),
            ("Add from Home in the hidden sheet with Library hidden too shows Library in that sheet (the tab behind stays)",
             [.home, .library], .home, true, .upNext, .library, nil),
        ]
        for row in rows {
            let nav = navigation(hidden: row.hidden, modal: row.modal)
            if row.add {
                ImportSheetMoves.showLibrary(navigation: nav)
            } else {
                ImportSheetMoves.showSearch(named: "Serial", navigation: nav)
            }
            XCTAssertEqual(nav.selectedTab, row.tab, "\(row.why): the selected tab")
            XCTAssertEqual(nav.modalDestination, row.modalAfter, "\(row.why): the hidden-destination sheet")
            XCTAssertEqual(nav.searchQueryToApply, row.query, "\(row.why): the query handed over")
        }
    }

    /// A search with no name (an Apple show Apple couldn't name) opens Search with an empty field, not a stale one.
    func test_aSearchWithNoName_handsOverAnEmptyQuery() {
        let nav = navigation()
        nav.searchQueryToApply = "stale"
        ImportSheetMoves.showSearch(named: nil, navigation: nav)
        XCTAssertEqual(nav.searchQueryToApply, "")
        XCTAssertEqual(nav.selectedTab, .addPodcasts)
    }

    /// The behaviour above is what the presenter runs: its `onDismiss` calls the moves and never `goClosingModal` itself.
    func test_theSharedPresenter_runsItsMovesThroughImportSheetMoves() throws {
        let parts = try XCTUnwrap(sheetParts(in: try source("YourPods/YourPods/Views/Import/ImportSourceSheet.swift"),
                                             around: "ImportSourceView(importer:"))
        XCTAssertTrue(parts.arguments.contains("ImportSheetMoves.showLibrary(navigation: navigationState)"))
        XCTAssertTrue(parts.arguments.contains("ImportSheetMoves.showSearch(named: name, navigation: navigationState)"))
        XCTAssertFalse(parts.arguments.contains("goClosingModal"), "onDismiss navigates itself, around the guard the moves carry")
    }

    /// The text of the first function named `name` in `source`, from its opening brace to its closing one.
    private func functionBody(_ name: String, in source: String) throws -> String {
        let text = SourceScanning.masked(source)
        let at = try XCTUnwrap(SourceScanning.indices(of: "func \(name)(", in: text).first, "no func \(name)")
        let brace = try XCTUnwrap(text[at...].firstIndex(of: "{"), "\(name) has no body")
        let end = try XCTUnwrap(SourceScanning.matching(text, open: brace), "\(name)'s braces don't balance")
        return String(text[brace...end])
    }

    /// A held file is released when sign-in activates the profile, before `finishSetup` runs, so the review
    /// is already open and `hasHeldInput` is false by then. `finishSetup` decides by the rule, from all three facts, so the
    /// import step opens and hosts the review. `completeOnboarding` must never cancel it: that would throw away the file.
    func test_finishSetup_showsTheImportStepForAnOpenReviewOrHeldInput_andOnboardingNeverCancelsIt() throws {
        let onboarding = try source("YourPods/YourPods/Views/OnboardingView.swift")
        let finish = try functionBody("finishSetup", in: onboarding)
        XCTAssertTrue(finish.contains("OnboardingImportRule.shouldShowImportStep("), "finishSetup decides with the rule")
        XCTAssertTrue(finish.contains("hasReview:") && finish.contains("review != nil"), "an open review counts")
        XCTAssertTrue(finish.contains("hasHeld:") && finish.contains("hasHeldInput"), "held input counts")
        XCTAssertTrue(finish.contains("offer:"), "the offer still counts")
        let complete = try functionBody("completeOnboarding", in: onboarding)
        XCTAssertFalse(complete.contains("cancelReview"), "finishing onboarding must not discard the listener's file")
    }

    func test_theOldImportPaths_areGone() throws {
        for path in ["YourPods/YourPods/Views/SettingsView.swift", "YourPods/YourPods/Mac/MacWindowHost.swift",
                     "YourPods/YourPods/Services/OPMLTransfer.swift", "YourPods/YourPods/State/PodcastManager.swift"] {
            let text = try source(path)
            XCTAssertFalse(text.contains("OPMLTransfer.importFile"), path)
            XCTAssertFalse(text.contains("func importSubscriptions"), path)
        }
        XCTAssertThrowsError(try source("YourPods/YourPods/Views/ImportView.swift"), "ImportView is deleted")
    }

    // MARK: - One name, the privacy sentence, and the dead strings

    private func catalogStrings() throws -> [String: [String: Any]] {
        let json = try JSONSerialization.jsonObject(with: Data(try source("YourPods/YourPods/Localizable.xcstrings").utf8))
        return try XCTUnwrap((json as? [String: Any])?["strings"] as? [String: [String: Any]])
    }

    /// "Import Podcasts" wherever the user starts an import. "Export OPML" keeps its name.
    func test_theImportIsCalledImportPodcasts_andTheOldStringsAreGone() throws {
        XCTAssertTrue(try source("YourPods/YourPods/Mac/MacCommands.swift").contains(#"Button("Import Podcasts…")"#))
        XCTAssertTrue(try source("YourPods/YourPods/Views/SettingsView.swift")
            .contains(#"Label("Import Podcasts", systemImage: "square.and.arrow.down")"#))
        let strings = try catalogStrings()
        for gone in ["Import OPML", "Import OPML…", "Import / Export", "Imported %lld podcasts"] {
            XCTAssertNil(strings[gone], "\(gone) has no call site left")
        }
        for key in ["Import Podcasts", "Import Podcasts…", "Export OPML", "Export OPML…"] {
            let localizations = strings[key]?["localizations"] as? [String: Any] ?? [:]
            XCTAssertEqual(Set(localizations.keys), ["de", "es", "fr", "it", "nl"], key)
        }
    }

    /// The privacy screen says what the Apple lookup sends, in plain words, in every language.
    func test_privacyScreen_explainsTheAppleLookup() throws {
        let privacy = try source("YourPods/YourPods/Views/DataTransparencyView.swift")
        XCTAssertTrue(privacy.contains(#"String(localized: "privacy.import.apple""#))
        XCTAssertTrue(privacy.contains(#"String(localized: "privacy.import.title""#))
        let strings = try catalogStrings()
        for key in ["privacy.import.title", "privacy.import.apple"] {
            let localizations = try XCTUnwrap(strings[key]?["localizations"] as? [String: [String: Any]], key)
            XCTAssertEqual(Set(localizations.keys), ["en", "de", "es", "fr", "it", "nl"], key)
        }
        let appleLocalizations = try XCTUnwrap(strings["privacy.import.apple"]?["localizations"] as? [String: [String: Any]])
        let unit = try XCTUnwrap(appleLocalizations["en"]?["stringUnit"] as? [String: Any])
        let english = try XCTUnwrap(unit["value"] as? String)
        XCTAssertTrue(english.contains("Apple Podcasts number"), english)
        XCTAssertFalse(english.lowercased().contains("feed"), "user text never says feed")
    }

    // MARK: - Navigating after a sheet closes

    /// The arguments and the content closure of the `.sheet(` that builds `marker`, or nil when none does. The arguments hold
    /// `onDismiss:`; the content holds the closures the sheet's own view calls.
    private func sheetParts(in source: String, around marker: String) -> (arguments: String, content: String)? {
        let text = SourceScanning.masked(source)
        guard let at = SourceScanning.indices(of: marker, in: text).first,
              let start = SourceScanning.indices(of: ".sheet(", in: text).last(where: { $0 < at }) else { return nil }
        let open = start + ".sheet".count
        guard let close = SourceScanning.matching(text, open: open) else { return nil }
        let brace = SourceScanning.skipSpaces(text, close + 1)
        guard brace < text.count, text[brace] == "{",
              let end = SourceScanning.matching(text, open: brace), end > at else { return nil }
        return (String(text[(open + 1)..<close]), String(text[(brace + 1)..<end]))
    }

    /// `NavigationState.go(to:)` presents a hidden tab as a root modal sheet, and a sheet can't present while another is still
    /// dismissing, so navigating in the same step that closes a sheet loses the request without a sound. Each host records the
    /// request in state, closes its sheet, and navigates from the sheet's `onDismiss:`.
    func test_theHostsThatNavigateAfterAnImportSheet_doSoFromOnDismiss() throws {
        // The checker first: one source that does it right, one that navigates inside the sheet, one with no sheet at all.
        let right = """
            .sheet(isPresented: $show, onDismiss: { navigationState.searchForPodcast(named: name) }) {
                ImportSourceView(importer: i, onSearch: { pendingSearch = $0 })
            }
            """
        let inside = """
            .sheet(isPresented: $show) {
                ImportSourceView(importer: i, onSearch: { navigationState.searchForPodcast(named: $0) })
            }
            """
        let call = "searchForPodcast("
        let rightParts = try XCTUnwrap(sheetParts(in: right, around: "ImportSourceView(importer:"))
        XCTAssertTrue(rightParts.arguments.contains(call) && !rightParts.content.contains(call), "the checker misreads a correct host")
        let insideParts = try XCTUnwrap(sheetParts(in: inside, around: "ImportSourceView(importer:"))
        XCTAssertTrue(!insideParts.arguments.contains(call) && insideParts.content.contains(call), "the checker misses a host that navigates inside the sheet")
        XCTAssertNil(sheetParts(in: "Text(\"no sheet\")", around: "ImportSourceView(importer:"))

        let rows: [(file: String, marker: String, navigation: String, records: String, clears: String)] = [
            ("YourPods/YourPods/Views/Home/QuickActionsSection.swift", "ImportSourceView(importer:",
             "navigationState.searchForPodcast(named:", "pendingSearch = ", "pendingSearch = nil"),
            ("YourPods/YourPods/Views/SettingsView.swift", "ImportSourceView(importer:",
             "navigationState.searchForPodcast(named:", "pendingSearch = ", "pendingSearch = nil"),
            ("YourPods/YourPods/Views/ContentView.swift", "ImportReviewView(importer:",
             "navigationState.switchToLibrary()", "showLibraryAfterReview = true", "showLibraryAfterReview = false"),
            // M-8: Add from a source sheet lands in Library, where the progress banner is, like onboarding does.
            ("YourPods/YourPods/Views/Home/QuickActionsSection.swift", "ImportSourceView(importer:",
             "navigationState.switchToLibrary()", "showLibraryAfterReview = true", "showLibraryAfterReview = false"),
            ("YourPods/YourPods/Views/SettingsView.swift", "ImportSourceView(importer:",
             "navigationState.switchToLibrary()", "showLibraryAfterReview = true", "showLibraryAfterReview = false"),
            // The shared presenter (`importSourceSheet(isPresented:)`) keeps the same two rules. Its host can be
            // a Home shown in the hidden-destination sheet (the Get started card), so it navigates with `goClosingModal(to:)`, which
            // closes that sheet when the destination is a visible tab; for a search it sets the query first, as
            // `searchForPodcast(named:)` does.
            // Those moves are `ImportSheetMoves`, called from `onDismiss:` and unit-tested against a real
            // `NavigationState` (`test_theMoves_stayOnTheHostThatIsTheDestination_...`).
            ("YourPods/YourPods/Views/Import/ImportSourceSheet.swift", "ImportSourceView(importer:",
             "ImportSheetMoves.showSearch(named:", "pendingSearch = ", "pendingSearch = nil"),
            ("YourPods/YourPods/Views/Import/ImportSourceSheet.swift", "ImportSourceView(importer:",
             "ImportSheetMoves.showLibrary(navigation:", "showLibraryAfterReview = true", "showLibraryAfterReview = false"),
        ]
        for row in rows {
            let parts = try XCTUnwrap(sheetParts(in: try source(row.file), around: row.marker), "\(row.file): no sheet builds \(row.marker)")
            XCTAssertTrue(parts.arguments.contains("onDismiss:"), "\(row.file): the sheet has no onDismiss, so a recorded request never runs")
            XCTAssertTrue(parts.arguments.contains(row.navigation), "\(row.file): onDismiss doesn't navigate")
            XCTAssertTrue(parts.arguments.contains(row.clears), "\(row.file): onDismiss doesn't clear the request, so the next dismissal repeats it")
            XCTAssertFalse(parts.content.contains(row.navigation),
                           "\(row.file): navigates from inside the sheet's own closures, under the sheet that is still closing")
            XCTAssertTrue(parts.content.contains(row.records), "\(row.file): the sheet's closure doesn't record the request for onDismiss")
        }
    }

    /// Only the iOS branch of Settings reads `NavigationState` (the Mac's Settings window opens its review in the main window),
    /// so the declaration sits inside `#if os(iOS)`. Declared for both, an `@Environment(NavigationState.self)` a Mac
    /// presenter never injects traps on first read.
    func test_settingsView_readsNavigationState_onlyOnIOS() throws {
        let settings = try source("YourPods/YourPods/Views/SettingsView.swift")
        let declaration = "@Environment(NavigationState.self) private var navigationState"
        XCTAssertTrue(settings.contains(declaration), "iOS Settings reads NavigationState")
        XCTAssertFalse(String(SourceScanning.prepared(settings)).contains(declaration),
                       "the Mac build of SettingsView reads NavigationState, which its Settings window may not inject")
    }
}
