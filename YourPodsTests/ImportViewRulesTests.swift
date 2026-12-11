// YourPodsTests/ImportViewRulesTests.swift
import XCTest
import UniformTypeIdentifiers
@testable import YourPods

/// The screens' small rules. The rest is checked on the simulator.
final class ImportViewRulesTests: XCTestCase {
    func test_filePicker_acceptsOPML_XML_text_andAnyFile() {
        let types = ImportSourceView.fileTypes
        XCTAssertTrue(types.contains { $0.identifier == "org.opml.opml" })
        XCTAssertTrue(types.contains(.xml))
        XCTAssertTrue(types.contains(.plainText))
        XCTAssertTrue(types.contains(.data), "an odd file name is never greyed out; content decides")
    }

    /// The apps that can export a file come first, then Another App, then the two that can't export at all (Apple Podcasts and
    /// Spotify). Only "Another App" is translated.
    func test_theAppList_isInOrder_andNamesAreNeverTranslated() {
        XCTAssertEqual(ImportSourceApp.allCases, [.pocketCasts, .overcast, .castro, .other, .applePodcasts, .spotify])
        XCTAssertEqual(ImportSourceApp.allCases.map(\.name),
                       ["Pocket Casts", "Overcast", "Castro", ImportStrings.anotherApp, "Apple Podcasts", "Spotify"])
    }

    /// Each app gives its own steps and only the actions left for it. File and paste lead the screen for everyone, so no app
    /// repeats them; the two apps that can't export end in Search.
    func test_eachApp_givesItsStepsAndOnlyItsActions() {
        let cases: [(ImportSourceApp, Bool, String, [ImportSourceAction])] = [
            (.applePodcasts, false, ImportStrings.appleNoExport, [.search]),
            (.applePodcasts, true, ImportStrings.appleShortcutDetail, [.shortcut, .search]),
            (.overcast, false, ImportStrings.fileHelpOvercast, []),
            (.overcast, true, ImportStrings.fileHelpOvercast, []),
            (.pocketCasts, false, ImportStrings.fileHelpPocketCasts, []),
            (.castro, false, ImportStrings.fileHelpCastro, []),
            (.spotify, false, ImportStrings.spotifyDetail, [.search]),
            (.spotify, true, ImportStrings.spotifyDetail, [.search]),
            (.other, false, ImportStrings.fileHelpOther, []),
            (.other, true, ImportStrings.fileHelpOther, []),
        ]
        for (app, shortcut, steps, actions) in cases {
            XCTAssertEqual(app.steps(shortcutAvailable: shortcut), steps, "\(app), shortcut \(shortcut)")
            XCTAssertEqual(app.actions(shortcutAvailable: shortcut), actions, "\(app), shortcut \(shortcut)")
        }
    }

    /// Importing a file and pasting links work from every app and every way in, so they lead the screen in onboarding and in the sheet.
    func test_leadingActions_areFileAndPaste_forEveryPresentation() {
        let presentations: [ImportSourceView.Presentation] = [.onboarding, .sheet]
        for presentation in presentations {
            XCTAssertEqual(ImportSourceApp.leadingActions(for: presentation), [.file, .paste], "\(presentation)")
        }
    }

    /// Apple Podcasts has no export: without the Shortcut its help says so, plainly, and never promises a Shortcut. Spotify's says
    /// the same. The apps that do export never claim they can't.
    func test_applePodcasts_saysItHasNoExport() {
        let apple = ImportSourceApp.applePodcasts.steps(shortcutAvailable: false)
        XCTAssertTrue(apple.contains("can't export"), apple)
        XCTAssertFalse(apple.contains("Shortcut"), "the Shortcut link is nil, so the words must not promise it: \(apple)")
        XCTAssertTrue(ImportSourceApp.spotify.steps(shortcutAvailable: false).contains("can't export"))
        for app in [ImportSourceApp.pocketCasts, .overcast, .castro, .other] {
            XCTAssertFalse(app.steps(shortcutAvailable: false).contains("can't export"), "\(app)")
        }
    }

    /// The text of one member of `ImportSourceView` (comments blanked, string literals kept), found by its declaration.
    /// `ImportSourceView` has no host XCTest can drive, so the layout rules below read the source, as the host guard does.
    private func memberText(_ declaration: String) throws -> String {
        let views = try SourceScanning.swiftSources(under: ["YourPods/YourPods/Views/Import"])
            .filter { $0.path.hasSuffix("ImportSourceView.swift") }
        XCTAssertEqual(views.count, 1, "ImportSourceView.swift should be scanned exactly once")
        let text = SourceScanning.masked(views.first?.text ?? "", keepStrings: true)
        let start = try XCTUnwrap(SourceScanning.indices(of: declaration, in: text).first, "no `\(declaration)`")
        let open = try XCTUnwrap(text[start...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(text, open: open))
        return String(text[open...close])
    }

    /// The screen reads the model above rather than keeping its own order: file and paste first (`leadingActions`), then one
    /// "Coming from…" section whose rows come from `rows(selected:)`, so the chosen app's help sits inside that section, directly
    /// under its own row, and not in a section of its own after the whole list.
    func test_sources_leadsWithFileAndPaste_thenListsTheAppsWithTheirHelpInline() throws {
        let body = try memberText("private var sources: some View {")
        func position(_ marker: String) -> String.Index? { body.range(of: marker)?.lowerBound }
        let leading = position("ImportSourceApp.leadingActions(for: presentation)")
        let pasteHeading = position("ImportStrings.pasteLinks")
        let comingFrom = position("ImportStrings.comingFrom")
        let rows = position("ImportSourceApp.rows(selected: selectedApp")
        XCTAssertNotNil(leading, "`sources` builds its leading sections from `leadingActions`")
        XCTAssertNotNil(pasteHeading, "the paste box sits under \"Paste Links\"")
        XCTAssertNotNil(comingFrom, "the apps sit under \"Coming from…\"")
        XCTAssertNotNil(rows, "the app rows, and the chosen app's help, come from `rows(selected:)`")
        if let leading, let pasteHeading, let comingFrom, let rows {
            XCTAssertLessThan(leading, pasteHeading)
            XCTAssertLessThan(pasteHeading, comingFrom)
            XCTAssertLessThan(comingFrom, rows)
        }
        XCTAssertNil(position("ImportStrings.whichApp"), "the app list is help now, not the first question")
        XCTAssertNil(position("ImportSourceApp.allCases"), "a plain list of apps would leave the help for a section after it")
        XCTAssertNil(position("Section(app.name)"), "the chosen app's help is not a section after the list")
        XCTAssertNotNil(position("ImportStrings.appHelpHint"), "each app row says that choosing it shows help")
        // The rows belong to the "Coming from…" section: they sit inside its braces.
        if let heading = body.range(of: "Section(ImportStrings.comingFrom) {"),
           let open = body[heading.lowerBound...].firstIndex(of: "{"),
           let close = SourceScanning.matching(Array(body), open: body.distance(from: body.startIndex, to: open)) {
            let section = String(Array(body)[(body.distance(from: body.startIndex, to: open))...close])
            XCTAssertTrue(section.contains("ImportSourceApp.rows(selected: selectedApp"), "the rows are outside the section")
        } else {
            XCTFail("no `Section(ImportStrings.comingFrom) { … }` found")
        }
    }

    /// Choosing an app moves the help to it. A listener using VoiceOver can't see the help appear under the row, so it is also
    /// announced: once per change of app, and not when the chosen app is chosen again.
    func test_choosingAnApp_announcesItsHelp_onlyWhenTheChoiceChanges() throws {
        let body = try memberText("private func choose(_ app: ImportSourceApp) {")
        let guardIndex = body.range(of: "guard selectedApp != app")?.lowerBound
        let assignIndex = body.range(of: "selectedApp = app")?.lowerBound
        let announceIndex = body.range(of: "AccessibilityNotification.Announcement(")?.lowerBound
        XCTAssertNotNil(guardIndex, "choosing the app that is already chosen must change nothing, and announce nothing")
        XCTAssertNotNil(assignIndex)
        XCTAssertNotNil(announceIndex, "the help appears silently for a VoiceOver listener")
        if let guardIndex, let assignIndex, let announceIndex {
            XCTAssertLessThan(guardIndex, assignIndex)
            XCTAssertLessThan(assignIndex, announceIndex)
        }
        XCTAssertTrue(body.contains("steps(shortcutAvailable:"), "the announcement is the steps text")
        // The scroll request is computed from the app that was chosen before this one, so it comes before the choice is stored.
        let requestIndex = body.range(of: "scrollRequest = ImportSourceApp.scrollTargetID(selected: app, previous: selectedApp")?.lowerBound
        XCTAssertNotNil(requestIndex, "choosing a new app asks for its help to be scrolled into view")
        if let requestIndex, let guardIndex, let assignIndex {
            XCTAssertLessThan(guardIndex, requestIndex, "choosing the chosen app again must not scroll")
            XCTAssertLessThan(requestIndex, assignIndex, "`previous` must be read before the choice is stored")
        }
    }

    /// Where the list scrolls when an app is newly chosen: to the last row of its help (the steps, or the last action), so revealing
    /// it puts the help's final line on screen. Nothing when nothing changed (the same app again) or nothing is chosen.
    func test_scrollTarget_isTheLastHelpRowOfANewlyChosenApp_andNilOtherwise() {
        typealias Row = ImportSourceRow
        let cases: [(why: String, selected: ImportSourceApp?, previous: ImportSourceApp?, shortcut: Bool, expected: Row?)] = [
            ("Apple Podcasts, first choice: its last action", .applePodcasts, nil, false, .action(.applePodcasts, .search)),
            ("Apple Podcasts with the Shortcut: still the last action, Search", .applePodcasts, nil, true, .action(.applePodcasts, .search)),
            ("Spotify, after Apple Podcasts", .spotify, .applePodcasts, false, .action(.spotify, .search)),
            ("Overcast has no action: its steps", .overcast, nil, false, .steps(.overcast)),
            ("Another App: its steps", .other, .spotify, true, .steps(.other)),
            ("the chosen app chosen again: no change, no scroll", .applePodcasts, .applePodcasts, false, nil),
            ("Overcast chosen again", .overcast, .overcast, true, nil),
            ("nothing chosen after an app", nil, .applePodcasts, false, nil),
            ("nothing chosen at all", nil, nil, false, nil),
        ]
        for c in cases {
            XCTAssertEqual(ImportSourceApp.scrollTargetID(selected: c.selected, previous: c.previous, shortcutAvailable: c.shortcut),
                           c.expected, c.why)
        }
        // Whatever the target is, it is a row the section draws, belongs to the chosen app and is the last of its help.
        for selected in ImportSourceApp.allCases {
            for shortcut in [false, true] {
                let drawn = ImportSourceApp.rows(selected: selected, shortcutAvailable: shortcut)
                guard let target = ImportSourceApp.scrollTargetID(selected: selected, previous: nil, shortcutAvailable: shortcut),
                      let index = drawn.firstIndex(of: target) else {
                    XCTFail("\(selected): no target among the rows")
                    continue
                }
                if index + 1 < drawn.count {
                    if case .app = drawn[index + 1] {} else { XCTFail("\(selected): the target is not the last row of its help") }
                }
            }
        }
    }

    /// The list sits in a `ScrollViewReader` inside `sources` (so the body's modifier chain is untouched), and a request made by
    /// `choose` is scrolled to once the help row has been laid out: from `.task(id:)`, not a sleep, with a nil anchor (the smallest
    /// move that reveals the row, so a help already on screen does not move the list), through the repo's Reduce Motion helper,
    /// which animates unless Reduce Motion is on.
    func test_sources_scrollsTheChosenHelpIntoView_gatedOnReduceMotion() throws {
        let body = try memberText("private var sources: some View {")
        func position(_ marker: String) -> String.Index? { body.range(of: marker)?.lowerBound }
        let reader = position("ScrollViewReader")
        let list = position("List {")
        XCTAssertNotNil(reader, "`sources` has no ScrollViewReader")
        XCTAssertNotNil(list)
        if let reader, let list { XCTAssertLessThan(reader, list, "the List sits inside the reader") }
        XCTAssertNotNil(position(".task(id: scrollRequest)"), "the scroll runs after the request is made and the row exists")
        XCTAssertNotNil(position("proxy.scrollTo(target, anchor: nil, reduceMotion: reduceMotion)"),
                        "the scroll is to the requested row, with no fixed edge so it moves the list only as far as it must, and gated on Reduce Motion")
        for edge in [".bottom", ".top", ".center", ".leading", ".trailing"] {
            XCTAssertNil(position("anchor: \(edge)"), "a fixed `anchor: \(edge)` would move the list even when the help is already visible")
        }
        XCTAssertNotNil(position("scrollRequest = nil"), "a request is spent once it has scrolled")
        let view = try memberText("struct ImportSourceView: View {")
        XCTAssertTrue(view.contains("@Environment(\\.accessibilityReduceMotion) private var reduceMotion"), "Reduce Motion is not read")
        for banned in ["withAnimation", "Task.sleep", "asyncAfter", "Thread.sleep"] {
            XCTAssertFalse(view.contains(banned), "`\(banned)`: the scroll must not animate itself or wait on a clock")
        }
    }

    /// The rows the "Coming from…" section draws: the six apps in order, and under the chosen one its help, a steps row then
    /// each action left for it. One choice, one help.
    func test_rows_putTheChosenAppsHelpDirectlyUnderItsRow() {
        typealias Row = ImportSourceRow
        let order: [ImportSourceApp] = [.pocketCasts, .overcast, .castro, .other, .applePodcasts, .spotify]
        func rows(_ selected: ImportSourceApp?, shortcut: Bool = false, help: [Row] = []) -> [Row] {
            order.flatMap { app -> [Row] in app == selected ? [.app(app)] + help : [.app(app)] }
        }
        let cases: [(why: String, selected: ImportSourceApp?, shortcut: Bool, expected: [Row])] = [
            ("nothing chosen: six app rows", nil, false, rows(nil)),
            ("nothing chosen, Shortcut available: still six", nil, true, rows(nil)),
            ("Apple Podcasts: its help right after it, ending in Search", .applePodcasts, false,
             rows(.applePodcasts, help: [.steps(.applePodcasts), .action(.applePodcasts, .search)])),
            ("Apple Podcasts with the Shortcut: Get the Shortcut, then Search", .applePodcasts, true,
             rows(.applePodcasts, shortcut: true, help: [.steps(.applePodcasts), .action(.applePodcasts, .shortcut),
                                                        .action(.applePodcasts, .search)])),
            ("Spotify, the last app: its help is the last rows", .spotify, false,
             rows(.spotify, help: [.steps(.spotify), .action(.spotify, .search)])),
            ("Overcast: help with no action", .overcast, false, rows(.overcast, help: [.steps(.overcast)])),
            ("Pocket Casts, the first app", .pocketCasts, false, rows(.pocketCasts, help: [.steps(.pocketCasts)])),
            ("Another App: help with no action", .other, true, rows(.other, help: [.steps(.other)])),
        ]
        for c in cases {
            XCTAssertEqual(ImportSourceApp.rows(selected: c.selected, shortcutAvailable: c.shortcut), c.expected, c.why)
        }
        // Whatever is chosen: the apps keep their order, every row is distinct (they are the list's identities), and there is
        // exactly one steps row, belonging to the chosen app and directly after its row.
        for selected in ImportSourceApp.allCases {
            for shortcut in [false, true] {
                let drawn = ImportSourceApp.rows(selected: selected, shortcutAvailable: shortcut)
                XCTAssertEqual(drawn.compactMap { if case .app(let app) = $0 { app } else { nil } }, order, "\(selected)")
                XCTAssertEqual(Set(drawn).count, drawn.count, "\(selected): a repeated row")
                let steps = drawn.enumerated().filter { if case .steps = $0.element { true } else { false } }
                XCTAssertEqual(steps.count, 1, "\(selected): one choice, one help")
                if let help = steps.first {
                    XCTAssertEqual(help.element, .steps(selected))
                    XCTAssertEqual(drawn[help.offset - 1], .app(selected), "\(selected): the help is not under its row")
                }
            }
        }
    }

    /// The paste box now leads the screen for everyone, so it has to hold at the largest text size: side by side, a squeezed
    /// "Find Podcasts" wraps between its characters. At the accessibility sizes Paste and Find Podcasts stack.
    func test_pasteRow_stacksAtAccessibilitySizes() throws {
        let body = try memberText("private var pasteBox: some View {")
        XCTAssertTrue(body.contains("dynamicTypeSize.isAccessibilitySize"), "the paste row never checks the text size")
        XCTAssertTrue(body.contains("VStackLayout"), "the paste row has no stacked layout for the accessibility sizes")
    }

    func test_theShortcutButton_isHiddenUntilItsLinkExists() {
        XCTAssertNil(ImportShortcut.url, "set it once the Shortcut is published")
    }

    /// The sheet already shows the title as its navigation title; only onboarding, which has no bar, needs it in the list.
    func test_theListTitle_isShownOnlyWhenOnboardingHostsTheScreenInline() {
        XCTAssertTrue(ImportSourceView.showsListTitle(for: .onboarding))
        XCTAssertFalse(ImportSourceView.showsListTitle(for: .sheet))
    }

    /// A review in which every row failed used to have no action at all, though each show that couldn't be added must get
    /// its reason and an action, and Try Again must work offline. With nothing ticked and
    /// some rows that couldn't be added, the main button is Continue, and it goes on to Can't Add. It waits for the checks
    /// (a row still checking may yet be addable), while Add keeps today's rule: enabled while checking.
    func test_primaryButton_isAddWhenShowsAreTicked_andContinueWhenOnlyCantAddRowsRemain() {
        func add(_ count: Int) -> ImportReviewView.PrimaryButton {
            .init(label: ImportStrings.addButton(count: count), isEnabled: count > 0)
        }
        let cont = ImportStrings.continueToCantAdd
        let cases: [(name: String, selected: Int, checking: Bool, cantAdd: Int, expected: ImportReviewView.PrimaryButton)] = [
            ("ticked, all checked", 3, false, 0, add(3)),
            ("ticked, still checking: Add may be tapped", 3, true, 0, add(3)),
            ("ticked, with Can't Add rows too", 3, false, 2, add(3)),
            ("one ticked, still checking, Can't Add rows too", 1, true, 2, add(1)),
            ("nothing ticked, nothing failed (every row In library)", 0, false, 0, add(0)),
            ("nothing ticked, still checking, nothing failed", 0, true, 0, add(0)),
            ("every row failed, checks done", 0, false, 4, .init(label: cont, isEnabled: true)),
            ("nothing ticked, Can't Add rows, checks done", 0, false, 1, .init(label: cont, isEnabled: true)),
            ("failed so far, others still checking: Continue waits", 0, true, 4, .init(label: cont, isEnabled: false)),
        ]
        for c in cases {
            XCTAssertEqual(ImportReviewView.primaryButton(selectedCount: c.selected, isChecking: c.checking, cantAddCount: c.cantAdd),
                           c.expected, c.name)
        }
        XCTAssertEqual(ImportStrings.continueToCantAdd, "Continue")
    }

    func test_smallImports_stayUncluttered() {
        XCTAssertFalse(ImportReviewView.showsSelectionControls(rowCount: 1))
        XCTAssertTrue(ImportReviewView.showsSelectionControls(rowCount: 2))
        XCTAssertFalse(ImportReviewView.showsSearch(rowCount: 10))
        XCTAssertTrue(ImportReviewView.showsSearch(rowCount: 11))
    }
}
