import XCTest

/// Guards where the mini player is allowed to live.
///
/// `ContentView` draws `NowPlayingBar` itself, on every platform and every OS
/// version. It is never handed to iOS 26's `tabViewBottomAccessory`.
///
/// ## The regression this exists for (an early 26.9 build, fixed in the next)
///
/// One build routed iOS 26 into `tabViewBottomAccessory`, on the reading that the
/// slot was a nicer host for the same bar. It is not a neutral container, and
/// three user-visible bugs plus one cosmetic one came out of that single
/// placement. Measured on an iPhone 17 Pro Max (iOS 26.5) on 2026-09-01:
///
/// * **The slot is about 60pt tall and clips.** `NowPlayingBar` is 97pt — its
///   accessibility frame was `{{21, 792.67}, {398, 97}}` while the visible band
///   was only y≈808–868. The bar is centred and cropped, so the seek bar and the
///   time labels fall off the top and the Chapters/Transcript row falls off the
///   bottom. Both were reported as "lost". Both were being drawn, just outside
///   the slot.
///
/// * **The slot destroys and re-creates its content view around presentation.**
///   With `NowPlayingBar` instrumented, 233ms after a tap set `episodeSheetItem`
///   the log showed a fresh `APPEAR` followed by the previous instance's
///   `DISAPPEAR` — and *no* transition of the item back to `nil`. The state was
///   never cleared; the view that owned it was replaced, and the replacement
///   starts at `nil`. So all six of the bar's `.sheet`s opened and instantly
///   closed. `.fullScreenCover` survived, which is exactly why the artwork tap
///   to the full player was the one route that still worked.
///
/// * **The slot draws its glass even when its content closure is empty**, so an
///   empty capsule floated above the tab bar whenever nothing was playing.
///
/// ## What these tests can and cannot see
///
/// Stated plainly, because it is the honest boundary: **no source-level test
/// could have caught the clipping.** Nothing was deleted from `NowPlayingBar` —
/// the seek bar and the Chapters/Transcript row are still right there in the
/// source, and every existing test still passed. Only running it on an iOS 26
/// screen showed it. What is guardable is the *placement*, and that is what is
/// guarded here.
final class NowPlayingBarHostingGuardTests: XCTestCase {
    func test_timeReadoutsAndTrackShareTheSeekGesture() throws {
        let bar = try Self.source(named: "NowPlayingBar.swift")
        let region = try XCTUnwrap(Self.blocks(in: bar, openedAfter: "GeometryReader").first {
            $0.contains("DragGesture(")
        })
        XCTAssertTrue(region.contains("PlayerManager.formatTimestamp("), "The elapsed time must be in the seek region")
        XCTAssertTrue(region.contains("DurationFormatting.remainingTimestamp("), "The remaining time must be in the seek region")
        XCTAssertFalse(region.contains("showFullPlayer = true"), "The artwork button owns its own taps")
    }


    /// Source contract only: native pose QA must still verify measured height and reachability.
    func test_capsuleCapsAt640_beforeItsExistingInsets_andCentersInAvailableWidth() throws {
        let bar = try Self.source(named: "NowPlayingBar.swift")
        let cap = try XCTUnwrap(bar.range(of: ".frame(maxWidth: 640)"), "wide capsule needs the approved 640-point cap")
        let glass = try XCTUnwrap(bar.range(of: ".yourPodsGlass(role: .floatingChrome, cornerRadius: Self.floatingCornerRadius)"))
        let inset = try XCTUnwrap(bar.range(of: ".padding(.horizontal, Self.floatingInset)"))
        let center = try XCTUnwrap(bar.range(of: ".frame(maxWidth: .infinity)", range: inset.upperBound..<bar.endIndex))
        XCTAssertLessThan(cap.lowerBound, glass.lowerBound, "the capsule itself is capped")
        XCTAssertLessThan(glass.lowerBound, inset.lowerBound, "existing insets remain outside the capsule")
        XCTAssertLessThan(inset.lowerBound, center.lowerBound, "the padded capsule is centered in its safe-area host")
        XCTAssertEqual(bar.components(separatedBy: ".padding(.horizontal, Self.floatingInset)").count - 1, 1)
        XCTAssertEqual(bar.components(separatedBy: ".padding(.bottom, Self.floatingInset)").count - 1, 1)
    }

    // MARK: - The general rule

    /// A view that owns `.sheet` presentations must not be placed in the tab
    /// bar's accessory slot, because the slot replaces its content view and the
    /// `@State` driving the presentation goes with it.
    ///
    /// Written as a rule about *any* accessory content rather than as "don't
    /// mention `NowPlayingBar` here", so it still says something if a compact,
    /// sheet-free bar is put in the slot later — that is allowed, and this stays
    /// green for it.
    func test_noViewOwningSheets_isPlacedInTheTabBarAccessory() throws {
        var violations: [String] = []

        for source in try Self.appSources() {
            for accessory in Self.blocks(in: source.text, openedAfter: "tabViewBottomAccessory") {
                for type in Self.viewTypes(constructedIn: accessory) {
                    guard let declaration = try Self.source(ofType: type) else { continue }
                    guard declaration.text.contains(".sheet(") else { continue }
                    violations.append("\(type) (declared in \(declaration.file), placed in \(source.file))")
                }
            }
        }

        XCTAssertEqual(
            violations, [],
            "these views own .sheet presentations and are placed in tabViewBottomAccessory — the "
            + "slot re-creates its content view around a presentation, which resets the @State the "
            + "sheet is bound to, so the sheet opens and immediately closes"
        )
    }

    /// Today the loop above has nothing to iterate: the app uses no
    /// `tabViewBottomAccessory` at all, which is the steady state the fix
    /// restored. Said out loud so the empty pass is not mistaken for a checked
    /// one — the test earns its keep by failing if the slot comes back holding a
    /// sheet-owning view.
    func test_theAppUsesNoTabBarAccessory_today() throws {
        let hosts = try Self.appSources()
            .filter { $0.text.contains("tabViewBottomAccessory") }
            .map(\.file)

        XCTAssertEqual(
            hosts, [],
            "something is back in the tab bar accessory slot — that is allowed only for content "
            + "that fits ~60pt and owns no .sheet; see this class's doc comment before keeping it"
        )
    }

    // MARK: - The mini player specifically

    /// `ContentView` must draw the bar itself, with no version fork. The bug was
    /// not that the accessory path was written badly; it was that iOS 26 took a
    /// different path at all.
    func test_contentView_drawsTheMiniPlayerWithoutAVersionFork() throws {
        let content = try Self.source(named: "ContentView.swift")

        XCTAssertTrue(
            content.contains("NowPlayingBar()"),
            "ContentView must render the mini player itself"
        )
        XCTAssertFalse(
            content.contains("usesInlineNowPlayingBar"),
            "the mini player is drawn on every platform and version — a helper that picks between "
            + "an inline path and a hosted one means the fork is back"
        )
        XCTAssertFalse(
            content.contains("NowPlayingAccessory"),
            "NowPlayingAccessory was the modifier that put the bar in the tab bar slot"
        )
    }

    /// The bar rides a bottom `safeAreaInset` on the tab content, which is what
    /// puts it *above* the tab bar and what keeps it on screen through a push.
    ///
    /// Doing the *position* by hand went wrong twice in two builds, in opposite
    /// directions. As an overlay on the `TabView` with `.padding(.bottom, 90)`
    /// the bar landed *below* the tab bar and overlapped it by 17pt, because the
    /// bar is 107pt with a Chapters/Transcript row and shorter without — no
    /// constant is right for both shapes. Measuring the bar fixed the overlap
    /// but not the position. `safeAreaInset` needs no number for the position.
    ///
    /// **A later build also claimed it needed no number for the reserved scroll
    /// space, and that was wrong** — an inset applied outside a
    /// `NavigationStack` does not reach the scroll views inside it, so every
    /// list stranded its last row until that was fixed. A *measured* height is
    /// therefore required again, but it feeds `contentMargins` on each scroll
    /// view rather than the bar's own position. See
    /// `MiniPlayerScrollInsetGuardTests`, which owns that half of the rule.
    func test_theBar_isPlacedAsABottomSafeAreaInsetOnTheTabContent() throws {
        let content = try Self.source(named: "ContentView.swift")

        guard let inset = Self.blocks(in: content, openedAfter: ".safeAreaInset(edge: .bottom").first else {
            return XCTFail("the mini player is no longer placed as a bottom safe-area inset — an "
                           + "overlay puts it below the tab bar and needs a hand-computed inset")
        }
        XCTAssertTrue(
            inset.contains("NowPlayingBar()"),
            "the bottom safe-area inset does not hold the mini player"
        )
    }

    /// No hand-rolled bottom inset standing in for the bar's height, **anywhere
    /// in the app**. This is the literal that caused the 17pt overlap, and the
    /// shape it comes back in.
    ///
    /// Scoped to `ContentView.swift` when it was written, which is why it never
    /// saw `HomeView`'s `.padding(.bottom, currentEpisodeGuid != nil ? 100 : 16)`
    /// — a hand-rolled reservation that sat green through five builds and made
    /// Home the one screen that looked correct while the mechanism it stood in
    /// for was broken everywhere. A guard scoped to the file where the mistake
    /// happened last time only catches the mistake happening there again.
    func test_noHandComputedInset_standsInForTheBarsHeight() throws {
        let padding = /\.padding\(\.bottom,[^)]*currentEpisodeGuid[^)]*\)/
        var violations: [String] = []

        for source in try Self.appSources() {
            if try padding.firstMatch(in: source.text) != nil {
                violations.append(source.file)
            }
        }

        XCTAssertEqual(
            violations, [],
            "space for the mini player is being reserved by hand — the bar's height is not a "
            + "constant, and .miniPlayerScrollInset() reserves the measured height on the scroll "
            + "view that actually needs it"
        )
    }

    /// The bar keeps the floating geometry the batch of seven asked for — an
    /// inset capsule — now that no host supplies it. A zero inset here would
    /// mean the bar had silently gone back to a docked, full-width strip.
    func test_theBar_keepsItsFloatingInsetAndCorners() throws {
        let bar = try Self.source(named: "NowPlayingBar.swift")

        XCTAssertFalse(
            bar.contains("isHostedInAccessorySlot"),
            "the accessory-slot branch is dead once ContentView owns the bar; a live branch here "
            + "collapses the inset and the corner radius back to zero"
        )
        XCTAssertTrue(
            bar.contains("floatingInset") && bar.contains("floatingCornerRadius"),
            "the floating capsule's inset and corner radius must still be applied"
        )
    }

    // MARK: - Positive control

    /// Every assertion above reads source off disk. If the enumerator stopped
    /// finding files they would all pass on an empty set, silently and forever.
    func test_theScan_readsRealSources() throws {
        let sources = try Self.appSources()

        XCTAssertGreaterThan(
            sources.count, 100,
            "found only \(sources.count) app sources — the enumerator has broken, which would make "
            + "every guard in this class pass vacuously"
        )
        XCTAssertNotNil(
            try Self.source(ofType: "NowPlayingBar"),
            "the type→file resolver can no longer find a type that certainly exists"
        )
    }

    /// The comment stripper is the one piece of real logic here, and a stripper
    /// that ate too much would quietly hide a violation. The URL case is why it
    /// tracks string literals at all.
    func test_theCommentStripper_keepsCodeAndDropsOnlyComments() {
        let cases: [(String, String, String)] = [
            ("line comment", "let a = 1 // drop me\n", "let a = 1 \n"),
            ("block comment", "let a = /* drop */ 1", "let a =  1"),
            ("doc comment", "/// drop me\nlet a = 1", "\nlet a = 1"),
            ("url in a literal", #"let u = "https://x.dev/y""#, #"let u = "https://x.dev/y""#),
            ("slashes in a literal", #"let s = "a // b""#, #"let s = "a // b""#),
            ("escaped quote then comment", #"let s = "he said \"hi\"" // drop"#, #"let s = "he said \"hi\"" "#),
            ("marker survives", "content.tabViewBottomAccessory {", "content.tabViewBottomAccessory {"),
            ("marker in prose is dropped", "// uses tabViewBottomAccessory\n", "\n"),
        ]

        for (name, input, expected) in cases {
            XCTAssertEqual(Self.strippingComments(input), expected, "case: \(name)")
        }
    }

    // MARK: - Scanning

    private struct SourceFile {
        let file: String
        let text: String
    }

    /// App sources with comments stripped.
    ///
    /// Every rule here is about code. Without stripping, the sentence in
    /// `ContentView` that explains *why* the bar is no longer handed to
    /// `tabViewBottomAccessory` would itself trip the guard against
    /// `tabViewBottomAccessory` — the fix would fail its own test, and the
    /// obvious way out is to delete the explanation, which is the wrong
    /// incentive to build in.
    private static func appSources() throws -> [SourceFile] {
        let root = repoRoot().appendingPathComponent("YourPods/YourPods")
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            throw ScanError.enumerationFailed
        }

        var out: [SourceFile] = []
        for case let url as URL in files where url.pathExtension == "swift" {
            out.append(SourceFile(
                file: url.path.replacingOccurrences(of: repoRoot().path + "/", with: ""),
                text: strippingComments(try String(contentsOf: url, encoding: .utf8))
            ))
        }
        return out.sorted { $0.file < $1.file }
    }

    /// Removes `//` and `/* … */` comments, leaving string literals intact so a
    /// URL's `//` is not mistaken for a comment.
    private static func strippingComments(_ source: String) -> String {
        enum Mode { case code, line, block, string }
        var mode = Mode.code
        var out = ""
        var index = source.startIndex

        func peek(_ offset: Int) -> Character? {
            source.index(index, offsetBy: offset, limitedBy: source.index(before: source.endIndex))
                .map { source[$0] }
        }

        while index < source.endIndex {
            let character = source[index]
            switch mode {
            case .code:
                if character == "/", peek(1) == "/" { mode = .line; index = source.index(after: index) }
                else if character == "/", peek(1) == "*" { mode = .block; index = source.index(after: index) }
                else {
                    if character == "\"" { mode = .string }
                    out.append(character)
                }
            case .line:
                if character.isNewline { mode = .code; out.append(character) }
            case .block:
                if character == "*", peek(1) == "/" { mode = .code; index = source.index(after: index) }
                else if character.isNewline { out.append(character) }
            case .string:
                // A backslash escape can hide a closing quote; skip the pair.
                if character == "\\", let next = peek(1) {
                    out.append(character)
                    out.append(next)
                    index = source.index(after: index)
                } else {
                    if character == "\"" { mode = .code }
                    out.append(character)
                }
            }
            index = source.index(after: index)
        }
        return out
    }

    private static func source(named name: String) throws -> String {
        guard let match = try appSources().first(where: { $0.file.hasSuffix("/" + name) }) else {
            throw ScanError.missingFile(name)
        }
        return match.text
    }

    /// The file declaring `type`, found by its declaration rather than by
    /// filename — a view does not have to live in a file named after it.
    private static func source(ofType type: String) throws -> SourceFile? {
        try appSources().first { $0.text.contains("struct \(type):") || $0.text.contains("struct \(type) ") }
    }

    /// Capitalised `Foo(` constructions inside an accessory closure — the views
    /// it places. Deliberately loose: over-collecting costs a harmless lookup
    /// miss, while under-collecting would let a violation through.
    private static func viewTypes(constructedIn block: String) -> Set<String> {
        var found: Set<String> = []
        let pattern = /\b([A-Z][A-Za-z0-9_]*)\s*\(/
        for match in block.matches(of: pattern) {
            found.insert(String(match.1))
        }
        return found
    }

    /// Every `{ … }` block opened at or after an occurrence of `marker`, brace
    /// balanced so a nested closure does not end the block early.
    private static func blocks(in source: String, openedAfter marker: String) -> [String] {
        var out: [String] = []
        var searchFrom = source.startIndex

        while searchFrom < source.endIndex,
              let match = source.range(of: marker, range: searchFrom..<source.endIndex),
              let open = source[match.lowerBound...].firstIndex(of: "{") {
            var depth = 0
            var index = open
            var close: String.Index?

            while index < source.endIndex {
                if source[index] == "{" { depth += 1 }
                if source[index] == "}" {
                    depth -= 1
                    if depth == 0 { close = source.index(after: index); break }
                }
                index = source.index(after: index)
            }

            guard let close else { break }
            out.append(String(source[open..<close]))
            searchFrom = close
        }
        return out
    }

    private enum ScanError: Error {
        case enumerationFailed
        case missingFile(String)
    }

    private static func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)  // …/YourPodsTests/ThisFile.swift
        root.deleteLastPathComponent()              // …/YourPodsTests
        root.deleteLastPathComponent()              // repo root
        return root
    }
}
