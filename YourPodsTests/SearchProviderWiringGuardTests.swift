// YourPodsTests/SearchProviderWiringGuardTests.swift
import XCTest

/// The search provider is reached only through `SearchFieldInput.classify(...).providerQuery`.
///
/// `SearchFieldInputTests` proves `classify` never calls a link a search; this pins that `PodcastSearchView` asks it. No unit
/// test can drive the view, so, like `PodcastSearchQueryDrainGuardTests`, it reads the source: one provider call, inside
/// `performSearch`; one `performSearch` call, inside the debounced task, after the fire-time check; the debounce runs only from
/// the field's `.onChange`, and no `.onSubmit` searches.
final class SearchProviderWiringGuardTests: XCTestCase {

    private static let path = "YourPods/YourPods/Views/PodcastSearchView.swift"
    private static let scheduleCheck = "guard let query = SearchFieldInput.classify(text).providerQuery else"
    private static let fireCheck = "guard SearchFieldInput.classify(searchText).providerQuery == query else"
    private static let searchCalls = ["performSearch", "debounceSearch", "provider.search", "searchTask"]

    func test_theProviderIsCalledOnce_insidePerformSearch() throws {
        let code = try Self.code()
        XCTAssertEqual(Self.count("provider.search(", in: code), 1, "the search provider is called from more than one place")
        XCTAssertTrue(try Self.block(after: "private func performSearch(", in: code).contains("provider.search("),
                      "the provider call left performSearch")
    }

    func test_performSearch_runsOnlyFromTheDebouncedTask_afterTheFireTimeCheck() throws {
        let code = try Self.code()
        XCTAssertEqual(Self.count("performSearch(", in: code), 2, "performSearch is called from somewhere other than the debounce")
        let debounce = try Self.block(after: "private func debounceSearch(", in: code)
        XCTAssertTrue(debounce.contains(Self.scheduleCheck), "the debounce schedules a search without classifying the text")
        let task = try Self.block(after: "searchTask = Task", in: debounce)
        guard let check = task.range(of: Self.fireCheck), let call = task.range(of: "await performSearch(query)") else {
            return XCTFail("the debounced task must re-read the field before it searches")
        }
        XCTAssertLessThan(check.lowerBound, call.lowerBound, "the fire-time check must come before the search")
    }

    /// The provider is asked for the classified `query` performSearch was given, never the field's raw text.
    func test_theProviderIsAskedForTheClassifiedQuery() throws {
        XCTAssertTrue(try Self.providerIsAskedForQuery(in: Self.code()),
                      "performSearch must take `_ query: String` and pass exactly that to provider.search")
    }

    /// The link row and Add by Link show their failure only while the field still holds the text that failed.
    func test_linkFailures_showOnlyForTheTextThatFailed() throws {
        let code = try Self.code()
        // The message (a failure, or the wait for a profile) is the result's, read only for the text that was added.
        XCTAssertTrue(try Self.block(after: "private func openLink(", in: code)
            .contains("result.message(fieldNow: searchText, added: text)"))
        let addByLink = try Self.block(after: "private func addByLink(", in: code)
        XCTAssertTrue(addByLink.contains("result.message(fieldNow: feedUrl, added: text)"))
        XCTAssertTrue(addByLink.contains("result.clearsField(fieldNow: feedUrl, added: text)"))
    }

    func test_theDebounceRunsOnlyFromTheFieldsOnChange() throws {
        let code = try Self.code()
        XCTAssertEqual(Self.count("debounceSearch(", in: code), 2, "debounceSearch is called from somewhere other than the field")
        XCTAssertTrue(try Self.block(after: ".onChange(of: searchText)", in: code).contains("debounceSearch(newValue)"))
    }

    func test_noOnSubmit_searches() throws {
        XCTAssertEqual(try Self.onSubmitBlocksThatSearch(in: Self.code()), [], "a Return key sends raw text to the provider")
    }

    // MARK: - Self-checks: the scanner must be able to fail

    func test_scanner_reportsAnOnSubmitThatSearches_andPassesOneThatDoesNot() throws {
        let searching = """
        TextField("x", text: $searchText)
            .onSubmit { Task { await performSearch(searchText) } }
        """
        XCTAssertEqual(try Self.onSubmitBlocksThatSearch(in: searching).count, 1)
        let plain = """
        TextField("x", text: $searchText)
            .onSubmit { isFocused.wrappedValue = false }
        """
        XCTAssertEqual(try Self.onSubmitBlocksThatSearch(in: plain), [])
        XCTAssertEqual(Self.count("performSearch(", in: searching), 1)
    }

    func test_scanner_reportsAProviderCallWithRawText() throws {
        let raw = """
        private func performSearch(_ query: String) async {
            outcome = .success(try await provider.search(searchText))
        }
        """
        XCTAssertFalse(try Self.providerIsAskedForQuery(in: raw))
        let classified = """
        private func performSearch(_ query: String) async {
            outcome = .success(try await provider.search(query))
        }
        """
        XCTAssertTrue(try Self.providerIsAskedForQuery(in: classified))
    }

    // MARK: - Source access

    private static func providerIsAskedForQuery(in code: String) throws -> Bool {
        guard code.contains("private func performSearch(_ query: String)") else { return false }
        let body = try block(after: "private func performSearch(", in: code)
        return count("provider.search(", in: body) == 1 && body.contains("provider.search(query)")
    }

    private static func onSubmitBlocksThatSearch(in code: String) throws -> [String] {
        var found: [String] = []
        var start = code.startIndex
        while let range = code.range(of: ".onSubmit", range: start..<code.endIndex) {
            let body = try block(after: ".onSubmit", in: String(code[range.lowerBound...]))
            if searchCalls.contains(where: body.contains) { found.append(body) }
            start = range.upperBound
        }
        return found
    }

    private static func count(_ needle: String, in code: String) -> Int {
        code.components(separatedBy: needle).count - 1
    }

    private static func code() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        // Whole-line comments are dropped, so a comment that quotes a call is not counted as one.
        return source.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// The brace-matched body of the first `{ ... }` after `marker`.
    private static func block(after marker: String, in source: String) throws -> String {
        guard let range = source.range(of: marker),
              let open = source.range(of: "{", range: range.upperBound..<source.endIndex) else {
            throw ScanError.markerNotFound(marker)
        }
        var depth = 1
        var index = open.upperBound
        while depth > 0, index < source.endIndex {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" { depth -= 1 }
            index = source.index(after: index)
        }
        guard depth == 0 else { throw ScanError.unbalancedBraces }
        return String(source[open.upperBound..<index])
    }

    private enum ScanError: Error {
        case markerNotFound(String)
        case unbalancedBraces
    }
}
