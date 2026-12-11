import XCTest

/// Guards the invariant behind "marking the playing episode played leaves a finished
/// episode loaded in the player".
///
/// `PodcastManager.markEpisodeAsPlayed(podcastUrl:episodeGuid:)` is a **data-layer**
/// update: it flips the row and syncs it, and does nothing to the transport. When the
/// episode being marked is the one currently loaded, the marking has to go through
/// `PlayerManager.markCurrentEpisodeAsPlayed()` instead, which marks it *and* advances
/// to the next Up Next episode (stopping only when Up Next is empty). That advance is
/// pinned by `PlayerManagerTests.test_markCurrentEpisodeAsPlayed_advancesToNextEpisode_whenPlaying`
/// and `…_stops_whenQueueEmpty`; what those tests cannot see is whether a given *call
/// site* actually routes there. `LibraryEpisodeListView`'s episode-menu "Mark as Played"
/// did not, which is what this guard was written for.
///
/// The call sites live in private methods of SwiftUI `View` structs, which XCTest cannot
/// invoke, so the invariant is enforced against the source text — the same approach
/// `WidgetInteractivityGuardTests` and `AVAssetSyncAccessGuardTests` take for call-site
/// rules that no unit test can reach.
///
/// **Invariant:** every `markEpisodeAsPlayed(` / `markEpisodeAsPlayedByGuid(` call in a
/// view (or in the watch-command switch in `YourPodsApp`) is reachable only from a branch
/// whose `if`/`else if` chain — its own, or an enclosing one up to the type declaration —
/// tests whether the episode is the current one.
final class MarkPlayedCurrentEpisodeGateTests: XCTestCase {

    // MARK: - Vocabulary

    /// Calls that perform a data-layer-only mark-played and therefore need a gate.
    /// `markCurrentEpisodeAsPlayed` deliberately does not match — it *is* the gated route.
    private static let markPlayedCalls = ["markEpisodeAsPlayed(", "markEpisodeAsPlayedByGuid("]

    /// Spellings of "is this the currently playing episode?". Three exist in the tree:
    /// the shared helper, its argument, and the inline `currentItem` comparison used by
    /// `QueueView` and the watch command handler.
    private static let gateTokens = ["shouldUsePlayerManager", "currentEpisodeGuid", "currentItem?.id =="]

    /// Call sites whose current-episode case is owned by a *sibling* function rather than
    /// by a local branch, so there is no local gate to find. Keyed by **file and enclosing
    /// function**: a bare function name would silently wave through an ungated call added
    /// to any identically-named function anywhere else under `Views/`.
    ///
    /// - (none today.) `QueueView.handleRemoveItem` used to be exempt here: its Remove & Mark as
    ///   Played case called the data-layer mark-played directly for an Up Next row. It now goes
    ///   through `PlayerManager.markQueuedEpisodeAsPlayed`, which keeps the row's audio URL for an
    ///   episode with no stored row (views-player-2), so the call site and its exemption are gone.
    ///   The currently-playing item is still routed by the caller to `handleRemoveCurrentItem`,
    ///   which holds the deliberate 2026-07-09 asymmetry (`.removeAndMarkPlayed` advances,
    ///   `.removeOnly` stops).
    ///
    /// Every entry is asserted to still match an ungated call site, so an exemption whose
    /// target is fixed or deleted fails loudly instead of quietly outliving its reason.
    private static let exemptCallSites: Set<String> = []

    // MARK: - Scanner

    private struct Violation: Equatable, CustomStringConvertible {
        let file: String
        let line: Int
        let enclosingFunction: String?
        /// Line-independent identity used to match exemptions, so an exemption survives
        /// the call site moving up or down its file but not moving to another one.
        var site: String { "\(file):\(enclosingFunction ?? "")" }
        var description: String {
            "\(file):\(line) in \(enclosingFunction.map { "\($0)()" } ?? "a closure")"
        }
    }

    /// Blank out string literals and comments, preserving length and newlines, so brace
    /// matching cannot be thrown by a `{` in a literal and a mention in a doc comment
    /// cannot be mistaken for a call.
    private func codeOnly(_ source: String) -> [Character] {
        var out: [Character] = []
        out.reserveCapacity(source.count)
        var mode = 0 // 0 code, 1 string, 2 line comment, 3 block comment
        var escaped = false
        let chars = Array(source)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            switch mode {
            case 0:
                if c == "\"" { mode = 1; out.append(" ") }
                else if c == "/", next == "/" { mode = 2; out.append(" ") }
                else if c == "/", next == "*" { mode = 3; out.append(" ") }
                else { out.append(c) }
            case 1:
                if escaped { escaped = false; out.append(" ") }
                else if c == "\\" { escaped = true; out.append(" ") }
                else if c == "\"" { mode = 0; out.append(" ") }
                else { out.append(c == "\n" ? "\n" : " ") }
            case 2:
                if c == "\n" { mode = 0; out.append("\n") } else { out.append(" ") }
            default:
                if c == "*", next == "/" { mode = 0; out.append(" "); out.append(" "); i += 2; continue }
                out.append(c == "\n" ? "\n" : " ")
            }
            i += 1
        }
        return out
    }

    /// Index of the `{` that opens the scope containing `index`, or nil at file level.
    private func enclosingOpenBrace(_ chars: [Character], before index: Int) -> Int? {
        var depth = 0
        var i = index - 1
        while i >= 0 {
            if chars[i] == "}" { depth += 1 }
            else if chars[i] == "{" {
                if depth == 0 { return i }
                depth -= 1
            }
            i -= 1
        }
        return nil
    }

    /// The statement that opens the scope whose `{` is at `braceIndex`: the text back to
    /// the start of that line, extended over earlier lines while parentheses are unbalanced
    /// so a multi-line condition (`} else if Helper.shouldUsePlayerManager(\n … \n) {`)
    /// is captured whole. Returns the text and the index it starts at.
    private func header(_ chars: [Character], openingAt braceIndex: Int) -> (text: String, start: Int) {
        var start = braceIndex
        while start > 0, chars[start - 1] != "\n" { start -= 1 }
        while start > 0 {
            let slice = chars[start...braceIndex]
            if slice.filter({ $0 == ")" }).count <= slice.filter({ $0 == "(" }).count { break }
            var prev = start - 1
            while prev > 0, chars[prev - 1] != "\n" { prev -= 1 }
            start = prev
        }
        return (String(chars[start...braceIndex]), start)
    }

    private func isTypeDeclaration(_ header: String) -> Bool {
        ["struct ", "class ", "extension ", "enum ", "protocol ", "actor "].contains { header.contains($0) }
    }

    private func functionName(in header: String) -> String? {
        guard let r = header.range(of: "func ") else { return nil }
        let rest = header[r.upperBound...]
        let name = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
        return name.isEmpty ? nil : String(name)
    }

    /// Walk out from a call: for each enclosing scope, read its opening statement and, when
    /// that statement is an `} else …` link, the rest of its `if`/`else if` chain. A gate
    /// token anywhere in that set means the call is reachable only for a non-current episode.
    /// The walk stops at the type declaration, so a gate in an unrelated method of the same
    /// type can never satisfy a call site in another one.
    private func gateSearch(_ chars: [Character], from callIndex: Int) -> (gated: Bool, enclosingFunction: String?) {
        var enclosingFunction: String?
        var scope = enclosingOpenBrace(chars, before: callIndex)
        while let scopeBrace = scope {
            var link: Int? = scopeBrace
            while let linkBrace = link {
                let h = header(chars, openingAt: linkBrace)
                if enclosingFunction == nil { enclosingFunction = functionName(in: h.text) }
                if Self.gateTokens.contains(where: { h.text.contains($0) }) {
                    return (true, enclosingFunction)
                }
                if isTypeDeclaration(h.text) { return (false, enclosingFunction) }
                let trimmed = h.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("}") else { break }
                let closeIndex = h.start + (h.text.distance(from: h.text.startIndex,
                                                            to: h.text.firstIndex(of: "}")!))
                link = enclosingOpenBrace(chars, before: closeIndex)
            }
            scope = enclosingOpenBrace(chars, before: scopeBrace)
        }
        return (false, enclosingFunction)
    }

    /// Every data-layer mark-played call in `source` that no current-episode gate protects.
    private func ungatedCallSites(in source: String, file: String) -> [Violation] {
        let chars = codeOnly(source)
        let text = String(chars)
        var found: [Violation] = []
        for call in Self.markPlayedCalls {
            var cursor = text.startIndex
            while let range = text.range(of: call, range: cursor..<text.endIndex) {
                cursor = range.upperBound
                let index = text.distance(from: text.startIndex, to: range.lowerBound)
                let result = gateSearch(chars, from: index)
                if !result.gated {
                    let line = chars[0..<index].filter { $0 == "\n" }.count + 1
                    found.append(Violation(file: file, line: line, enclosingFunction: result.enclosingFunction))
                }
            }
        }
        return found.sorted { ($0.file, $0.line) < ($1.file, $1.line) }
    }

    private func totalCallSites(in source: String) -> Int {
        let text = String(codeOnly(source))
        return Self.markPlayedCalls.reduce(0) { total, call in
            var count = 0
            var cursor = text.startIndex
            while let r = text.range(of: call, range: cursor..<text.endIndex) {
                count += 1
                cursor = r.upperBound
            }
            return total + count
        }
    }

    // MARK: - Scanner self-checks (prove the detector can fail)

    /// One table over the four shapes that exist in the tree, so the detector is pinned
    /// against both directions: the ungated shape must be reported, the three gated
    /// spellings must not be.
    func test_scanner_reportsUngatedShapeOnly() {
        /// The shape `LibraryEpisodeListView` shipped: an `isPlayed` toggle with no
        /// current-episode test anywhere in the chain.
        let ungated = """
        struct LibraryEpisodeListView: View {
            private func handleMenuAction(_ action: EpisodeMenuAction, for episode: Episode) {
                switch action {
                case .markPlayed:
                    if let podcastUrl = episode.podcastUrl {
                        if episode.isPlayed {
                            podcastManager.markEpisodeAsUnplayed(podcastUrl: podcastUrl, episodeGuid: episode.guid)
                        } else {
                            podcastManager.markEpisodeAsPlayed(podcastUrl: podcastUrl, episodeGuid: episode.guid)
                        }
                    }
                }
            }
        }
        """
        /// The shape `PodcastDetailView` and `AllRecentEpisodesView` use.
        let helperGated = """
        struct PodcastDetailView: View {
            private func handleMenuAction(_ action: EpisodeMenuAction, for episode: Episode) {
                switch action {
                case .markPlayed:
                    if let podcastUrl = episode.podcastUrl {
                        if episode.isPlayed {
                            podcastManager.markEpisodeAsUnplayed(podcastUrl: podcastUrl, episodeGuid: episode.guid)
                        } else if EpisodeDetailSheetHelper.shouldUsePlayerManager(
                            episodeGuid: episode.guid,
                            currentEpisodeGuid: playerManager.currentEpisodeGuid
                        ) {
                            playerManager.markCurrentEpisodeAsPlayed()
                        } else {
                            podcastManager.markEpisodeAsPlayed(podcastUrl: podcastUrl, episodeGuid: episode.guid)
                        }
                    }
                }
            }
        }
        """
        /// The shape `QueueView`'s removal dialog and the watch `mark_as_played` command
        /// use: an inline `currentItem` comparison instead of the shared helper.
        let inlineGated = """
        struct QueueView: View {
            private var dialog: some View {
                Button("Remove & Mark as Played") {
                    if let item = itemToRemove {
                        if playerManager.audioManager.currentItem?.id == item.id {
                            playerManager.markCurrentEpisodeAsPlayed()
                        } else {
                            playerManager.audioManager.removeFromQueue(item)
                            podcastManager.markEpisodeAsPlayed(podcastUrl: item.podcastUrl, episodeGuid: item.id)
                        }
                    }
                }
            }
        }
        """
        /// The gate two scopes out, as in `EpisodeDetailSheet` where the bare call sits
        /// inside a further `if let resolvedUrl`.
        let gatedTwoScopesOut = """
        struct EpisodeDetailSheet: View {
            private var actions: some View {
                ActionButton(title: "Played", icon: "checkmark") {
                    if EpisodeDetailSheetHelper.shouldUsePlayerManager(
                        episodeGuid: episode.guid,
                        currentEpisodeGuid: playerManager.currentEpisodeGuid
                    ) {
                        playerManager.markCurrentEpisodeAsPlayed()
                    } else {
                        let resolvedUrl = resolve()
                        if let resolvedUrl {
                            podcastManager.markEpisodeAsPlayed(podcastUrl: resolvedUrl, episodeGuid: episode.guid)
                        }
                    }
                }
            }
        }
        """
        let cases: [(name: String, source: String, expected: Int)] = [
            ("ungated isPlayed toggle", ungated, 1),
            ("helper gate in the same chain", helperGated, 0),
            ("inline currentItem gate", inlineGated, 0),
            ("helper gate two scopes out", gatedTwoScopesOut, 0),
        ]
        for c in cases {
            XCTAssertEqual(ungatedCallSites(in: c.source, file: "fixture").count, c.expected,
                           "\(c.name): expected \(c.expected) violation(s)")
        }
    }

    /// A gate in a *different* method of the same type must not clear a call site — the
    /// walk stops at the type declaration. This is the false-green the exemption list
    /// exists to handle honestly rather than by widening the search.
    func test_scanner_doesNotAcceptAGateFromAnotherMethodOfTheSameType() {
        let source = """
        struct QueueView: View {
            private func handleRemoveCurrentItem(_ item: QueueItem) {
                if playerManager.audioManager.currentItem?.id == item.id {
                    playerManager.markCurrentEpisodeAsPlayed()
                }
            }

            private func handleRemoveItem(_ item: QueueItem) {
                switch settingsManager.queueRemovalAction {
                case .removeAndMarkPlayed:
                    podcastManager.markEpisodeAsPlayed(podcastUrl: item.podcastUrl, episodeGuid: item.id)
                }
            }
        }
        """
        let violations = ungatedCallSites(in: source, file: "fixture")
        XCTAssertEqual(violations.count, 1, "the sibling method's gate must not clear this call site")
        XCTAssertEqual(violations.first?.enclosingFunction, "handleRemoveItem",
                       "violations must name their enclosing function so exemptions can be keyed to it")
    }

    /// `markCurrentEpisodeAsPlayed` is the gated route, not a call that needs gating.
    func test_scanner_ignoresThePlayerManagerRoute() {
        let source = """
        struct SomeView: View {
            private func act() {
                playerManager.markCurrentEpisodeAsPlayed()
            }
        }
        """
        XCTAssertEqual(ungatedCallSites(in: source, file: "fixture"), [])
    }

    // MARK: - The real sources

    private func scannedSources() throws -> [(name: String, contents: String)] {
        // <repo>/YourPodsTests/MarkPlayedCurrentEpisodeGateTests.swift → <repo>
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let appRoot = repoRoot.appendingPathComponent("YourPods/YourPods")
        let viewsDir = appRoot.appendingPathComponent("Views")
        var urls = try FileManager.default
            .subpathsOfDirectory(atPath: viewsDir.path)
            .filter { $0.hasSuffix(".swift") }
            .map { viewsDir.appendingPathComponent($0) }
        urls.append(appRoot.appendingPathComponent("YourPodsApp.swift"))
        // Added for the CarPlay ✓ button fix: CarPlayService.markPlayed
        // called the data-layer PodcastManager.markEpisodeAsPlayed directly on
        // audioManager.currentItem — by construction the current episode —
        // with no gate anywhere in its call chain. Not a View or the watch
        // command switch, but the same class of defect, so it belongs in the
        // same sweep.
        urls.append(appRoot.appendingPathComponent("Services/CarPlayService.swift"))
        XCTAssertGreaterThan(urls.count, 1, "No view sources at \(viewsDir.path) — the scanner is misrooted; fix the path, never skip")
        return try urls.map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
    }

    /// The scanner must actually be finding the call sites it claims to be checking, so an
    /// empty sweep cannot pass as a clean one. Eight exist as of this writing: `HomeView`,
    /// `PodcastDetailView`, `AllRecentEpisodesView`, `EpisodeDetailSheet`,
    /// `LibraryEpisodeListView`, two in `QueueView`, and the watch command in `YourPodsApp`.
    func test_scannerSeesTheKnownCallSites() throws {
        let total = try scannedSources().reduce(0) { $0 + totalCallSites(in: $1.contents) }
        XCTAssertGreaterThanOrEqual(total, 8, "Expected at least the 8 known mark-played call sites, saw \(total) — the scanner is not reading what it thinks it is")
    }

    func test_everyViewMarkPlayedCallSiteIsBehindTheCurrentEpisodeGate() throws {
        var raw: [Violation] = []
        for (name, contents) in try scannedSources() {
            // The blanker must not desync. It has no case for multi-line (`"""`) or raw
            // (`#"…"#`) literals — a plain `"""` block self-corrects (an even number of
            // mode flips) but a raw literal containing an unescaped quote would leave the
            // scanner reading string bodies as code, corrupting brace matching and so
            // producing spurious or missing violations *silently*. A valid Swift file
            // blanks to balanced braces; anything else means the blanker lost its place,
            // and this turns that into a loud failure instead of a quiet wrong answer.
            let blanked = codeOnly(contents)
            XCTAssertEqual(blanked.filter { $0 == "{" }.count, blanked.filter { $0 == "}" }.count,
                           "\(name): braces do not balance after blanking literals and comments — the scanner has lost sync (a raw or multi-line string literal it cannot parse?) and its verdict on this file cannot be trusted")
            raw += ungatedCallSites(in: contents, file: name)
        }

        let unexempted = raw.filter { !Self.exemptCallSites.contains($0.site) }
        XCTAssertEqual(unexempted, [],
                       """
                       Data-layer mark-played reached without a current-episode gate at:
                       \(unexempted.map(\.description).joined(separator: "\n"))
                       Marking the loaded episode played this way flips the row and leaves the
                       finished episode in the player. Route it through
                       playerManager.markCurrentEpisodeAsPlayed() when
                       EpisodeDetailSheetHelper.shouldUsePlayerManager(episodeGuid:currentEpisodeGuid:) is true.
                       """)

        // Liveness: an exemption that no longer covers anything is dead code that would
        // silently keep waving through a future call site added to the same function.
        let stillNeeded = Set(raw.map(\.site)).intersection(Self.exemptCallSites)
        XCTAssertEqual(stillNeeded, Self.exemptCallSites,
                       "These exemptions no longer match any ungated call site and must be deleted: \(Self.exemptCallSites.subtracting(stillNeeded).sorted())")
    }
}
