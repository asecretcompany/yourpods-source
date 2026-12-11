import XCTest
@testable import YourPods

/// Guards the fix for a real shipped bug in Home's "See All" navigation.
///
/// `NavigationState.openLibrary(filter:)` sets `libraryFilterToApply` and
/// switches `selectedTab` to `.library` in the same call. Under `TabView`,
/// `LibraryView`'s `.onChange(of: navigationState.libraryFilterToApply)`
/// modifier attaches only once the Library tab becomes the selected tab —
/// by then `libraryFilterToApply` has already transitioned from `nil` to the
/// requested filter, so `.onChange` alone never observes the change and the
/// requested filter silently never applies. `LibraryView.applyPendingLibraryFilter()`
/// has to run from `.onAppear` as well, which fires on that same first mount.
///
/// No unit test pins this: `EpisodeDetailNavigationTests`'s `test_openLibrary_*`
/// tests exercise `NavigationState` in isolation and never touch `LibraryView`.
/// `LibraryView` is a SwiftUI `View` struct with no host XCTest can drive, so —
/// same approach as `EpisodeDetailSheetEnvironmentParityTests` and
/// `MarkPlayedCurrentEpisodeGateTests` take for call-site rules no unit test
/// can reach — this enforces the invariant against the source text.
final class LibraryPendingFilterDrainGuardTests: XCTestCase {

    private static let onAppearMarker = ".onAppear"
    private static let onChangeMarker = ".onChange(of: navigationState.libraryFilterToApply)"
    private static let drainCall = "applyPendingLibraryFilter()"

    // MARK: - The real source

    func test_libraryView_drainsThePendingFilter_fromOnAppear() throws {
        let block = try Self.block(after: Self.onAppearMarker, in: try Self.librarySource())
        XCTAssertTrue(
            block.contains(Self.drainCall),
            "LibraryView's .onAppear must call applyPendingLibraryFilter(). TabView mounts " +
            ".onChange(of: navigationState.libraryFilterToApply) only once Library becomes the " +
            "selected tab, by which point openLibrary(filter:) has already transitioned the value " +
            "from nil to the requested filter — so .onChange alone never observes the change and " +
            "Home's See All silently fails to apply its filter"
        )
    }

    func test_libraryView_drainsThePendingFilter_fromOnChange() throws {
        let block = try Self.block(after: Self.onChangeMarker, in: try Self.librarySource())
        XCTAssertTrue(
            block.contains(Self.drainCall),
            "LibraryView's .onChange(of: navigationState.libraryFilterToApply) must call " +
            "applyPendingLibraryFilter() — it is what keeps a filter change applied while the " +
            "Library tab is already the one on screen"
        )
    }

    // MARK: - Self-check: the scanner must actually be able to fail

    /// Positive control: a block that does not drain the filter must be
    /// reported as not draining it, or the two assertions above would pass
    /// vacuously no matter what LibraryView actually does.
    func test_scanner_reportsABlockThatDoesNotDrainTheFilter() throws {
        let fixture = """
        struct FixtureView: View {
            var body: some View {
                Text("hi")
                    .onAppear {
                        handlePendingPodcastNavigation()
                    }
            }
        }
        """
        let block = try Self.block(after: Self.onAppearMarker, in: fixture)
        XCTAssertFalse(block.contains(Self.drainCall))
    }

    /// And the positive shape must be recognised too, so the two real
    /// assertions aren't accidentally always-false.
    func test_scanner_recognisesABlockThatDoesDrainTheFilter() throws {
        let fixture = """
        struct FixtureView: View {
            var body: some View {
                Text("hi")
                    .onAppear {
                        applyPendingLibraryFilter()
                    }
            }
        }
        """
        let block = try Self.block(after: Self.onAppearMarker, in: fixture)
        XCTAssertTrue(block.contains(Self.drainCall))
    }

    // MARK: - Source access

    private static func librarySource() throws -> String {
        Self.codeOnly(try source(at: "YourPods/YourPods/Views/LibraryView.swift"))
    }

    /// Strips whole-line `//` comments before matching, same idiom as
    /// `EpisodeDownloadAffordanceParityTests.codeOnly()`. Without this, a doc
    /// comment added above the real `.onAppear` / `.onChange` modifiers — or an
    /// inline comment inside either closure that happens to mention
    /// `applyPendingLibraryFilter()` in prose — would produce a false pass:
    /// `block(after:)` finds the FIRST occurrence of the marker text, and a
    /// prose mention sitting above the real modifier would be matched instead
    /// of the modifier itself. Today this file is safe only by accident of
    /// ordering (the prose mentions of `.onAppear` in this file's own doc
    /// comment happen to sit after the real modifiers); this removes the
    /// dependence on that accident.
    private static func codeOnly(_ source: String) -> String {
        source
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    private static func source(at repoRelativePath: String) throws -> String {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: repoRoot.appendingPathComponent(repoRelativePath), encoding: .utf8)
    }

    /// The brace-matched `{ ... }` body of the closure that follows the first
    /// occurrence of `marker` in `source`. `marker` need not include its own
    /// trailing `{` — either way this hunts forward from the end of `marker`
    /// for the next `{` (for `.onAppear` that is the modifier's own opening
    /// brace; for `.onChange(of: ...)` it is the closure's, past the argument
    /// list).
    private static func block(after marker: String, in source: String) throws -> String {
        guard let range = source.range(of: marker) else {
            throw SourceError.markerNotFound(marker)
        }
        guard let open = source.range(of: "{", range: range.upperBound..<source.endIndex) else {
            throw SourceError.markerNotFound("{ after \(marker)")
        }
        var depth = 1
        var index = open.upperBound
        while depth > 0, index < source.endIndex {
            let ch = source[index]
            if ch == "{" { depth += 1 }
            if ch == "}" { depth -= 1 }
            index = source.index(after: index)
        }
        guard depth == 0 else { throw SourceError.unbalancedBraces }
        return String(source[open.upperBound..<index])
    }

    private enum SourceError: Error {
        case markerNotFound(String)
        case unbalancedBraces
    }
}
