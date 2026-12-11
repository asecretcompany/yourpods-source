import XCTest
@testable import YourPods

/// `NavigationState.go(to:)` is the routing funnel: every
/// programmatic entry point routes through it, so a request to a hidden
/// destination presents modally instead of dead-ending on a tab that isn't
/// drawn. Nothing in the type system stops a future call site from writing
/// `navigationState.selectedTab = someTab` directly instead — that compiles
/// fine and silently reintroduces exactly the dead-end the funnel fixed. Same
/// class of guard as `LibraryPendingFilterDrainGuardTests` /
/// `WidgetInteractivityGuardTests` / `EpisodeDetailSheetEnvironmentParityTests`:
/// a call-site rule no unit test can reach any other way, enforced against the
/// source text.
///
/// A repo-wide sweep for `selectedTab\s*=` outside `YourPodsTests`, taken
/// before the funnel existed, found exactly five production sites:
/// `NavigationState.swift:10` (the `init()` seed), `:27`, `:34`, `:41` (the
/// three entry points, now rewritten to call `go(to:)`), and
/// `SiriIntentHandler.swift:477` (also now rewritten). Now the only
/// direct assignments left are `NavigationState`'s own two initializer seeds
/// and the bodies of `go(to:)` / `publish(visibleDestinations:)` themselves —
/// that *is* NavigationState's routing, not a bypass of it.
///
/// **Known characteristics, deliberately not fixed.** The scanner reads source
/// text line by line, so two shapes still slip past it. Both were found by
/// adversarial break-testing after the declaration-stack rewrite closed the
/// original `static func` / multi-line-signature hole, and both require
/// cramming onto one physical line what Swift is normally written to put on
/// several:
///
/// 1. A bypass declaration sharing a line with an allowed site's closing brace
///    — `} static func forceSelect(…) { nav.selectedTab = tab }` — is
///    attributed to the allowed site it trails.
/// 2. A second, semicolon-joined assignment appended to a line that already
///    holds a legitimate one is never evaluated: the loop records at most one
///    assignment per line. This predates the rewrite.
///
/// Neither is reachable by ordinary formatting, and (2) requires editing an
/// existing allowed line rather than adding a declaration. Recorded rather than
/// closed so nobody reads a passing run as proof the rule is airtight — it is a
/// strong backstop against the mistakes people actually make, not a proof.
final class SelectedTabAssignmentGuardTests: XCTestCase {

    /// Where a direct `selectedTab = ` assignment is allowed to live: a file
    /// and the exact signature line of the enclosing declaration. Location by
    /// declaration, not by matching the assigned value — a content pattern
    /// loose enough to recognise "the RHS looks like routing" would just as
    /// easily wave through a new bypass that also happens to look routing-ish.
    private struct AllowedSite: Hashable {
        let file: String
        let enclosingDeclaration: String
    }

    private static let allowedSites: Set<AllowedSite> = [
        AllowedSite(file: navigationStateFile, enclosingDeclaration: "init() {"),
        AllowedSite(file: navigationStateFile,
                    enclosingDeclaration: "init(startPage: String, visible: [TabDestination]) {"),
        // `publish` no longer assigns `selectedTab` at all — it records the
        // decision in `pendingSelection` and this applies it on a later update
        // pass. Splitting the tab move out of the commit that rebuilds the tab
        // bar's children is the 26.9 `UINavigationBar layoutSubviews` crash fix;
        // see `NavigationStateDeferredSelectionTests`.
        AllowedSite(file: navigationStateFile,
                    enclosingDeclaration: "func applyPendingSelection() {"),
        AllowedSite(file: navigationStateFile, enclosingDeclaration: "func go(to destination: TabDestination) {"),
    ]

    private static let navigationStateFile = "YourPods/YourPods/State/NavigationState.swift"

    // MARK: - The real source

    func test_noProductionFile_assignsSelectedTab_outsideNavigationStatesOwnRouting() throws {
        let found = try Self.scanProductionSources()
        let violations = found.filter { !Self.allowedSites.contains($0.site) }
        XCTAssertTrue(
            violations.isEmpty,
            violations.map { "\($0.site.file): `\($0.lineText)` (in \($0.site.enclosingDeclaration)) — " +
                              "route through NavigationState.go(to:) instead of assigning selectedTab directly" }
                .joined(separator: "\n")
        )
    }

    // MARK: - Positive control

    /// A scan that finds zero direct assignments anywhere would make the
    /// assertion above pass vacuously no matter what the source actually does.
    /// Pin the exact sites this scan is expected to find, so a scan bug that
    /// silently stops matching is caught here rather than by nothing at all.
    ///
    /// Four *declarations*, four *assignment lines* — one each.
    ///
    /// It was five: `publish(visibleDestinations:)` assigned `selectedTab`
    /// twice, once when a modal destination became visible and once in the
    /// "moved off a hidden tab" fallback. Both are now `pendingSelection`
    /// writes, applied by the single assignment in `applyPendingSelection()`.
    func test_scan_findsExactlyTheFourAllowedRoutingSites() throws {
        let found = try Self.scanProductionSources()
        XCTAssertEqual(Set(found.map(\.site)), Self.allowedSites)
        XCTAssertEqual(found.count, 4,
                       "expected exactly 4 direct `selectedTab = ` assignment lines across the 4 allowed " +
                       "declarations in NavigationState's own routing")
    }

    // MARK: - Scanner self-checks (prove the detector can fail)

    func test_scanner_flagsADirectAssignment_outsideAnAllowedDeclaration() {
        let fixture = """
        struct SomeOtherView: View {
            func tapped() {
                navigationState.selectedTab = .library
            }
        }
        """
        let found = Self.assignments(in: fixture, file: "fixture.swift")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.site.enclosingDeclaration, "func tapped() {")
    }

    /// Comparisons, `$`-bindings and mere reads must never be mistaken for an
    /// assignment, or the guard above would flag half the codebase.
    func test_scanner_ignoresComparisonsAndBindingsAndReads() {
        let fixture = """
        struct SomeView: View {
            var body: some View {
                TabView(selection: $nav.selectedTab) {
                    if nav.selectedTab == .home { EmptyView() }
                    Text(nav.selectedTab.rawValue)
                }
            }
        }
        """
        XCTAssertTrue(Self.assignments(in: fixture, file: "fixture.swift").isEmpty)
    }

    // MARK: - Scanner self-checks: the gap a review found

    /// A review found the backward scan's declaration-prefix
    /// allowlist (`func `, `init(`, exactly `init() {`) doesn't include
    /// `static func` — the dominant convention in this module's sibling
    /// files (`NavLayout`, `LayoutReconciler`, `TabDestination`,
    /// `HomeSectionType`). A `static func` site must be attributed to its
    /// own signature, never silently misattributed to whatever declaration
    /// happens to precede it in the backward walk.
    func test_scanner_attributesViolation_toEnclosingStaticFunc() {
        let fixture = """
        struct SomeOtherView: View {
            static func tapped() {
                navigationState.selectedTab = .library
            }
        }
        """
        let found = Self.assignments(in: fixture, file: "fixture.swift")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.site.enclosingDeclaration, "static func tapped() {")
    }

    /// The same review found the backward scan can never match a signature
    /// whose parameter list spans multiple lines: the line carrying the
    /// body's opening `{` (`) {`) has none of the allowed prefixes either,
    /// so the scan walks straight past the real declaration.
    func test_scanner_attributesViolation_toEnclosingMultiLineSignature() {
        let fixture = """
        struct SomeOtherView: View {
            func tapped(
                with value: Int
            ) {
                navigationState.selectedTab = .library
            }
        }
        """
        let found = Self.assignments(in: fixture, file: "fixture.swift")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.site.enclosingDeclaration, "func tapped(")
    }

    /// The demonstrated exploit: a `static func` with a multi-line
    /// signature placed immediately after an allowed site. The old
    /// backward scan walks past both gaps at once and lands on the
    /// PRECEDING allowed declaration, silently waving the new assignment
    /// through as if it belonged there. This fixture mirrors
    /// NavigationState.swift's real shape — `go(to:)` followed by a
    /// hypothetical `forceSelect` bypass — so the assertion fails exactly
    /// the way the review's repro described, not just in the abstract.
    func test_scanner_doesNotMisattributeViolation_toAPrecedingAllowedLookingDeclaration() {
        let fixture = """
        final class FakeNavigationState {
            func go(to destination: TabDestination) {
                selectedTab = destination
            }

            static func forceSelect(
                _ nav: FakeNavigationState,
                tab: TabDestination
            ) {
                nav.selectedTab = tab
            }
        }
        """
        let found = Self.assignments(in: fixture, file: "fixture.swift")
        XCTAssertEqual(found.count, 2)
        guard found.count == 2 else { return }
        XCTAssertEqual(found[0].site.enclosingDeclaration, "func go(to destination: TabDestination) {")
        XCTAssertEqual(found[0].lineText, "selectedTab = destination")
        XCTAssertEqual(found[1].site.enclosingDeclaration, "static func forceSelect(",
                       "the forceSelect violation must not be attributed to the preceding go(to:) frame")
        XCTAssertEqual(found[1].lineText, "nav.selectedTab = tab")
    }

    // MARK: - Scanner

    private struct Assignment {
        let site: AllowedSite
        let lineText: String
    }

    /// Strips whole-line `//` (and `///`) comments before scanning, same idiom
    /// as `LibraryPendingFilterDrainGuardTests.codeOnly()` — without it a doc
    /// comment mentioning `selectedTab = ` in prose (this file's own header,
    /// for one) could be mistaken for a real assignment.
    private static func codeOnly(_ source: String) -> String {
        source
            .components(separatedBy: .newlines)
            .map { line -> String in
                guard let commentRange = line.range(of: "//") else { return line }
                // A `//` inside a string literal would be a false trim, but no
                // production source under scan puts `selectedTab` in one.
                return String(line[line.startIndex..<commentRange.lowerBound])
            }
            .joined(separator: "\n")
    }

    /// Finds every direct `selectedTab = ` assignment (never `==`) in `source`,
    /// paired with the signature line of its nearest enclosing `func`/`init`.
    private static func assignments(in rawSource: String, file: String) -> [Assignment] {
        let source = codeOnly(rawSource)
        let lines = source.components(separatedBy: .newlines)
        let enclosingDeclarations = Self.enclosingDeclarationByLine(lines)
        var results: [Assignment] = []

        for (index, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let range = Self.wordBoundaryRange(of: "selectedTab", in: line) else { continue }

            var cursor = range.upperBound
            while cursor < line.endIndex, line[cursor].isWhitespace { cursor = line.index(after: cursor) }
            guard cursor < line.endIndex, line[cursor] == "=" else { continue }
            let afterEquals = line.index(after: cursor)
            guard afterEquals >= line.endIndex || line[afterEquals] != "=" else { continue } // exclude `==`
            // Exclude `!=`, `>=`, `<=`: the char immediately before `=` (with no
            // intervening space, e.g. `selectedTab !=`) would only arise if
            // `selectedTab` itself ended in one of those — it doesn't.

            results.append(Assignment(site: AllowedSite(file: file, enclosingDeclaration: enclosingDeclarations[index]),
                                       lineText: line))
        }
        return results
    }

    /// Maps each source line to the signature line of its nearest enclosing
    /// `func`/`init`, via a forward pass tracking brace depth — a declaration
    /// stack — rather than scanning backward for a hardcoded set of literal
    /// line prefixes.
    ///
    /// Replaces an earlier backward scan that matched only
    /// `candidate.hasPrefix("func ") || candidate.hasPrefix("init(") ||
    /// candidate == "init() {"` on a *single* line ending in `{`. That missed
    /// `static func`, `private func`, `@MainActor func` — the dominant
    /// convention in this very module's sibling files (`NavLayout.swift`,
    /// `LayoutReconciler.swift`, `TabDestination.swift`,
    /// `HomeSectionType.swift`) — and could never match a signature whose
    /// parameter list spans multiple lines, since the line carrying the
    /// body's opening `{` (`) {`) has none of those prefixes either. Missing
    /// either doesn't fail loudly: the backward walk just keeps going and
    /// silently attributes the assignment to whatever declaration it hits
    /// next — which, if that's an allow-listed site like `go(to:)`, makes a
    /// real bypass pass the guard undetected. See
    /// `test_scanner_doesNotMisattributeViolation_toAPrecedingAllowedLookingDeclaration`.
    ///
    /// This pass instead opens a "frame" for a declaration once an unmatched
    /// `(` from a `func`/`init` signature returns to balance and a `{`
    /// follows immediately after (so `static func f(\n  x: Int\n) {` opens
    /// correctly, regardless of what modifiers preceded `func`), and closes
    /// it only when brace depth returns to the exact depth recorded when the
    /// frame opened — so a nested `switch`/`guard`/closure inside the body
    /// can never be mistaken for the declaration's own closing brace.
    private static func enclosingDeclarationByLine(_ lines: [String]) -> [String] {
        struct Frame { let signature: String; let bodyBraceDepth: Int }

        var stack: [Frame] = []
        var braceDepth = 0
        var result = [String](repeating: "<top level>", count: lines.count)

        // A signature currently being accumulated across lines — non-nil
        // only between its first line and the line whose `{` opens its
        // body. `pendingParenDepth` tracks only that signature's own
        // `(...)` parameter list, unrelated to `braceDepth`.
        var pendingSignature: String?
        var pendingStartBraceDepth = 0
        var pendingParenDepth = 0
        var pendingSawOpenParen = false

        for (index, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            result[index] = stack.last?.signature ?? "<top level>"

            if pendingSignature == nil, Self.startsFuncOrInitDeclaration(line) {
                pendingSignature = line
                pendingStartBraceDepth = braceDepth
                pendingParenDepth = 0
                pendingSawOpenParen = false
            }

            for char in line {
                if pendingSignature != nil {
                    if char == "(" {
                        pendingParenDepth += 1
                        pendingSawOpenParen = true
                    } else if char == ")" {
                        pendingParenDepth -= 1
                    } else if char == "{", pendingSawOpenParen, pendingParenDepth <= 0 {
                        stack.append(Frame(signature: pendingSignature!, bodyBraceDepth: braceDepth))
                        pendingSignature = nil
                    }
                }

                if char == "{" {
                    braceDepth += 1
                } else if char == "}" {
                    // A bodyless declaration (a protocol requirement, e.g.)
                    // whose enclosing scope is closing beneath where it
                    // started was never going to get a `{` of its own —
                    // abandon it rather than let it keep absorbing every
                    // line after, mis-paren-counting subsequent real
                    // declarations. Gated on `pendingParenDepth <= 0` so a
                    // closure literal inside a still-open parameter list
                    // (a default value) isn't mistaken for this.
                    if pendingSignature != nil, pendingParenDepth <= 0, braceDepth - 1 <= pendingStartBraceDepth {
                        pendingSignature = nil
                    }
                    braceDepth -= 1
                    if let top = stack.last, braceDepth == top.bodyBraceDepth {
                        stack.removeLast()
                    }
                }
            }
        }
        return result
    }

    /// Whether `line` opens a `func`/`init` signature — independent of any
    /// modifiers (`static`, `private`, `fileprivate`, `public`, `override`,
    /// `mutating`, `class`, `@MainActor`, …) preceding the keyword, and of
    /// whether the parameter list closes on this same line. `codeOnly()` has
    /// already stripped comments, so a bare word match is enough: Swift has
    /// no other legal use of `func`/`init` as a keyword mid-declaration.
    private static func startsFuncOrInitDeclaration(_ line: String) -> Bool {
        for keyword in ["func", "init"] {
            guard let range = Self.wordBoundaryRange(of: keyword, in: line) else { continue }
            if line[range.upperBound...].contains("(") { return true }
        }
        return false
    }

    /// `range(of:)` at a word boundary: the char before and after the match
    /// (if any) must not be a letter, digit or underscore, so `mySelectedTabX`
    /// can't masquerade as `selectedTab`.
    private static func wordBoundaryRange(of needle: String, in line: String) -> Range<String.Index>? {
        var searchStart = line.startIndex
        while let range = line.range(of: needle, range: searchStart..<line.endIndex) {
            searchStart = range.upperBound
            if range.lowerBound > line.startIndex {
                let before = line[line.index(before: range.lowerBound)]
                if before.isLetter || before.isNumber || before == "_" { continue }
            }
            if range.upperBound < line.endIndex {
                let after = line[range.upperBound]
                if after.isLetter || after.isNumber || after == "_" { continue }
            }
            return range
        }
        return nil
    }

    /// Walks `YourPods/YourPods` — the app target, shared with `YourPodsMac` —
    /// for every `.swift` file's direct `selectedTab = ` assignments.
    /// `YourPodsTests` is never in scope: this is a production-sources rule.
    private static func scanProductionSources() throws -> [Assignment] {
        let root = repoRoot().appendingPathComponent("YourPods/YourPods")
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            throw SourceError.markerNotFound("YourPods/YourPods directory enumeration")
        }
        var found: [Assignment] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "swift" else { continue }
            guard let contents = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let repoRelative = url.path.replacingOccurrences(of: repoRoot().path + "/", with: "")
            found.append(contentsOf: Self.assignments(in: contents, file: repoRelative))
        }
        return found
    }

    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private enum SourceError: Error {
        case markerNotFound(String)
    }
}
