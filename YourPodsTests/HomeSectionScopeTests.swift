import XCTest
@testable import YourPods

/// This bug class (a parent re-invalidated by its children's reads) has no
/// local failure mode. Each extracted section is correct in isolation; the
/// regression arrives only through the PARENT's
/// dependency set, when `HomeView` reads a property one of its children also
/// reads. So this is a source-level guard on `HomeView.swift` itself — the only
/// place the invariant is observable.
///
/// Limitation: this is a text scan, so it constrains the obvious spelling only.
/// A read split across lines (`podcastManager\n    .subscriptions`) or reached
/// through a computed property is invisible to it. It is a guard, not a proof.
final class HomeSectionScopeTests: XCTestCase {

    private func homeViewSource() throws -> String {
        // The test bundle runs from DerivedData, so walk up to the repo from
        // this file's compile-time path rather than from the bundle.
        let thisFile = URL(fileURLWithPath: #filePath)
        let repo = thisFile.deletingLastPathComponent().deletingLastPathComponent()
        let path = repo.appendingPathComponent("YourPods/YourPods/Views/HomeView.swift")
        return try String(contentsOf: path, encoding: .utf8)
    }

    /// The text of `struct HomeView: View { ... }` alone, brace-matched from
    /// its opening brace to the matching close.
    ///
    /// `HomeView.swift` also keeps `SyncErrorBanner` and
    /// `MiniPlayerBottomInset` — deliberately — and the
    /// latter reads `playerManager.currentEpisodeGuid` in its OWN `body`,
    /// which is precisely why that read is safe (its own doc comment says
    /// so): it is a separate `ViewModifier`, a separate tracked scope, not
    /// part of `HomeView.body`'s. A whole-file `.contains(...)` scan cannot
    /// tell those two cases apart and flags the safe one — brace-matching to
    /// just the `HomeView` type is what actually mirrors the invariant this
    /// class exists to guard: "`body` and every `@ViewBuilder` method IT
    /// calls", not every type that happens to share the file.
    ///
    /// Unlike `HomeViewLayoutTests`' brace matcher, this one does not strip
    /// `//` comments before counting braces, so a stray `{`/`}` inside a
    /// string literal or a comment would perturb where the scope is judged to
    /// end. That is exact today — `HomeView.swift` carries no such brace —
    /// and is the same accepted gap `HomeViewLayoutTests` documents for its
    /// own (comment-stripped) brace match, which this mirrors.
    private func homeViewTypeScope(_ source: String) throws -> String {
        guard let marker = source.range(of: "struct HomeView: View {") else {
            throw HomeSectionScopeError.markerNotFound("struct HomeView: View {")
        }
        var depth = 1
        var index = marker.upperBound
        while depth > 0, index < source.endIndex {
            let ch = source[index]
            if ch == "{" { depth += 1 }
            if ch == "}" { depth -= 1 }
            index = source.index(after: index)
        }
        guard depth == 0 else { throw HomeSectionScopeError.unbalancedBraces }
        return String(source[marker.lowerBound..<index])
    }

    /// `HomeView` must not read the properties its sections read. Each of these
    /// invalidates at a rate that would make the whole screen re-evaluate:
    /// `subscriptions` on every feed refresh, `currentItem` and
    /// `currentEpisodeGuid` on every ~5s position tick, `activeDownloads` many
    /// times a second during a download.
    func test_homeView_doesNotReadHighChurnObservableProperties() throws {
        let source = try homeViewSource()
        XCTAssertTrue(source.contains("struct HomeView"),
                      "positive control: the scan must prove it read HomeView.swift, "
                      + "or six XCTAssertFalse checks below pass against the wrong file")
        let scope = try homeViewTypeScope(source)
        let banned = [
            "podcastManager.subscriptions",
            "playerManager.audioManager.currentItem",
            "playerManager.currentEpisodeGuid",
            "downloadManager.activeDownloads",
            "podcastManager.isRefreshing",
            "podcastManager.isSyncing"
        ]
        for property in banned {
            XCTAssertFalse(scope.contains(property),
                """
                HomeView.body reads `\(property)`, which belongs to a section's own \
                tracked scope. body and every @ViewBuilder method it calls are ONE \
                scope, so this re-invalidates the entire Home screen — the exact \
                shape of the original bug. Move the read into the section that needs it.
                """)
        }
    }

    /// The banners are the deliberate exception — they are pinned, not sections,
    /// and `lastSyncError` changes only when a sync fails.
    func test_homeView_stillRendersTheSyncErrorBanner() throws {
        XCTAssertTrue(try homeViewSource().contains("lastSyncError"))
    }

    /// `Dictionary(uniqueKeysWithValues:)` traps on a duplicate key, and
    /// `HomeView.groupNames` builds one from the stored group list on the
    /// default landing screen. Its twin, `HomeLayoutSettingsView.groupNames(from:)`,
    /// is already built with `uniquingKeysWith:` and has its own test
    /// (`test_groupNames_toleratesDuplicateGroupIDs_firstOccurrenceWins`); this
    /// keeps the two from drifting. `HomeView.groupNames` is private to a View
    /// struct XCTest cannot host, so the source is where the rule is observable.
    func test_homeView_doesNotBuildGroupNamesWithTheTrappingInitializer() throws {
        XCTAssertFalse(try homeViewSource().contains("uniqueKeysWithValues"),
                       "HomeView.groupNames must use Dictionary(_:uniquingKeysWith:), like its twin "
                       + "HomeLayoutSettingsView.groupNames(from:)")
    }

    /// The extracted sections must actually exist as their own types.
    func test_sectionsAreSeparateViewStructs() throws {
        let thisFile = URL(fileURLWithPath: #filePath)
        let repo = thisFile.deletingLastPathComponent().deletingLastPathComponent()
        for (file, type) in [("RecentlyUpdatedSection", "RecentlyUpdatedSection"),
                             ("QuickActionsSection", "QuickActionsSection"),
                             ("NowPlayingSection", "NowPlayingSection")] {
            let path = repo.appendingPathComponent("YourPods/YourPods/Views/Home/\(file).swift")
            let source = try String(contentsOf: path, encoding: .utf8)
            XCTAssertTrue(source.contains("struct \(type): View"),
                          "\(type) must be its own View struct, not a @ViewBuilder method")
        }
    }

    // MARK: - The Get started card

    /// The card is pinned like the banners, not a layout section: after the sync-error banner, before the user's sections. It takes
    /// no parameters and does its own reads, so `HomeView` reads nothing of the card's record.
    func test_homeView_drawsTheCardBetweenTheBannerAndTheSections() throws {
        let scope = try homeViewTypeScope(try homeViewSource())
        let banner = try XCTUnwrap(scope.range(of: "SyncErrorBanner("), "positive control: HomeView still draws the banner")
        let sections = try XCTUnwrap(scope.range(of: "ForEach(HomeSectionResolver.sections"),
                                     "positive control: HomeView still draws the layout sections")
        let card = scope.range(of: "GetStartedCard()")
        XCTAssertNotNil(card, "HomeView must draw GetStartedCard()")
        if let card {
            XCTAssertLessThan(banner.lowerBound, card.lowerBound, "the card sits after the sync-error banner")
            XCTAssertLessThan(card.lowerBound, sections.lowerBound, "the card sits before the layout sections")
        }
        XCTAssertFalse(scope.contains("getStarted"),
                       "HomeView must not read the card's record: the card reads it in its own tracked scope")
    }

    /// The card is a setup checklist. It must never re-evaluate on a playback tick, so it reads no playback state at all.
    func test_getStartedCard_readsNoPlaybackState() throws {
        let source = try sourceOfFile("YourPods/YourPods/Views/Home/GetStartedCard.swift")
        XCTAssertTrue(source.contains("struct GetStartedCard: View"), "positive control: the scan read the card's file")
        for token in ["playerManager", "audioManager", "currentItem", "currentPosition", "currentEpisodeGuid"] {
            XCTAssertFalse(source.contains(token), "GetStartedCard must not read playback state: found `\(token)`")
        }
    }

    /// The import sheet navigates from its own `onDismiss`, through state that lives in the presenting modifier. This pins where the
    /// modifier is attached: once, on `GetStartedCard.body` itself, with no condition in that body, so a row or branch that stops
    /// drawing can't take the presenter with it.
    func test_getStartedCard_presentsImportFromItsWholeBody_outsideEveryCondition() throws {
        let source = try sourceOfFile("YourPods/YourPods/Views/Home/GetStartedCard.swift")
        XCTAssertEqual(source.components(separatedBy: ".importSourceSheet(").count - 1, 1,
                       "the card presents the import sheet from exactly one place")
        let card = try XCTUnwrap(try viewTypes(in: source).first { $0.name == "GetStartedCard" }?.scope,
                                 "positive control: the file declares GetStartedCard")
        let bodyStart = try XCTUnwrap(card.range(of: "var body: some View {"), "positive control: the card has a body")
        var depth = 1
        var index = bodyStart.upperBound
        while depth > 0, index < card.endIndex {
            if card[index] == "{" { depth += 1 }
            if card[index] == "}" { depth -= 1 }
            index = card.index(after: index)
        }
        let body = card[bodyStart.upperBound..<index]
        XCTAssertTrue(body.contains(".importSourceSheet(isPresented: $showImport)"),
                      "the import sheet is attached in GetStartedCard.body itself")
        for conditional in ["if ", "switch ", "status"] {
            XCTAssertFalse(body.contains(conditional),
                           "GetStartedCard.body must attach the import sheet outside every condition: found `\(conditional)`")
        }
    }

    /// Home can be drawn in the hidden-destination sheet (its tab hidden, or reopened from Settings), where `go(to:)` would switch
    /// tabs behind the sheet and the tap would seem to do nothing. The card navigates the way `UltraHomeAllowanceSection` does.
    func test_getStartedCard_navigatesClosingTheModal() throws {
        let source = try sourceOfFile("YourPods/YourPods/Views/Home/GetStartedCard.swift")
        for call in ["navigationState.goClosingModal(to: .addPodcasts)", "navigationState.goClosingModal(to: .library)",
                     "navigationState.goClosingModal(to: .ultra)"] {
            XCTAssertTrue(source.contains(call), "GetStartedCard must navigate with `\(call)`")
        }
        for call in ["switchToAddPodcasts(", "switchToLibrary(", ".go(to:"] {
            XCTAssertFalse(source.contains(call), "GetStartedCard must not navigate with `\(call)`: it leaves a modal Home on top")
        }
    }

    /// VoiceOver reads the card's title once, as the header; the progress bar speaks only its value.
    func test_getStartedCard_speaksItsTitleOnce() throws {
        let source = try sourceOfFile("YourPods/YourPods/Views/Home/GetStartedCard.swift")
        XCTAssertEqual(source.components(separatedBy: "GetStartedCopy.cardTitle").count - 1, 1,
                       "the card title is drawn once, as the header, and not reused as the progress bar's label")
    }

    // MARK: - The same invariant, across every Home file

    /// The files this scan covers. `HomeView.swift` alone was the hole finding
    /// B fell through: `EpisodePreviewSection` performs the full-library scan in
    /// its own `body` — correctly — and then read `currentEpisodeGuid` and
    /// `queuedEpisodeGuids` from a `@ViewBuilder` method reached out of an eager
    /// `VStack`, i.e. the SAME tracked scope, so the 5s progress tick re-ran the
    /// scan. Nothing looked at that file.
    private static let scanRoots = [
        "YourPods/YourPods/Views/HomeView.swift",
        "YourPods/YourPods/Views/ContentView.swift",
        "YourPods/YourPods/Views/Home/EpisodePreviewSection.swift",
        "YourPods/YourPods/Views/Home/HomeSectionView.swift",
        "YourPods/YourPods/Views/Home/NowPlayingSection.swift",
        "YourPods/YourPods/Views/Home/QuickActionsSection.swift",
        "YourPods/YourPods/Views/Home/RecentlyUpdatedSection.swift",
        "YourPods/YourPods/Views/Home/UltraHomeAllowanceSection.swift",
        "YourPods/YourPods/Views/Home/GetStartedCard.swift",
        "YourPods/YourPods/Views/Home/WhatsNewCard.swift"
    ]

    /// A full-library scan: every subscription's episodes, flattened and
    /// filtered. Expensive in proportion to the library, and invalidated by
    /// every feed refresh.
    private static let expensiveReads = ["podcastManager.subscriptions"]

    /// Properties reassigned at playback- or download-tick frequency. The 5s
    /// progress timer reassigns `currentItem`, which is what
    /// `currentEpisodeGuid` and `queuedEpisodeGuids` both resolve to.
    private static let highChurnReads = [
        "playerManager.currentEpisodeGuid",
        "playerManager.queuedEpisodeGuids",
        "playerManager.audioManager.currentItem",
        "downloadManager.activeDownloads",
        "podcastManager.isRefreshing",
        "podcastManager.isSyncing"
    ]

    /// Types that trip the rule today and are deliberately left alone, with why.
    ///
    /// Recorded rather than fixed — `ContentView` was out of scope for the
    /// branch that added this guard. The second half of the test below asserts
    /// each entry STILL trips, so a fix cannot silently leave a stale exemption
    /// behind.
    private static let knownExceptions = [
        "ContentView": """
            Pre-existing, wider than the customizable-layout branch. `body` reads \
            `playerManager.currentEpisodeGuid` twice (the mini-player inset and the \
            mini-player itself) and reaches `podcastManager.subscriptions` from the \
            deep-link `.sheet(item:)` content closure and the \
            `knownPodcastFeedToOpen` `.onChange`. Both `subscriptions` reads are \
            inside closures rather than on the direct render path, which this text \
            scan cannot tell apart.
            """
    ]

    /// No single tracked scope may carry both a full-library scan and a
    /// tick-frequency read.
    ///
    /// This is the generalization of `test_homeView_doesNotReadHighChurnObservableProperties`.
    /// That one bans the high-churn properties outright, which is right for
    /// `HomeView` — a parent that renders other people's sections — but wrong
    /// for the sections themselves: `NowPlayingSection` must read `currentItem`,
    /// `QuickActionsSection` must read `isRefreshing`, and
    /// `RecentlyUpdatedSection` and `EpisodePreviewSection` must read
    /// `subscriptions`. What none of them may do is read BOTH, because that
    /// re-runs the library scan on every playback tick.
    func test_noViewScansTheLibraryInTheSameScopeAsATickFrequencyRead() throws {
        var examined = 0
        var tripped: [String: String] = [:]

        for root in Self.scanRoots {
            let source = try sourceOfFile(root)
            let types = try viewTypes(in: source)
            XCTAssertFalse(types.isEmpty, "\(root) declared no `: View` type — the scan root moved")
            for (name, scope) in types {
                examined += 1
                let render = Self.renderScope(scope)
                guard let expensive = Self.expensiveReads.first(where: { render.contains($0) }),
                      let churn = Self.highChurnReads.first(where: { render.contains($0) }) else { continue }
                tripped[name] = "\(root): reads `\(expensive)` and `\(churn)` in one scope"
            }
        }

        XCTAssertGreaterThanOrEqual(examined, 12,
                                    "only \(examined) View types examined — the walk is broken, and a broken walk reports nothing")

        for (name, detail) in tripped where Self.knownExceptions[name] == nil {
            XCTFail("""
                \(name) — \(detail).
                `body` and every @ViewBuilder method it calls are ONE tracked \
                Observation scope, so the tick-frequency read re-runs the \
                full-library scan on every tick. Move the high-churn read into \
                the row/leaf View that needs it.
                """)
        }
        for (name, why) in Self.knownExceptions {
            XCTAssertNotNil(tripped[name], """
                \(name) is listed as a known exception but no longer trips the rule. \
                Delete the entry — a stale exemption hides the next real one. \
                It was recorded as: \(why)
                """)
        }
    }

    // MARK: - Scanner

    private func sourceOfFile(_ repoRelativePath: String) throws -> String {
        let thisFile = URL(fileURLWithPath: #filePath)
        let repo = thisFile.deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: repo.appendingPathComponent(repoRelativePath), encoding: .utf8)
    }

    /// Every `struct …: View { … }` in a file, brace-matched, by name.
    ///
    /// Same accepted gap as `homeViewTypeScope`: braces inside string literals
    /// or comments are counted. Exact for these files today.
    private func viewTypes(in source: String) throws -> [(name: String, scope: String)] {
        var result: [(String, String)] = []
        var cursor = source.startIndex
        while let marker = source.range(of: ": View {", range: cursor..<source.endIndex) {
            var start = marker.lowerBound
            while start > source.startIndex {
                let previous = source.index(before: start)
                let character = source[previous]
                guard character.isLetter || character.isNumber || character == "_" else { break }
                start = previous
            }
            var depth = 1
            var index = marker.upperBound
            while depth > 0, index < source.endIndex {
                let character = source[index]
                if character == "{" { depth += 1 }
                if character == "}" { depth -= 1 }
                index = source.index(after: index)
            }
            guard depth == 0 else { throw HomeSectionScopeError.unbalancedBraces }
            result.append((String(source[start..<marker.lowerBound]), String(source[start..<index])))
            cursor = index
        }
        return result
    }

    /// A type's text with the body of every non-`@ViewBuilder` `func` removed.
    ///
    /// What is left is what actually runs during a body evaluation: `body`,
    /// every `@ViewBuilder` member, and every computed property (which is
    /// evaluated wherever it is read, so a read there counts).
    ///
    /// The exclusion is an assumption about THESE files, not a property of
    /// Swift: in all of them a plain `func` is an action handler invoked from a
    /// closure — at gesture time, long after body evaluation — which is exactly
    /// why `RecentlyUpdatedSection.markEpisodePlayed` may read
    /// `currentEpisodeGuid` while `EpisodePreviewSection.episodeRow` may not. A
    /// plain method called *from* `body` would be in scope and invisible here.
    /// Documented gap, same class as the brace-matching one above: this is a
    /// guard, not a proof.
    private static func renderScope(_ typeScope: String) -> String {
        var kept: [String] = []
        var sawViewBuilder = false
        var awaitingBrace = false
        var depth = 0
        var skipping = false

        for line in typeScope.components(separatedBy: "\n") {
            let opens = line.filter { $0 == "{" }.count
            let closes = line.filter { $0 == "}" }.count

            if skipping {
                depth += opens - closes
                if depth <= 0 { skipping = false }
                continue
            }
            if awaitingBrace {
                kept.append(line)
                if opens > 0 {
                    depth = opens - closes
                    awaitingBrace = false
                    skipping = depth > 0
                }
                continue
            }

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("@ViewBuilder") {
                sawViewBuilder = true
                kept.append(line)
                continue
            }
            if trimmed.contains("func "), !sawViewBuilder {
                kept.append(line)
                if opens > 0 {
                    depth = opens - closes
                    skipping = depth > 0
                } else {
                    awaitingBrace = true   // signature wrapped onto later lines
                }
                sawViewBuilder = false
                continue
            }
            if !trimmed.isEmpty, !trimmed.hasPrefix("//") { sawViewBuilder = false }
            kept.append(line)
        }
        return kept.joined(separator: "\n")
    }

    private enum HomeSectionScopeError: Error {
        case markerNotFound(String)
        case unbalancedBraces
    }
}
