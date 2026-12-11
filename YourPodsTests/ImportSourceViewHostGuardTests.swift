// YourPodsTests/ImportSourceViewHostGuardTests.swift
import XCTest

/// Guards how `ImportSourceView` hosts its branches (podcast import).
///
/// The view shows the source list, or the review in place, or the sheet's navigation stack. Its `.onAppear` /
/// `.onDisappear` (which set `PodcastImporter.isSourceScreenVisible`, the flag that keeps a second review sheet from
/// stacking on this one), its `.fileImporter` (which Try Another File opens in the same step as it cancels the review)
/// and both `.dropDestination`s must outlive a flip between those branches. On a `Group`, or on a bare `if`, SwiftUI
/// hands each modifier to whichever branch is live, so a flip fires `onDisappear` and `onAppear` again and rebuilds the
/// picker's anchor. The cure is one container that is the same node in every state, with the modifiers on it.
///
/// `ImportSourceView` is a SwiftUI `View` with no host XCTest can drive, so this reads the source text, as
/// `LibraryPendingFilterDrainGuardTests` does for its own call-site rule. A guard that can't fail is not a guard, so
/// the checker is also run on fixtures of both shapes.
final class ImportSourceViewHostGuardTests: XCTestCase {

    /// Constructs that pass their modifiers on to a branch instead of holding one node of their own.
    private static let transparentOpeners: Set<String> = ["Group", "if", "switch", "ForEach"]

    /// What must sit on the one container, not inside a branch. `.dropDestination(` appears twice (URL and String).
    private static let hostModifiers: [(marker: String, count: Int)] = [
        (".onAppear", 1), (".onDisappear", 1), (".fileImporter(", 1), (".dropDestination(", 2),
        (".interactiveDismissDisabled(", 1),
    ]

    /// The reasons `source`'s `body` doesn't host its branches in one stable container. Empty when it does.
    static func violations(inBodyOf source: String) -> [String] {
        let text = SourceScanning.masked(source)
        guard let start = SourceScanning.indices(of: "var body: some View {", in: text).first,
              let open = text[start...].firstIndex(of: "{"),
              let close = SourceScanning.matching(text, open: open)
        else { return ["no `var body: some View {` found"] }

        // The first token of the body: the container the branches sit in.
        var i = SourceScanning.skipSpaces(text, open + 1)
        var opener = ""
        while i < text.count, SourceScanning.isIdentifier(text[i]) { opener.append(text[i]); i += 1 }
        guard !opener.isEmpty else { return ["the body doesn't start with a container"] }
        var out: [String] = []
        if transparentOpeners.contains(opener) {
            out.append("the body starts with `\(opener)`, which hands its modifiers to each branch")
        }
        i = SourceScanning.skipSpaces(text, i, newlines: false)
        if i < text.count, text[i] == "(", let argsEnd = SourceScanning.matching(text, open: i) {
            i = SourceScanning.skipSpaces(text, argsEnd + 1, newlines: false)
        }
        guard i < text.count, text[i] == "{", let containerEnd = SourceScanning.matching(text, open: i) else {
            return out + ["`\(opener)` has no trailing closure to hold the branches"]
        }

        for (marker, count) in hostModifiers {
            let hits = SourceScanning.indices(of: marker, in: text).filter { $0 > start && $0 < close }
            if hits.count != count {
                out.append("expected \(count) `\(marker)` in the body, found \(hits.count)")
            }
            for hit in hits where hit < containerEnd {
                out.append("`\(marker)` (line \(SourceScanning.line(of: hit, in: text))) sits inside `\(opener)`, so a branch owns it")
            }
        }
        return out
    }

    // MARK: - The real source

    func test_importSourceView_keepsItsModifiersOnOneStableContainer() throws {
        let sources = try SourceScanning.swiftSources(under: ["YourPods/YourPods/Views/Import"])
            .filter { $0.path.hasSuffix("ImportSourceView.swift") }
        XCTAssertEqual(sources.count, 1, "ImportSourceView.swift should be scanned exactly once")
        XCTAssertEqual(Self.violations(inBodyOf: sources.first?.text ?? ""), [])
    }

    // MARK: - Leaving the screen with a review open

    /// The reasons `source` can leave a review in place when its screen goes. A review shown in place is the importer's
    /// open review, and `ContentView` presents a root sheet for any open review while no source screen is visible. So the
    /// screen's exit must cancel the review in the same step, before it reports itself gone (otherwise a root sheet is
    /// asked for from inside the dismissal that is tearing this one down), and a swipe or Esc must not be able to drop a
    /// review the listener is still selecting. Empty when it does.
    static func reviewExitViolations(in source: String) -> [String] {
        let text = SourceScanning.masked(source)
        var out: [String] = []

        if let hit = SourceScanning.indices(of: ".onDisappear", in: text).first,
           let open = text[hit...].firstIndex(of: "{"), let close = SourceScanning.matching(text, open: open) {
            let body = String(text[(open + 1)..<close])
            let cancel = body.range(of: "cancelReview()")
            let flag = body.range(of: "isSourceScreenVisible = false")
            if cancel == nil { out.append("`.onDisappear` doesn't cancel an open review") }
            if flag == nil { out.append("`.onDisappear` doesn't clear `isSourceScreenVisible`") }
            if let cancel, let flag, flag.lowerBound < cancel.lowerBound {
                out.append("`.onDisappear` clears `isSourceScreenVisible` before it cancels the review")
            }
        } else {
            out.append("no `.onDisappear { … }` closure found")
        }

        let dismissals = SourceScanning.indices(of: ".interactiveDismissDisabled(", in: text)
        if let hit = dismissals.first, let close = SourceScanning.matching(text, open: hit + ".interactiveDismissDisabled".count) {
            let arguments = String(text[(hit + ".interactiveDismissDisabled(".count)..<close])
            if !arguments.contains("importer.review != nil") {
                out.append("`.interactiveDismissDisabled(\(arguments))` isn't keyed on the open review")
            }
        } else {
            out.append("no `.interactiveDismissDisabled(…)` found")
        }
        return out
    }

    func test_importSourceView_cancelsAnInPlaceReviewWhenItLeaves_andHoldsTheSheetWhileReviewing() throws {
        let sources = try SourceScanning.swiftSources(under: ["YourPods/YourPods/Views/Import"])
            .filter { $0.path.hasSuffix("ImportSourceView.swift") }
        XCTAssertEqual(sources.count, 1, "ImportSourceView.swift should be scanned exactly once")
        XCTAssertEqual(Self.reviewExitViolations(in: sources.first?.text ?? ""), [])
    }

    func test_reviewExitChecker_flagsEachBrokenShape_andAcceptsTheRightOne() {
        func fixture(disappear: String, dismissal: String) -> String {
            """
            struct FixtureView: View {
                var body: some View {
                    ZStack { Text("x") }
                        .onDisappear { \(disappear) }
                        \(dismissal)
                }
            }
            """
        }
        let right = "if importer.review != nil { importer.cancelReview() }; importer.isSourceScreenVisible = false"
        let keyed = ".interactiveDismissDisabled(presentation == .onboarding || importer.review != nil)"
        let cases: [(why: String, source: String, clean: Bool)] = [
            ("cancel first, then the flag, and a swipe held while reviewing", fixture(disappear: right, dismissal: keyed), true),
            ("the old exit: only the flag", fixture(disappear: "importer.isSourceScreenVisible = false", dismissal: keyed), false),
            ("the flag flips before the review is cancelled",
             fixture(disappear: "importer.isSourceScreenVisible = false; importer.cancelReview()", dismissal: keyed), false),
            ("a swipe is never held", fixture(disappear: right, dismissal: ""), false),
            ("a swipe is held for something else", fixture(disappear: right, dismissal: ".interactiveDismissDisabled(true)"), false),
            ("a cancel that only a comment mentions",
             fixture(disappear: "importer.isSourceScreenVisible = false // importer.cancelReview()\n", dismissal: keyed), false),
            ("no onDisappear at all", "struct FixtureView: View { var body: some View { Text(\"x\") \(keyed) } }", false),
        ]
        for (why, source, clean) in cases {
            XCTAssertEqual(Self.reviewExitViolations(in: source).isEmpty, clean, why)
        }
    }

    // MARK: - Self-check: the checker must be able to fail

    private static func fixture(container: String, modifiersInside: Bool = false, dropped: String? = nil) -> String {
        let modifiers = [
            ".onAppear { visible = true }", ".onDisappear { visible = false }",
            ".fileImporter(isPresented: $picking, allowedContentTypes: []) { _ in }",
            ".dropDestination(for: URL.self) { _, _ in true }", ".dropDestination(for: String.self) { _, _ in true }",
            ".interactiveDismissDisabled(importer.review != nil)",
        ].filter { modifier in dropped.map { !modifier.hasPrefix($0) } ?? true }
        let chain = modifiers.joined(separator: "\n")
        let branches = "if review { ReviewView() } else { SourcesView() }"
        return """
        struct FixtureView: View {
            var body: some View {
                \(container) {
                    \(branches)
                    \(modifiersInside ? chain : "")
                }
                \(modifiersInside ? "" : chain)
            }
        }
        """
    }

    func test_checker_flagsTheShapesThatBreakAFlip_andAcceptsTheStableOne() {
        let cases: [(why: String, source: String, clean: Bool)] = [
            ("a stable ZStack with the modifiers on it", Self.fixture(container: "ZStack"), true),
            ("the old shape: a Group around the branches", Self.fixture(container: "Group"), false),
            ("a bare if/else as the body", """
                struct FixtureView: View {
                    var body: some View {
                        if review { ReviewView() } else { SourcesView() }
                    }
                }
                """, false),
            ("a ZStack whose branch carries the modifiers", Self.fixture(container: "ZStack", modifiersInside: true), false),
            ("a ZStack that lost its file picker", Self.fixture(container: "ZStack", dropped: ".fileImporter("), false),
            ("a ZStack that lost one of its two drops", Self.fixture(container: "ZStack", dropped: ".dropDestination(for: String"), false),
            ("a ZStack that lost its dismissal guard", Self.fixture(container: "ZStack", dropped: ".interactiveDismissDisabled("), false),
        ]
        for (why, source, clean) in cases {
            XCTAssertEqual(Self.violations(inBodyOf: source).isEmpty, clean, why)
        }
    }
}
