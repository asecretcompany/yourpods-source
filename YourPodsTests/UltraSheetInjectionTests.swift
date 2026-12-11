import XCTest

/// On macOS a `.sheet` is a separate window that inherits no environment, custom keys included (`AppEnvironmentModifier.swift`;
/// `EpisodeDetailSheet` re-injects `\.transcriptPresentation` and `\.macUnlockSheetHost` into its own child sheets for the same
/// reason). The Ultra results read the optional keys `\.ultraStore` and `\.ultraRun`, so every presenter of the episode
/// sheet reads both in its own scope and seeds them on the sheet; one that does not leaves the Mac sheet dark with nothing to say so.
///
/// Source scans, in the shape of `EpisodeDetailSheetEnvironmentParityTests`, whose chain parser they reuse. Planted sources prove each
/// scan can fail. The hosts of the run banner are covered the same way: a sheet that presents `PlayerView` seeds `\.ultraRun`.
@MainActor
final class UltraSheetInjectionTests: XCTestCase {

    /// Every file that presents `EpisodeDetailSheet(` (the parity test's list). The scan below must find exactly these.
    static let episodeSheetPresenters = [
        "YourPods/YourPods/Views/AllRecentEpisodesView.swift",
        "YourPods/YourPods/Views/Components/AddEditNoteSheet.swift",
        "YourPods/YourPods/Views/Components/NowPlayingBar.swift",
        "YourPods/YourPods/Views/ContentView.swift",
        "YourPods/YourPods/Views/DownloadsView.swift",
        "YourPods/YourPods/Views/Home/EpisodePreviewSection.swift",
        "YourPods/YourPods/Views/Home/RecentlyUpdatedSection.swift",
        "YourPods/YourPods/Views/LibraryEpisodeListView.swift",
        "YourPods/YourPods/Views/LibraryView.swift",
        "YourPods/YourPods/Views/PodcastDetailView.swift",
        "YourPods/YourPods/Views/QueueView.swift",
        "YourPods/YourPods/Views/Ultra/UltraPageView.swift",
    ]

    /// Files that present `PlayerView(` in a sheet or cover, or draw it as the content of a hidden destination's sheet.
    static let playerViewHosts = [
        "YourPods/YourPods/Views/Components/NowPlayingBar.swift",
        "YourPods/YourPods/Views/ContentView.swift",
    ]

    static let contentView = "YourPods/YourPods/Views/ContentView.swift"
    static let seedStore = ".environment(\\.ultraStore,ultraStore)"
    static let seedRun = ".environment(\\.ultraRun,ultraRun)"
    static let readStore = "@Environment(\\.ultraStore)privatevarultraStore"
    static let readRun = "@Environment(\\.ultraRun)privatevarultraRun"

    // MARK: Reading the source

    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: repoRoot().appendingPathComponent(path), encoding: .utf8)
    }

    private static func flat(_ text: String) -> String { text.filter { !$0.isWhitespace } }

    /// Code only (comments and string text blanked), whitespace removed.
    private static func code(_ source: String) -> String {
        String(SourceScanning.masked(source)).filter { !$0.isWhitespace }
    }

    /// Every production file that calls `name(` at an identifier boundary, other than `skipping`.
    private static func callers(of name: String, skipping: String) throws -> [String] {
        let root = repoRoot().appendingPathComponent("YourPods/YourPods")
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { throw CocoaError(.fileReadUnknown) }
        var found: [String] = []
        for case let url as URL in walker where url.pathExtension == "swift" && url.lastPathComponent != skipping {
            let text = try String(contentsOf: url, encoding: .utf8)
            let masked = SourceScanning.masked(text)
            for at in SourceScanning.indices(of: name + "(", in: masked) {
                if at > 0, SourceScanning.isIdentifier(masked[at - 1]) { continue }
                found.append(url.path.replacingOccurrences(of: repoRoot().path + "/", with: ""))
                break
            }
        }
        return found.sorted()
    }

    /// The chains of modifiers after each `marker(…)` call in `source`, whitespace removed.
    private static func chains(after marker: String, in source: String) throws -> [String] {
        try EpisodeDetailSheetEnvironmentParityTests.modifierChains(afterConstructorCall: marker + "(", in: source).map(flat)
    }

    /// The presenters' problems with `source`: what a presenter of `EpisodeDetailSheet(` leaves out. One sentence each.
    static func episodeSheetProblems(in source: String) throws -> [String] {
        let declarations = code(source)
        var out: [String] = []
        if !declarations.contains(readStore) { out.append("does not read @Environment(\\.ultraStore) in its own scope") }
        if !declarations.contains(readRun) { out.append("does not read @Environment(\\.ultraRun) in its own scope") }
        let found = try chains(after: "EpisodeDetailSheet", in: source)
        if found.isEmpty { out.append("presents no EpisodeDetailSheet( chain: the scan has nothing to check") }
        for (index, chain) in found.enumerated() {
            if !chain.contains(seedStore) { out.append("chain \(index + 1) does not seed \\.ultraStore") }
            if !chain.contains(seedRun) { out.append("chain \(index + 1) does not seed \\.ultraRun") }
        }
        return out
    }

    /// What a presenter of `PlayerView(` (the host of the run banner) leaves out: both keys, read and seeded on each chain. The player
    /// draws its banner from `\.ultraRun` and holds `\.ultraStore` only to pass it on to the sheets it presents, which on the
    /// Mac are windows that inherit nothing: a host that seeds only the run leaves those sheets dark.
    static func playerViewProblems(in source: String) throws -> [String] {
        var out: [String] = []
        let declarations = code(source)
        if !declarations.contains(readStore) { out.append("does not read @Environment(\\.ultraStore) in its own scope") }
        if !declarations.contains(readRun) { out.append("does not read @Environment(\\.ultraRun) in its own scope") }
        for (index, chain) in try chains(after: "PlayerView", in: source).enumerated() {
            if !chain.contains(seedStore) { out.append("PlayerView( chain \(index + 1) does not seed \\.ultraStore") }
            if !chain.contains(seedRun) { out.append("PlayerView( chain \(index + 1) does not seed \\.ultraRun") }
        }
        return out
    }

    /// The sheets the player and the mini player present that show or lead to the episode page (Up Next draws episode rows, the note
    /// editor opens an episode's page): each chain seeds both keys, and the presenter reads both in its own scope.
    static let playerSheetPresenters: [(path: String, sheets: [String])] = [
        ("YourPods/YourPods/Views/PlayerView.swift", ["QueueView", "AddEditNoteSheet"]),
        ("YourPods/YourPods/Views/Components/NowPlayingBar.swift", ["AddEditNoteSheet"]),
    ]

    /// What a presenter of `sheets` leaves out. One sentence each.
    static func playerSheetProblems(in source: String, sheets: [String]) throws -> [String] {
        var out: [String] = []
        let declarations = code(source)
        if !declarations.contains(readStore) { out.append("does not read @Environment(\\.ultraStore) in its own scope") }
        if !declarations.contains(readRun) { out.append("does not read @Environment(\\.ultraRun) in its own scope") }
        // Comments blanked first: a comment line between two modifiers (Up Next's sits right after `QueueView()`) ends the chain walk.
        let uncommented = String(SourceScanning.masked(source, keepStrings: true))
        for sheet in sheets {
            let found = try chains(after: sheet, in: uncommented)
            if found.isEmpty { out.append("presents no \(sheet)( chain: the scan has nothing to check") }
            for (index, chain) in found.enumerated() {
                if !chain.contains(seedStore) { out.append("\(sheet)( chain \(index + 1) does not seed \\.ultraStore") }
                if !chain.contains(seedRun) { out.append("\(sheet)( chain \(index + 1) does not seed \\.ultraRun") }
            }
        }
        return out
    }

    /// The hidden-destination sheet of `ContentView` hosts Queue, Library and the player: it seeds both keys for what it presents.
    static func modalProblems(in source: String) -> [String] {
        let lines = source.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.contains(".sheet(item: $nav.modalDestination)") }) else {
            return ["the modalDestination sheet was not found"]
        }
        let window = flat(lines[start..<min(start + 28, lines.count)].joined(separator: "\n"))
        var out: [String] = []
        if !window.contains(seedStore) { out.append("the modalDestination sheet does not seed \\.ultraStore") }
        if !window.contains(seedRun) { out.append("the modalDestination sheet does not seed \\.ultraRun") }
        return out
    }

    static let settingsView = "YourPods/YourPods/Views/SettingsView.swift"

    /// Settings presents `ProfileSelectionView` in a sheet. From there `AboutSyncView` pushes `DataTransparencyView`, which draws the
    /// Ultra disclosure rows for every active YourPods account, with or without Ultra (it reads `EntitlementStore`), and reads
    /// `\.ultraStore` for the ratings row, drawn only for an account with Ultra on while the ratings switch is open
    /// (`DataTransparencyView.ultraDisclosure`). On the Mac that sheet is a window that inherits nothing, so Settings
    /// reads the key in its own scope and seeds it on that sheet. The Topics section is drawn in
    /// Settings itself, which the Settings scene seeds (`SceneEnvironmentParityTests` holds the scene to the main window's keys).
    static func settingsProblems(in source: String) throws -> [String] {
        var out: [String] = []
        if !code(source).contains(readStore) { out.append("does not read @Environment(\\.ultraStore) in its own scope") }
        // Comments kept out of the chain walk, as for the player's sheets: a comment line between two modifiers ends a chain.
        let uncommented = String(SourceScanning.masked(source, keepStrings: true))
        let found = try chains(after: "ProfileSelectionView", in: uncommented)
        if found.isEmpty { out.append("presents no ProfileSelectionView( chain: the scan has nothing to check") }
        for (index, chain) in found.enumerated() where !chain.contains(seedStore) {
            out.append("ProfileSelectionView( chain \(index + 1) does not seed \\.ultraStore")
        }
        return out
    }

    // MARK: The per-podcast settings sheet

    static let podcastSettingsSheet = "YourPods/YourPods/Views/Components/PodcastSettingsSheet.swift"
    static let podcastDetailView = "YourPods/YourPods/Views/PodcastDetailView.swift"
    /// The "Show Settings" route a tip uses (`podcastSettingsSheet(item:)`): the second presenter of the sheet.
    static let podcastSettingsRoute = "YourPods/YourPods/Tips/PodcastSettingsRoute.swift"

    /// `PodcastSettingsSheet` draws the Ultra section (the transcript and chapters pickers) only when `\.ultraStore` is enabled. It is a
    /// `.sheet`, so on the Mac it is a window that inherits nothing: its presenter reads the key in its own scope and seeds it on the
    /// sheet, and the sheet reads it from its own. One sentence per gap.
    static func podcastSettingsSheetProblems(presenter: String, sheet: String) throws -> [String] {
        var out: [String] = []
        if !code(sheet).contains(readStore) { out.append("the sheet does not read @Environment(\\.ultraStore) in its own scope") }
        if !code(presenter).contains(readStore) { out.append("the presenter does not read @Environment(\\.ultraStore) in its own scope") }
        // Comments kept out of the chain walk, as for the other presenters: a comment line between two modifiers ends a chain.
        let uncommented = String(SourceScanning.masked(presenter, keepStrings: true))
        let found = try chains(after: "PodcastSettingsSheet", in: uncommented)
        if found.isEmpty { out.append("presents no PodcastSettingsSheet( chain: the scan has nothing to check") }
        for (index, chain) in found.enumerated() where !chain.contains(seedStore) {
            out.append("PodcastSettingsSheet( chain \(index + 1) does not seed \\.ultraStore")
        }
        return out
    }

    // MARK: The data & privacy screen

    /// `DataTransparencyView` draws the Ultra disclosure rows for every active YourPods account, and its ratings row only when
    /// `\.ultraStore` says Ultra is on and the ratings switch is open; an App Store review reads it. Every route to it must carry the key. A route that opens its own sheet (a Mac sheet is a window that inherits nothing) reads the key in
    /// its own scope and seeds it on the screen; a route that pushes it inside a window the sheet above already seeded inherits.
    static let dataTransparencyPresenters = [
        "YourPods/YourPods/Views/AboutSyncView.swift",             // pushed inside the Settings profile sheet (settingsProblems above)
        "YourPods/YourPods/Views/MacUnlock/MacUnlockSheet.swift",  // pushed inside the unlock sheet (unlockSheetProblems below)
        "YourPods/YourPods/Views/SyncSetup/YourPodsAccountForm.swift",  // its own sheet
    ]

    static let accountForm = "YourPods/YourPods/Views/SyncSetup/YourPodsAccountForm.swift"
    static let unlockSheet = "YourPods/YourPods/Views/MacUnlock/MacUnlockSheet.swift"
    static let appRoot = "YourPods/YourPods/YourPodsApp.swift"

    /// A view that presents `DataTransparencyView(` in its own sheet: reads the key in its scope and seeds it on the screen.
    static func accountFormProblems(in source: String) throws -> [String] {
        var out: [String] = []
        if !code(source).contains(readStore) { out.append("does not read @Environment(\\.ultraStore) in its own scope") }
        let uncommented = String(SourceScanning.masked(source, keepStrings: true))
        let found = try chains(after: "DataTransparencyView", in: uncommented)
        if found.isEmpty { out.append("presents no DataTransparencyView( chain: the scan has nothing to check") }
        for (index, chain) in found.enumerated() where !chain.contains(seedStore) {
            out.append("DataTransparencyView( chain \(index + 1) does not seed \\.ultraStore")
        }
        return out
    }

    /// The unlock sheet is presented by `macUnlockSheet(context:…)`, a modifier that reads the key where it is applied and seeds it on the
    /// sheet's content, because the sheet is a Mac window and its Data & Privacy push inherits only what the sheet carries.
    static func unlockSheetProblems(in source: String) throws -> [String] {
        var out: [String] = []
        if !code(source).contains(readStore) { out.append("does not read @Environment(\\.ultraStore) in its own scope") }
        let uncommented = String(SourceScanning.masked(source, keepStrings: true))
        let found = try chains(after: "MacUnlockSheet", in: uncommented)
        if found.isEmpty { out.append("presents no MacUnlockSheet( chain: the scan has nothing to check") }
        for (index, chain) in found.enumerated() where !chain.contains(seedStore) {
            out.append("MacUnlockSheet( chain \(index + 1) does not seed \\.ultraStore")
        }
        return out
    }

    /// The app root hands the unlock sheet the key: `.macUnlockSheet(context:…)` reads it from where it is applied, so each Mac scene seeds
    /// `\.ultraStore` AFTER (outside) its `.macUnlockSheet` call. The main window's chain seeds it before the Mac-only block too, which
    /// is outside the sheet's reach; this is the second seed.
    static func appRootUnlockProblems(in source: String) -> [String] {
        let scenes: [(context: String, from: String, to: String?)] = [
            ("mainWindow", "WindowGroup(id: \"main\") {", "Settings {"),
            ("settingsWindow", "Settings {", "Window(\"Transcript Search\""),
            ("transcriptSearchWindow", "Window(\"Transcript Search\"", "id: \"live-captions\") {"),
            ("liveCaptionsWindow", "id: \"live-captions\") {", nil),
        ]
        var out: [String] = []
        for scene in scenes {
            guard let start = source.range(of: scene.from) else { out.append("\(scene.context): the scene was not found"); continue }
            let end = scene.to.flatMap { source.range(of: $0, range: start.upperBound..<source.endIndex)?.lowerBound } ?? source.endIndex
            let text = flat(String(source[start.lowerBound..<end]))
            guard let sheet = text.range(of: ".macUnlockSheet(context:." + scene.context) else {
                out.append("\(scene.context): no .macUnlockSheet(context: .\(scene.context) call"); continue
            }
            if text.range(of: seedStore, range: sheet.upperBound..<text.endIndex) == nil {
                out.append("\(scene.context): no .environment(\\.ultraStore, ultraStore) after its .macUnlockSheet call")
            }
        }
        return out
    }

    // MARK: The unlock card inherits the sheet's own environment

    /// The `.sheet(`, `.fullScreenCover(` and `.popover(` calls of `masked` whose arguments, or trailing content closure, enclose the
    /// index `at`. Every presenter in the app writes `.sheet(isPresented: $x) { Content() }`, so the closure after the `)` is where the
    /// presented view lives: a scan of the parentheses alone would never see inside it.
    static func presentationsEnclosing(_ at: Int, in masked: [Character]) -> [String] {
        var found: [String] = []
        for marker in [".sheet(", ".fullScreenCover(", ".popover("] {
            for start in SourceScanning.indices(of: marker, in: masked) {
                let open = start + marker.count - 1
                guard var close = SourceScanning.matching(masked, open: open) else { continue }
                let next = SourceScanning.skipSpaces(masked, close + 1)
                if next < masked.count, masked[next] == "{", let end = SourceScanning.matching(masked, open: next) { close = end }
                if open < at, at < close { found.append(marker) }
            }
        }
        return found
    }

    /// A macOS sheet is a window that inherits no environment, so `EpisodeDetailSheet` re-injects into its own child sheets. The card
    /// is not in one of them: it sits in the sheet's body, so it sees what every presenter seeds (`\.ultraStore`, pinned above) and what
    /// the sheet itself reads (`SettingsManager`, pinned by `EpisodeDetailSheetEnvironmentParityTests`). Nothing needs re-injecting.
    /// If the card moves into a nested presentation, this fails before a Mac sheet goes dark.
    func test_theUnlockCard_isDrawnInTheSheetsOwnBody_notInsideANestedPresentation() throws {
        let sheet = try Self.source("YourPods/YourPods/Views/EpisodeDetailSheet.swift")
        let masked = SourceScanning.masked(sheet)
        let cards = SourceScanning.indices(of: "UltraUnlockCard(", in: masked)
        XCTAssertEqual(cards.count, 1, "the sheet draws the card in one place")
        XCTAssertEqual(Self.presentationsEnclosing(cards.first ?? 0, in: masked), [],
                       "the card is inside a nested presentation, which on the Mac is a window with no environment")

        let cardSource = try Self.source("YourPods/YourPods/Views/Ultra/UltraUnlockCard.swift")
        let card = String(SourceScanning.masked(cardSource))
        let reads = { (text: String) -> Set<String> in
            Set(text.matches(of: /@Environment\(\s*(\w+)\.self\s*\)/).map { String($0.1) })
        }
        XCTAssertEqual(reads(card), ["SettingsManager"], "the card's required environment objects")
        XCTAssertTrue(reads(card).isSubset(of: reads(String(masked))),
                      "the card reads an environment object the sheet does not, so a presenter that satisfies the sheet may not satisfy the card")
        XCTAssertTrue(Self.code(card).contains(Self.readStore), "the card reads the store by the optional key")
    }

    func test_scanner_findsACardPlacedInsideANestedPresentation() {
        let planted = SourceScanning.masked("""
        VStack { UltraUnlockCard(subject: s) }
        .sheet(isPresented: $show) { UltraUnlockCard(subject: s) }
        """)
        let cards = SourceScanning.indices(of: "UltraUnlockCard(", in: planted)
        XCTAssertEqual(cards.count, 2)
        XCTAssertEqual(Self.presentationsEnclosing(cards[0], in: planted), [])
        XCTAssertEqual(Self.presentationsEnclosing(cards[1], in: planted), [".sheet("])
    }

    // MARK: The repo

    func test_theScan_findsExactlyTheKnownPresenters() throws {
        XCTAssertEqual(try Self.callers(of: "EpisodeDetailSheet", skipping: "EpisodeDetailSheet.swift"), Self.episodeSheetPresenters,
                       "a presenter was added or removed: update the list deliberately, and seed both keys in the new one")
        XCTAssertEqual(try Self.callers(of: "PlayerView", skipping: "PlayerView.swift"), Self.playerViewHosts,
                       "a host of PlayerView (the run banner) was added or removed: it must seed \\.ultraRun")
    }

    func test_everyPresenterOfTheEpisodeSheet_readsAndSeedsBothKeys() throws {
        for path in Self.episodeSheetPresenters {
            XCTAssertEqual(try Self.episodeSheetProblems(in: Self.source(path)), [], path)
        }
    }

    func test_everyPlayerViewHost_seedsTheRunKey() throws {
        for path in Self.playerViewHosts where path != Self.contentView {
            XCTAssertEqual(try Self.playerViewProblems(in: Self.source(path)), [], path)
        }
    }

    func test_thePlayers_seedBothKeysOnTheSheetsThatLeadToAnEpisodePage() throws {
        for row in Self.playerSheetPresenters {
            XCTAssertEqual(try Self.playerSheetProblems(in: Self.source(row.path), sheets: row.sheets), [], row.path)
        }
    }

    func test_theHiddenDestinationSheet_seedsBothKeys() throws {
        let source = try Self.source(Self.contentView)
        XCTAssertEqual(Self.modalProblems(in: source), [])
        XCTAssertTrue(Self.code(source).contains(Self.readRun), "ContentView reads \\.ultraRun in its own scope")
    }

    func test_settingsView_seedsTheStoreOnTheSheetThatLeadsToTheDataTransparencyScreen() throws {
        // The reach that makes the seed matter, so a moved screen fails here instead of leaving a dead seed behind.
        XCTAssertTrue(Self.code(try Self.source("YourPods/YourPods/Views/ProfileSelectionView.swift")).contains("AboutSyncView("),
                      "the profile sheet no longer links to AboutSyncView: re-trace the path to DataTransparencyView")
        XCTAssertTrue(Self.code(try Self.source("YourPods/YourPods/Views/AboutSyncView.swift")).contains("DataTransparencyView("),
                      "AboutSyncView no longer links to DataTransparencyView: re-trace the path")
        XCTAssertTrue(Self.code(try Self.source("YourPods/YourPods/Views/DataTransparencyView.swift")).contains("@Environment(\\.ultraStore)privatevarultraStore"),
                      "DataTransparencyView reads the optional key for its ratings row")
        XCTAssertEqual(try Self.settingsProblems(in: Self.source(Self.settingsView)), [])
    }

    func test_thePodcastSettingsSheet_isSeededWithTheStoreKey() throws {
        XCTAssertEqual(try Self.callers(of: "PodcastSettingsSheet", skipping: "PodcastSettingsSheet.swift"),
                       [Self.podcastSettingsRoute, Self.podcastDetailView],
                       "a presenter of PodcastSettingsSheet was added or removed: update the list deliberately, and seed the key in the new one")
        for presenter in [Self.podcastDetailView, Self.podcastSettingsRoute] {
            XCTAssertEqual(try Self.podcastSettingsSheetProblems(presenter: Self.source(presenter),
                                                                 sheet: Self.source(Self.podcastSettingsSheet)), [], presenter)
        }
    }

    func test_everyRouteToTheDataAndPrivacyScreen_carriesTheStoreKey() throws {
        XCTAssertEqual(try Self.callers(of: "DataTransparencyView", skipping: "DataTransparencyView.swift"), Self.dataTransparencyPresenters,
                       "a route to DataTransparencyView was added or removed: update the list deliberately, and give the new one the key")
        XCTAssertEqual(try Self.accountFormProblems(in: Self.source(Self.accountForm)), [], Self.accountForm)
        XCTAssertEqual(try Self.unlockSheetProblems(in: Self.source(Self.unlockSheet)), [], Self.unlockSheet)
        XCTAssertEqual(Self.appRootUnlockProblems(in: try Self.source(Self.appRoot)), [], Self.appRoot)
    }

    // MARK: The thumbs under the chapter list

    /// `chains(after:)` (`EpisodeDetailSheetEnvironmentParityTests.modifierChains`) stops at a trailing closure, and every
    /// `ChapterListSheet(…) { chapter in … }` has one. So a chapter sheet is checked over the code from its call to the next `.sheet(`
    /// (or the end of the file), the fixed-window way `modalProblems` checks the modal sheet. The shared parser is not changed.
    private static func windows(after marker: String, in code: String) -> [String] {
        var out: [String] = []
        var start = code.startIndex
        while let call = code.range(of: marker + "(", range: start..<code.endIndex) {
            let end = code.range(of: ".sheet(", range: call.upperBound..<code.endIndex)?.lowerBound ?? code.endIndex
            out.append(String(code[call.lowerBound..<end]))
            start = call.upperBound
        }
        return out
    }

    /// Every chapter list that can show Ultra's chapters is handed its thumbs and seeded with the book, on its own chain
    /// (on the Mac each is a window that inherits nothing). The episode sheet reads its own store; the three players read the chapter
    /// coordinator and never name the store (`UltraSurfaceWiringTests`), with `source == .ultra` at the call as the caveat has it.
    static let chapterRatingPresenters: [(path: String, argument: String, seed: String)] = [
        ("YourPods/YourPods/Views/EpisodeDetailSheet.swift",
         "ultraRating:shown.isUltra?ultraStore?.ratingTarget(for:subject,kind:.chapters).map{UltraRatingRow(target:$0,shownLanguage:translation.showsTranslation&&!translation.chapterTitleOverlay.isEmpty?translation.target:nil)}:nil",
         ".environment(\\.ultraVotes,ultraStore?.voteBook)"),
        ("YourPods/YourPods/Views/PlayerView.swift",
         "ultraRating:chapterCoordinator.source==.ultra?chapterCoordinator.ultraRatingTarget.map{UltraRatingRow(target:$0,shownLanguage:nil)}:nil",
         ".environment(\\.ultraVotes,chapterCoordinator.ultraVoteBook)"),
        ("YourPods/YourPods/Views/Components/NowPlayingBar.swift",
         "ultraRating:chapterCoordinator.source==.ultra?chapterCoordinator.ultraRatingTarget.map{UltraRatingRow(target:$0,shownLanguage:nil)}:nil",
         ".environment(\\.ultraVotes,chapterCoordinator.ultraVoteBook)"),
        ("YourPods/YourPods/Views/Home/NowPlayingSection.swift",
         "ultraRating:chapterCoordinator.source==.ultra?chapterCoordinator.ultraRatingTarget.map{UltraRatingRow(target:$0,shownLanguage:nil)}:nil",
         ".environment(\\.ultraVotes,chapterCoordinator.ultraVoteBook)"),
    ]

    func test_everyChapterList_isHandedItsThumbs_andSeededWithTheBook() throws {
        var problems: [String] = []
        for presenter in Self.chapterRatingPresenters {
            let found = Self.windows(after: "ChapterListSheet", in: Self.code(try Self.source(presenter.path)))
            if found.count != 1 { problems.append("\(presenter.path): \(found.count) ChapterListSheet( calls, expected 1") }
            for window in found {
                if !window.contains(presenter.argument) { problems.append("\(presenter.path): the chapter list is not handed its thumbs") }
                if !window.contains(presenter.seed) { problems.append("\(presenter.path): the chapter sheet's chain does not seed \\.ultraVotes") }
            }
        }
        XCTAssertEqual(problems, [])
        let sheet = Self.code(try Self.source("YourPods/YourPods/Views/Components/ChapterListSheet.swift"))
        XCTAssertTrue(sheet.contains("varultraCaveat:UltraCaveatView?=nilvarultraRating:UltraRatingRow?=nil"), "declared right after the caveat")
        XCTAssertTrue(sheet.contains("ifletultraCaveat{ultraCaveat.listRowSeparator(.hidden)}ifletultraRating{ultraRating.listRowSeparator(.hidden)}"),
                      "drawn right after the caveat")
    }

    // MARK: Planted source (the scans can fail)

    func test_scanner_flagsADataAndPrivacyRouteThatLeavesTheKeyOut() throws {
        let form = """
        struct Form: View {
            @Environment(\\.ultraStore) private var ultraStore
            var body: some View {
                .sheet(isPresented: $show) {
                    NavigationStack {
                        DataTransparencyView()
                            // A sheet sits over the mini player.
                            .environment(\\.miniPlayerHeight, 0)
                            .environment(\\.ultraStore, ultraStore)
                            #if os(macOS)
                            .frame(minWidth: 480)
                            #endif
                    }
                }
            }
        }
        """
        XCTAssertEqual(try Self.accountFormProblems(in: form), [], "the control: a seed under a comment line, before the #if, counts")
        let rows: [(name: String, source: String, mentions: String)] = [
            ("no seed", form.replacingOccurrences(of: ".environment(\\.ultraStore, ultraStore)", with: ""), "does not seed"),
            ("a seed that is only a comment", form.replacingOccurrences(of: ".environment(\\.ultraStore, ultraStore)", with: "// .environment(\\.ultraStore, ultraStore)"), "does not seed"),
            ("the key not read", form.replacingOccurrences(of: "    @Environment(\\.ultraStore) private var ultraStore\n", with: ""), "read @Environment(\\.ultraStore)"),
            ("the screen gone", form.replacingOccurrences(of: "DataTransparencyView()", with: "Other()"), "presents no DataTransparencyView("),
        ]
        for row in rows {
            let found = try Self.accountFormProblems(in: row.source)
            XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
        }

        let modifier = """
        private struct Presentation: ViewModifier {
            @Environment(\\.ultraStore) private var ultraStore
            func body(content: Content) -> some View {
                content.sheet(isPresented: binding) {
                    MacUnlockSheet(purchases: purchases, onUnlocked: { done() })
                        .environment(\\.ultraStore, ultraStore)
                }
            }
        }
        """
        XCTAssertEqual(try Self.unlockSheetProblems(in: modifier), [])
        let unlockRows: [(name: String, source: String, mentions: String)] = [
            ("no seed on the sheet", modifier.replacingOccurrences(of: "                .environment(\\.ultraStore, ultraStore)\n", with: ""), "does not seed"),
            ("the key not read", modifier.replacingOccurrences(of: "    @Environment(\\.ultraStore) private var ultraStore\n", with: ""), "read @Environment(\\.ultraStore)"),
            ("the sheet gone", modifier.replacingOccurrences(of: "MacUnlockSheet(", with: "Other("), "presents no MacUnlockSheet("),
        ]
        for row in unlockRows {
            let found = try Self.unlockSheetProblems(in: row.source)
            XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
        }

        func app(mainSeedAfter: Bool, settingsSeedAfter: Bool = true) -> String {
            """
            var body: some Scene {
                WindowGroup(id: "main") {
                    ContentView()
                        .environment(\\.ultraStore, ultraStore)
                        .macUnlockSheet(context: .mainWindow, presenter: p, purchases: q)
            \(mainSeedAfter ? "            .environment(\\.ultraStore, ultraStore)" : "")
                }
                Settings {
                    MacSettingsWindow()
                        .macUnlockSheet(context: .settingsWindow, presenter: p, purchases: q)
            \(settingsSeedAfter ? "            .environment(\\.ultraStore, ultraStore)" : "")
                }
                Window("Transcript Search", id: "transcript-search") {
                    Search()
                        .macUnlockSheet(context: .transcriptSearchWindow, presenter: p, purchases: q)
                        .environment(\\.ultraStore, ultraStore)
                }
                Window(Text("x"), id: "live-captions") {
                    Captions()
                        .macUnlockSheet(context: .liveCaptionsWindow, presenter: p, purchases: q)
                        .environment(\\.ultraStore, ultraStore)
                }
            }
            """
        }
        XCTAssertEqual(Self.appRootUnlockProblems(in: app(mainSeedAfter: true)), [], "the control")
        XCTAssertEqual(Self.appRootUnlockProblems(in: app(mainSeedAfter: false)).count, 1,
                       "the main window's seed BEFORE the sheet call is outside its reach: that is the bug this row exists for")
        XCTAssertEqual(Self.appRootUnlockProblems(in: app(mainSeedAfter: true, settingsSeedAfter: false)).count, 1)
        XCTAssertEqual(Self.appRootUnlockProblems(in: "struct V {}").count, 4, "a moved scene is reported, not passed")
    }

    func test_scanner_flagsAPresenterThatLeavesAKeyOut() throws {
        let good = """
        struct V: View {
            @Environment(\\.ultraStore) private var ultraStore
            @Environment(\\.ultraRun) private var ultraRun
            var body: some View {
                .sheet(item: $item) { item in
                    EpisodeDetailSheet(episode: item.episode)
                        .environment(playerManager)
                        .environment(\\.ultraStore, ultraStore)
                        .environment(\\.ultraRun, ultraRun)
                        .modelContext(modelContext)
                }
            }
        }
        """
        XCTAssertEqual(try Self.episodeSheetProblems(in: good), [], "the control: a presenter that seeds both is clean")
        let rows: [(name: String, source: String, mentions: String)] = [
            ("no store seed", good.replacingOccurrences(of: "                .environment(\\.ultraStore, ultraStore)\n", with: ""), "ultraStore"),
            ("no run seed", good.replacingOccurrences(of: "                .environment(\\.ultraRun, ultraRun)\n", with: ""), "ultraRun"),
            ("a key not read in its own scope", good.replacingOccurrences(of: "    @Environment(\\.ultraRun) private var ultraRun\n", with: ""), "read @Environment(\\.ultraRun)"),
            ("a seed that is only a comment", good.replacingOccurrences(of: "                .environment(\\.ultraRun, ultraRun)\n", with: "                // .environment(\\.ultraRun, ultraRun)\n"), "ultraRun"),
            ("the second chain of two", good + "\nstruct W: View {\n  @Environment(\\.ultraStore) private var ultraStore\n  @Environment(\\.ultraRun) private var ultraRun\n  var body: some View { EpisodeDetailSheet(episode: e).environment(playerManager) }\n}\n", "chain 2"),
        ]
        for row in rows {
            let found = try Self.episodeSheetProblems(in: row.source)
            XCTAssertFalse(found.isEmpty, row.name)
            XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
        }
    }

    func test_scanner_flagsASettingsViewThatLeavesTheStoreOffItsProfileSheet() throws {
        let good = """
        struct SettingsView: View {
            @Environment(\\.ultraStore) private var ultraStore
            var body: some View {
                Form { Text("x") }
                    .sheet(isPresented: $showProfileSelection) {
                        ProfileSelectionView()
                            .environment(settings)
                            // A macOS sheet inherits nothing.
                            .environment(\\.ultraStore, ultraStore)
                    }
            }
        }
        """
        XCTAssertEqual(try Self.settingsProblems(in: good), [], "the control: a seed under a comment line still counts")
        let rows: [(name: String, source: String, mentions: String)] = [
            ("no seed", good.replacingOccurrences(of: "            .environment(\\.ultraStore, ultraStore)\n", with: ""), "does not seed"),
            ("a seed that is only a comment",
             good.replacingOccurrences(of: "            .environment(\\.ultraStore, ultraStore)", with: "            // .environment(\\.ultraStore, ultraStore)"), "does not seed"),
            ("the key not read", good.replacingOccurrences(of: "    @Environment(\\.ultraStore) private var ultraStore\n", with: ""), "read @Environment(\\.ultraStore)"),
            ("the sheet gone", good.replacingOccurrences(of: "ProfileSelectionView()", with: "Other()"), "presents no ProfileSelectionView("),
        ]
        for row in rows {
            let found = try Self.settingsProblems(in: row.source)
            XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
        }
    }

    func test_scanner_flagsAPodcastSettingsPresenterThatLeavesTheKeyOut() throws {
        let sheet = """
        struct PodcastSettingsSheet: View {
            @Environment(\\.ultraStore) private var ultraStore
            var body: some View { Form { if ultraStore?.isEnabled == true { UltraPodcastSettingsSection(settings: $s) } } }
        }
        """
        func presenter(read: Bool = true, chain: String) -> String {
            """
            struct PodcastDetailView: View {
                \(read ? "@Environment(\\.ultraStore) private var ultraStore" : "")
                var body: some View {
                    List { Text("x") }
                        .sheet(isPresented: $showSettings) {
                            \(chain)
                        }
                }
            }
            """
        }
        let seed = ".environment(\\.ultraStore, ultraStore)"
        let good = presenter(chain: "PodcastSettingsSheet(podcast: podcast)\n// A macOS sheet inherits nothing.\n\(seed)")
        XCTAssertEqual(try Self.podcastSettingsSheetProblems(presenter: good, sheet: sheet), [], "the control: a seed under a comment line counts")
        XCTAssertEqual(try Self.podcastSettingsSheetProblems(presenter: presenter(chain: "PodcastSettingsSheet(podcast: podcast)\(seed)"), sheet: sheet),
                       [], "the control: the one-line form counts too")
        let rows: [(name: String, presenter: String, sheet: String, mentions: String)] = [
            ("no seed", presenter(chain: "PodcastSettingsSheet(podcast: podcast)"), sheet, "does not seed"),
            ("a seed that is only a comment", presenter(chain: "PodcastSettingsSheet(podcast: podcast)\n// \(seed)"), sheet, "does not seed"),
            ("another key seeded",
             presenter(chain: "PodcastSettingsSheet(podcast: podcast).environment(\\.ultraRun, ultraRun)"), sheet, "does not seed"),
            ("the presenter does not read the key", presenter(read: false, chain: "PodcastSettingsSheet(podcast: podcast)\(seed)"), sheet,
             "presenter does not read"),
            ("the sheet does not read the key", good, sheet.replacingOccurrences(of: "    @Environment(\\.ultraStore) private var ultraStore\n", with: ""),
             "sheet does not read"),
            ("the sheet gone", presenter(chain: "Other()\(seed)"), sheet, "presents no PodcastSettingsSheet("),
        ]
        for row in rows {
            let found = try Self.podcastSettingsSheetProblems(presenter: row.presenter, sheet: row.sheet)
            XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
        }
        XCTAssertNotEqual(rows[4].sheet, sheet, "the planted edit applied")
    }

    func test_scanner_flagsAPlayerViewHostAndAModalSheetThatLeaveAKeyOut() throws {
        let host = """
        struct V: View {
            @Environment(\\.ultraStore) private var ultraStore
            @Environment(\\.ultraRun) private var ultraRun
            var body: some View {
                .sheet(isPresented: $show) {
                    PlayerView()
                        .environment(playerManager)
                        .environment(\\.ultraStore, ultraStore)
                        .environment(\\.ultraRun, ultraRun)
                }
            }
        }
        """
        XCTAssertEqual(try Self.playerViewProblems(in: host), [])
        let rows: [(name: String, source: String, mentions: String)] = [
            ("no run seed", host.replacingOccurrences(of: "                .environment(\\.ultraRun, ultraRun)\n", with: ""), "ultraRun"),
            ("no store seed", host.replacingOccurrences(of: "                .environment(\\.ultraStore, ultraStore)\n", with: ""), "ultraStore"),
            ("run not read", host.replacingOccurrences(of: "    @Environment(\\.ultraRun) private var ultraRun\n", with: ""), "read @Environment(\\.ultraRun)"),
            ("store not read", host.replacingOccurrences(of: "    @Environment(\\.ultraStore) private var ultraStore\n", with: ""), "read @Environment(\\.ultraStore)"),
        ]
        for row in rows {
            let found = try Self.playerViewProblems(in: row.source)
            XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
        }

        /// A presenter of Up Next and of the note editor, each seeding the keys it is told to.
        func presenter(queue: [String] = ["store", "run"], note: [String] = ["store", "run"], hasQueue: Bool = true) -> String {
            func seeds(_ keys: [String]) -> String {
                keys.map { "                .environment(\\.ultra\($0.capitalized), ultra\($0.capitalized))" }.joined(separator: "\n")
            }
            return """
            struct V: View {
                @Environment(\\.ultraStore) private var ultraStore
                @Environment(\\.ultraRun) private var ultraRun
                var body: some View {
                    .sheet(isPresented: $a) {
                        \(hasQueue ? "QueueView()" : "Other()")
                            .downloadNetworkPrompt()
                            .environment(playerManager)
            \(seeds(queue))
                    }
                    .sheet(isPresented: $b) {
                        AddEditNoteSheet(episodeUrl: u)
                            .environment(podcastManager)
            \(seeds(note))
                    }
                }
            }
            """
        }
        let both = ["QueueView", "AddEditNoteSheet"]
        XCTAssertEqual(try Self.playerSheetProblems(in: presenter(), sheets: both), [])
        XCTAssertEqual(try Self.playerSheetProblems(in: presenter().replacingOccurrences(of: "QueueView()\n", with: "QueueView()\n// a comment\n"), sheets: both), [],
                       "a comment line inside the chain (Up Next has one) does not end it")
        let sheetRows: [(name: String, source: String, mentions: String)] = [
            ("Up Next without the store", presenter(queue: ["run"]), "QueueView( chain 1 does not seed \\.ultraStore"),
            ("Up Next without the run", presenter(queue: ["store"]), "QueueView( chain 1 does not seed \\.ultraRun"),
            ("the note editor without the store", presenter(note: ["run"]), "AddEditNoteSheet( chain 1 does not seed \\.ultraStore"),
            ("the note editor without the run", presenter(note: ["store"]), "AddEditNoteSheet( chain 1 does not seed \\.ultraRun"),
            ("a sheet that is gone", presenter(hasQueue: false), "presents no QueueView("),
        ]
        for row in sheetRows {
            let found = try Self.playerSheetProblems(in: row.source, sheets: both)
            XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
        }

        let modal = """
        .sheet(item: $nav.modalDestination) { destination in
            content(destination)
                .environment(settingsManager)
                .environment(\\.ultraStore, ultraStore)
                .environment(\\.ultraRun, ultraRun)
        }
        """
        XCTAssertEqual(Self.modalProblems(in: modal), [])
        XCTAssertEqual(Self.modalProblems(in: modal.replacingOccurrences(of: "        .environment(\\.ultraStore, ultraStore)\n", with: "")).count, 1)
        XCTAssertEqual(Self.modalProblems(in: "struct V {}").count, 1, "a moved sheet is reported, not passed")
    }
}
