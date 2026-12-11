import XCTest
@testable import YourPods

/// `EpisodeDetailSheet` declares five `@Environment` dependencies besides
/// `\.dismiss` — `PlayerManager`, `PodcastManager`, `DownloadManager`,
/// `SettingsManager`, `NavigationState` — and every one of them is
/// non-optional, so a missing injection traps on first *access*, not on
/// presentation (the SwiftUI environment-trap crash class). "Tapped a card, the sheet
/// appeared" does not exercise it; tapping a navigation affordance *inside*
/// the sheet does.
///
/// A refactor extracted Home's presentation of `EpisodeDetailSheet` into
/// `RecentlyUpdatedSection` and silently dropped two of the six modifiers the
/// pre-extraction `HomeView.swift` site carried: `.environment(navigationState)`
/// and `.modelContext(modelContext)`. Every other presentation site in the app
/// still injects all six. This class pins parity going forward — in two
/// separate passes, because the two dropped modifiers aren't the same kind of
/// requirement:
///
/// 1. The five `@Environment` types above are *derived* from
///    `EpisodeDetailSheet`'s own declarations by parsing the file, not
///    hardcoded, so a seventh dependency added to the sheet is automatically
///    required at every call site without anyone remembering to update this
///    test.
/// 2. `.modelContext(modelContext)` gets its own, separately-justified check
///    (`test_everyPresentationSite_injectsModelContext`, below) because
///    `EpisodeDetailSheet` doesn't declare `@Environment(\.modelContext)` —
///    the derivation in (1) structurally cannot see it, and adding an unused
///    declaration to production code just so a test could derive it would be
///    backwards. See that test's doc comment for why it's worth guarding
///    despite nothing reading it today.
///
/// Known characteristic, not a defect: the modifier-chain scan matches
/// literal `.identifier(...)` syntax. A future refactor that consolidates
/// the six repeated modifiers into one shared helper would make every site
/// fail at once — a loud false positive, the right failure direction, but it
/// means this test needs an update (not a shrug) the day that lands.
@MainActor
final class EpisodeDetailSheetEnvironmentParityTests: XCTestCase {

    // MARK: - 1. The required set, derived from the sheet itself

    /// Positive control on the derivation: if `EpisodeDetailSheet`'s
    /// `@Environment` declarations ever change shape, this must fail loudly
    /// rather than silently start requiring nothing (or the wrong thing) at
    /// every call site below.
    func test_requiredEnvironmentTypes_matchesEpisodeDetailSheetsOwnDeclarations() throws {
        let types = try Self.requiredEnvironmentTypes()
        XCTAssertEqual(
            types,
            ["PlayerManager", "PodcastManager", "DownloadManager", "SettingsManager", "NavigationState"],
            "EpisodeDetailSheet's @Environment declarations changed shape — update this expectation " +
            "deliberately (this is the positive control for the derivation below, not busywork)"
        )
    }

    /// `@Environment(\.dismiss)` is supplied by the presentation machinery
    /// (`.sheet`), not by the caller, and must never be required of a
    /// presentation site.
    func test_requiredEnvironmentTypes_excludesDismiss() throws {
        let types = try Self.requiredEnvironmentTypes()
        XCTAssertFalse(types.contains("dismiss"))
        XCTAssertFalse(types.contains(where: { $0.lowercased().contains("dismiss") }))
    }

    // MARK: - 2. Every presentation site injects the required set

    /// Positive control on the site scan: a scan that (through a rename, a
    /// moved file, or a typo'd marker) finds zero sites would make every
    /// assertion below pass vacuously. 7 original sites
    /// (`LibraryEpisodeListView`, `PodcastDetailView`, `AllRecentEpisodesView`,
    /// `QueueView`, `ContentView`, `LibraryView`, `NowPlayingBar`), Home's
    /// `RecentlyUpdatedSection` and `EpisodePreviewSection`, and
    /// `DownloadsView`, and the note editor `AddEditNoteSheet` — 11 total before the Ultra page (12 now), counted by hand against
    /// `git grep -n "EpisodeDetailSheet(" -- 'YourPods/YourPods/**/*.swift'`.
    ///
    /// `DownloadsView` joined the set on 2026-08-31: its rows had no tap target
    /// at all before the rebuild, so it presented nothing. That is why this
    /// test failed rather than the parity tests below — a *new* site is
    /// invisible to them, since they iterate `expectedPresentationSites`
    /// rather than the scan. Adding the file here is what puts it under the
    /// environment check.
    ///
    /// `AddEditNoteSheet` joined in 26.10.0: a note's episode title, time
    /// and context rows open the episode page over the editor.
    ///
    /// `UltraPageView` joined in 26.10.1: a request row on the Ultra page opens its local episode.
    func test_theScan_findsExactlyTheKnownPresentationSites() throws {
        let found = try Self.discoverPresentationSites()
        XCTAssertEqual(
            found,
            Self.expectedPresentationSites,
            "the repo-wide scan for EpisodeDetailSheet( found a different site set than expected — " +
            "if a site was legitimately added or removed, update Self.expectedPresentationSites " +
            "deliberately"
        )
        XCTAssertEqual(
            found.count, 12,
            "expected exactly 12 EpisodeDetailSheet( presentation sites; found \(found.count) — " +
            "a scan that finds 0 would make every assertion below pass vacuously"
        )
    }

    /// The actual parity claim: every presentation site's `.sheet` modifier
    /// chain injects every one of `EpisodeDetailSheet`'s required environments.
    func test_everyPresentationSite_injectsEveryRequiredEnvironment() throws {
        let requiredTypes = try Self.requiredEnvironmentTypes()
        for site in Self.expectedPresentationSites {
            let source = try Self.source(at: site)
            let chains = try Self.modifierChains(afterConstructorCall: "EpisodeDetailSheet(", in: source)
            XCTAssertFalse(chains.isEmpty, "\(site): found no EpisodeDetailSheet( call to check")
            for chain in chains {
                let flattened = chain.filter { !$0.isWhitespace }
                for type in requiredTypes {
                    let candidates = Self.candidateIdentifiers(forType: type)
                    let injected = candidates.contains { flattened.contains(".environment(\($0))") }
                    XCTAssertTrue(
                        injected,
                        "\(site): EpisodeDetailSheet( is presented without injecting \(type) " +
                        "(looked for .environment(\(candidates.joined(separator: " or ")))) — " +
                        "EpisodeDetailSheet's own @Environment(\(type).self) is non-optional and " +
                        "traps on first access if absent"
                    )
                }
            }
        }
    }

    // MARK: - 3. Every presentation site also injects modelContext

    /// `.modelContext(modelContext)` cannot be part of the derived set above:
    /// `EpisodeDetailSheet` never declares `@Environment(\.modelContext)`, so
    /// there is no `@Environment(<Type>.self)` line for `requiredEnvironmentTypes()`
    /// to find — the derivation structurally cannot see this dependency. It
    /// gets its own check instead, over the same 8 discovered sites.
    ///
    /// The failure mode this guards is different in *kind* from the five
    /// derived environments, not just in mechanism. `navigationState` is a
    /// declared non-optional read that traps on first access when absent
    /// (the SwiftUI environment-trap crash class) — that immediacy is why it's required.
    /// `modelContext` is read by nothing in this subtree today (confirmed:
    /// zero references to `modelContext` or `@Query` in
    /// `EpisodeDetailSheet.swift`, or in `ChapterListSheet`/`TranscriptListSheet`,
    /// the two sheets it presents downstream), so omitting it cannot crash
    /// anything right now. The reason to guard it anyway is quieter: the
    /// moment any descendant of `EpisodeDetailSheet` gains a `@Query`, a site
    /// missing `.modelContext(modelContext)` silently binds that query to the
    /// *ambient* model context instead of the one the presenter held — a
    /// silent data bug, not a crash, and much harder to notice than a trap.
    /// Do not "fix" this by adding an unused `@Environment(\.modelContext)`
    /// to `EpisodeDetailSheet` just so (1) above can see it.
    func test_everyPresentationSite_injectsModelContext() throws {
        for site in Self.expectedPresentationSites {
            let source = try Self.source(at: site)
            let chains = try Self.modifierChains(afterConstructorCall: "EpisodeDetailSheet(", in: source)
            XCTAssertFalse(chains.isEmpty, "\(site): found no EpisodeDetailSheet( call to check")
            for chain in chains {
                XCTAssertTrue(
                    Self.injectsModelContext(chain),
                    "\(site): EpisodeDetailSheet( is presented without .modelContext(modelContext) " +
                    "— harmless today (nothing in EpisodeDetailSheet's subtree reads @Query), but " +
                    "the first descendant that gains one will silently bind it to the ambient model " +
                    "context instead of the presenter's"
                )
            }
        }
    }

    /// Positive control for the check above, in the same spirit as
    /// `test_requiredEnvironmentTypes_excludesDismiss`: a modifier chain that
    /// omits `.modelContext(modelContext)` must be detected as omitting it,
    /// or `test_everyPresentationSite_injectsModelContext` would pass
    /// vacuously no matter what a site actually does.
    func test_injectsModelContext_reportsAChainThatOmitsIt() {
        let withoutModelContext = "EpisodeDetailSheet(episode: item.episode).environment(playerManager)"
        XCTAssertFalse(Self.injectsModelContext(withoutModelContext))
        let withModelContext = withoutModelContext + ".modelContext(modelContext)"
        XCTAssertTrue(Self.injectsModelContext(withModelContext))
    }

    private static func injectsModelContext(_ chain: String) -> Bool {
        chain.filter { !$0.isWhitespace }.contains(".modelContext(modelContext)")
    }

    // MARK: - Deriving the required set

    /// Parses `EpisodeDetailSheet.swift` for `@Environment(<Type>.self)`
    /// declarations, in source order. Key-path environments are excluded
    /// automatically: their parenthesized content starts with `\` rather than
    /// naming a type, so it never matches the `<Type>.self` shape this looks
    /// for. Nothing here special-cases any key path by name — the exclusion
    /// falls out of the pattern itself.
    ///
    /// `@Environment(\.dismiss)` is excluded correctly and for the right
    /// reason: it's supplied by the presentation machinery (`.sheet`), not by
    /// the caller, so it must never be required of a site.
    ///
    /// `@Environment(\.modelContext)` is a *different* case, and it is not
    /// "supplied by the presentation machinery" the way `dismiss` is —
    /// `EpisodeDetailSheet` simply never declares it, so there's nothing here
    /// for this parse to see, let alone exclude. Every one of the 8
    /// presentation sites explicitly re-injects `.modelContext(modelContext)`
    /// today, the opposite of auto-supplied. It's checked by its own,
    /// separately-justified assertion — see `test_everyPresentationSite_injectsModelContext`
    /// below — not folded into this derived set.
    private static func requiredEnvironmentTypes() throws -> [String] {
        let source = try Self.source(at: "YourPods/YourPods/Views/EpisodeDetailSheet.swift")
        var types: [String] = []
        for rawLine in source.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("@Environment("),
                  let openParen = line.range(of: "@Environment("),
                  let closeParen = line.range(of: ")", range: openParen.upperBound..<line.endIndex)
            else { continue }
            let inner = line[openParen.upperBound..<closeParen.lowerBound]
            guard inner.hasSuffix(".self"), !inner.hasPrefix("\\") else { continue }
            types.append(String(inner.dropLast(".self".count)))
        }
        guard !types.isEmpty else {
            throw SourceError.markerNotFound("@Environment(<Type>.self) in EpisodeDetailSheet.swift")
        }
        return types
    }

    /// Candidate call-site identifiers for a manager type: the type's own
    /// lowerCamelCase spelling (`SettingsManager` → `settingsManager`), and —
    /// because `NowPlayingBar` names its local `SettingsManager` property
    /// `settings` rather than `settingsManager` — the same spelling with a
    /// trailing "Manager" stripped (`settings`). `NavigationState` has no
    /// "Manager" suffix, so it gets one candidate.
    private static func candidateIdentifiers(forType type: String) -> [String] {
        let camel = type.prefix(1).lowercased() + type.dropFirst()
        guard type.hasSuffix("Manager") else { return [camel] }
        let stripped = String(type.dropLast("Manager".count))
        let strippedCamel = stripped.prefix(1).lowercased() + stripped.dropFirst()
        return [camel, strippedCamel]
    }

    // MARK: - Finding presentation sites

    /// Every `EpisodeDetailSheet(` presentation site as of this writing,
    /// used both as the cross-check for the scan above and as the list the
    /// parity assertion iterates. Kept separate from the scan (rather than
    /// only ever trusting the scan's own output) so a scan bug that silently
    /// drops a site is still caught by the count/set mismatch, not just by a
    /// vacuous pass.
    private static let expectedPresentationSites: [String] = [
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

    /// Walks `YourPods/YourPods` looking for every `.swift` file whose
    /// contents call `EpisodeDetailSheet(` at an identifier boundary (so a
    /// hypothetical `FooEpisodeDetailSheet(` cannot masquerade as a real
    /// call), excluding `EpisodeDetailSheet.swift` itself (its own
    /// declaration is not a call).
    private static func discoverPresentationSites() throws -> [String] {
        let root = repoRoot().appendingPathComponent("YourPods/YourPods")
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            throw SourceError.markerNotFound("YourPods/YourPods directory enumeration")
        }
        var sites: [String] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "swift", url.lastPathComponent != "EpisodeDetailSheet.swift" else { continue }
            guard let contents = try? String(contentsOf: url, encoding: .utf8) else { continue }
            guard Self.callsConstructor("EpisodeDetailSheet(", in: contents) else { continue }
            let repoRelative = url.path.replacingOccurrences(of: repoRoot().path + "/", with: "")
            sites.append(repoRelative)
        }
        return sites.sorted()
    }

    private static func callsConstructor(_ marker: String, in source: String) -> Bool {
        var searchStart = source.startIndex
        while let range = source.range(of: marker, range: searchStart..<source.endIndex) {
            searchStart = range.upperBound
            if range.lowerBound > source.startIndex {
                let previous = source[source.index(before: range.lowerBound)]
                if previous.isLetter || previous.isNumber || previous == "_" { continue }
            }
            return true
        }
        return false
    }

    /// From each identifier-boundary match of `marker`, balances the
    /// constructor call's own parens, then walks forward consuming
    /// `.identifier(...)` modifier calls — across newlines or chained on one
    /// line, matching either formatting style actually used at these sites —
    /// until the next non-whitespace character isn't `.`. Returns the full
    /// text (constructor call + every chained modifier) for each occurrence.
    static func modifierChains(afterConstructorCall marker: String, in source: String) throws -> [String] {
        var chains: [String] = []
        var searchStart = source.startIndex
        while let range = source.range(of: marker, range: searchStart..<source.endIndex) {
            searchStart = range.upperBound
            if range.lowerBound > source.startIndex {
                let previous = source[source.index(before: range.lowerBound)]
                if previous.isLetter || previous.isNumber || previous == "_" { continue }
            }

            var depth = 1
            var index = range.upperBound
            while depth > 0, index < source.endIndex {
                let ch = source[index]
                if ch == "(" { depth += 1 }
                if ch == ")" { depth -= 1 }
                index = source.index(after: index)
            }
            guard depth == 0 else { throw SourceError.unbalancedBraces }

            var cursor = index
            var chainEnd = index
            while true {
                while cursor < source.endIndex, source[cursor].isWhitespace {
                    cursor = source.index(after: cursor)
                }
                guard cursor < source.endIndex, source[cursor] == "." else { break }
                var i = source.index(after: cursor)
                while i < source.endIndex, source[i].isLetter || source[i].isNumber || source[i] == "_" {
                    i = source.index(after: i)
                }
                guard i < source.endIndex, source[i] == "(" else { break }
                var d = 1
                var j = source.index(after: i)
                while d > 0, j < source.endIndex {
                    let ch = source[j]
                    if ch == "(" { d += 1 }
                    if ch == ")" { d -= 1 }
                    j = source.index(after: j)
                }
                guard d == 0 else { break }
                cursor = j
                chainEnd = j
            }
            chains.append(String(source[range.lowerBound..<chainEnd]))
        }
        return chains
    }

    // MARK: - Source access

    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func source(at repoRelativePath: String) throws -> String {
        try String(contentsOf: repoRoot().appendingPathComponent(repoRelativePath), encoding: .utf8)
    }

    private enum SourceError: Error {
        case markerNotFound(String)
        case unbalancedBraces
    }
}
