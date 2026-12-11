import XCTest
@testable import YourPods

/// Guards how `PodcastSearchView` takes the query the import's Can't Add list leaves for it.
///
/// `NavigationState.searchForPodcast(named:)` sets `searchQueryToApply` and switches to Add Podcasts in the same
/// call. Under `TabView`, and in a fresh modal sheet, `PodcastSearchView` mounts only after that, so the value has
/// already moved from `nil` to the name by the time its `.onChange(of: navigationState.searchQueryToApply, …)`
/// attaches. A bare `.onChange` never sees the change and the name silently never reaches the search field.
/// `initial: true` runs the closure on that first mount. The closure must also clear the pending value (it is
/// one-shot) and put it in the field, whose own `.onChange` runs the search.
///
/// No unit test reaches this: `PodcastSearchView` is a SwiftUI view with no host XCTest can drive, and
/// `ImportNavigationTests` stops at `NavigationState`. The same shape of bug has shipped before in
/// `LibraryView` (see `LibraryPendingFilterDrainGuardTests`), so this takes the same approach and enforces the
/// invariant against the source text.
final class PodcastSearchQueryDrainGuardTests: XCTestCase {

    private static let consumerMarker = ".onChange(of: navigationState.searchQueryToApply, initial: true)"
    private static let clearCall = "navigationState.searchQueryToApply = nil"
    private static let fieldAssignment = "searchText = query"

    // MARK: - The real source

    func test_searchView_consumesThePendingQuery_onFirstMount() throws {
        let source = try Self.searchSource()
        XCTAssertTrue(
            source.contains(Self.consumerMarker),
            "PodcastSearchView must consume the pending query with " +
            ".onChange(of: navigationState.searchQueryToApply, initial: true). TabView and a fresh sheet " +
            "mount Search only after searchForPodcast(named:) has moved the value from nil to the name, so " +
            "a bare .onChange never observes the change and Can't Add's Search for It never fills the field"
        )
    }

    func test_searchView_clearsThePendingQuery_whenItTakesIt() throws {
        let block = try Self.block(after: Self.consumerMarker, in: try Self.searchSource())
        XCTAssertTrue(
            block.contains(Self.clearCall),
            "The query is one-shot: the consumer must set navigationState.searchQueryToApply = nil, or " +
            "the same name is applied again the next time Search appears"
        )
    }

    func test_searchView_putsThePendingQueryInTheSearchField() throws {
        let block = try Self.block(after: Self.consumerMarker, in: try Self.searchSource())
        XCTAssertTrue(
            block.contains(Self.fieldAssignment),
            "The consumer must assign the query to searchText. That assignment is what runs the search, " +
            "through the .onChange(of: searchText) on the SearchBar"
        )
    }

    // MARK: - Self-check: the scanner must actually be able to fail

    /// Positive control: a consumer that neither clears nor assigns must be reported as doing neither, or the
    /// two block assertions above would pass vacuously no matter what PodcastSearchView does.
    func test_scanner_reportsAConsumerThatDoesNeitherJob() throws {
        let fixture = """
        struct FixtureView: View {
            var body: some View {
                SearchBar()
                    .onChange(of: navigationState.searchQueryToApply, initial: true) { _, query in
                        _ = query
                    }
            }
        }
        """
        let block = try Self.block(after: Self.consumerMarker, in: fixture)
        XCTAssertFalse(block.contains(Self.clearCall))
        XCTAssertFalse(block.contains(Self.fieldAssignment))
    }

    /// And the positive shape must be recognised, so the real assertions aren't accidentally always-false.
    func test_scanner_recognisesAConsumerThatDoesBothJobs() throws {
        let fixture = """
        struct FixtureView: View {
            var body: some View {
                SearchBar()
                    .onChange(of: navigationState.searchQueryToApply, initial: true) { _, query in
                        guard let query else { return }
                        navigationState.searchQueryToApply = nil
                        searchText = query
                    }
            }
        }
        """
        let block = try Self.block(after: Self.consumerMarker, in: fixture)
        XCTAssertTrue(block.contains(Self.clearCall))
        XCTAssertTrue(block.contains(Self.fieldAssignment))
    }

    /// A consumer without `initial: true` is the bug. It must not satisfy the marker.
    func test_scanner_doesNotMatchAConsumerWithoutInitialTrue() {
        let fixture = """
        SearchBar()
            .onChange(of: navigationState.searchQueryToApply) { _, query in
                searchText = query
            }
        """
        XCTAssertFalse(fixture.contains(Self.consumerMarker))
    }

    // MARK: - Source access

    private static func searchSource() throws -> String {
        Self.codeOnly(try source(at: "YourPods/YourPods/Views/PodcastSearchView.swift"))
    }

    /// Strips whole-line `//` comments before matching, same idiom as `LibraryPendingFilterDrainGuardTests`.
    /// Without it, a comment above the real modifier that quotes the marker would be matched instead of the
    /// modifier itself, because `block(after:)` takes the FIRST occurrence.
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

    /// The brace-matched `{ ... }` body of the closure that follows the first occurrence of `marker` in
    /// `source`. The marker ends at its argument list's `)`, so this hunts forward for the closure's own `{`.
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
