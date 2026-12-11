import XCTest
@testable import YourPods

final class LibraryViewPreferencesTests: XCTestCase {

    private let defaults = UserDefaults.standard
    private let keys = ["libraryLens", "libraryEpisodeArrangement",
                        "episodeSwipeLeading", "episodeSwipeTrailing", "libraryFilter"]

    override func setUp() {
        super.setUp()
        keys.forEach { defaults.removeObject(forKey: $0) }
    }
    override func tearDown() {
        keys.forEach { defaults.removeObject(forKey: $0) }
        super.tearDown()
    }

    func test_defaults() {
        let s = SettingsManager()
        XCTAssertEqual(s.libraryLens, .podcasts, "Library must default to the podcast lens")
        XCTAssertEqual(s.libraryFilter, .all)
        XCTAssertEqual(s.libraryEpisodeArrangement, .newest)
        XCTAssertEqual(s.episodeSwipeLeading, .playNext)
        XCTAssertEqual(s.episodeSwipeTrailing, .addToQueue)
    }

    func test_persistsRoundTrip() {
        let s = SettingsManager()
        s.libraryLens = .episodes
        s.libraryFilter = .favorites
        s.libraryEpisodeArrangement = .byShow
        s.episodeSwipeLeading = .markPlayed
        s.episodeSwipeTrailing = .playNow

        let reloaded = SettingsManager()
        XCTAssertEqual(reloaded.libraryLens, .episodes)
        XCTAssertEqual(reloaded.libraryFilter, .favorites)
        XCTAssertEqual(reloaded.libraryEpisodeArrangement, .byShow)
        XCTAssertEqual(reloaded.episodeSwipeLeading, .markPlayed)
        XCTAssertEqual(reloaded.episodeSwipeTrailing, .playNow)
    }

    // Unknown/garbage persisted value falls back to the default, never crashes.
    func test_unknownRawValueFallsBackToDefault() {
        defaults.set("garbage", forKey: "libraryLens")
        XCTAssertEqual(SettingsManager().libraryLens, .podcasts)
    }

    // MARK: - Remembered filter

    /// An unknown raw value reads as All, and the getter never rewrites it (the lens's pattern).
    func test_libraryFilter_unknownRawReadsAsAll_andIsNotRewritten() {
        defaults.set("garbage", forKey: "libraryFilter")
        XCTAssertEqual(SettingsManager().libraryFilter, .all)
        XCTAssertEqual(defaults.string(forKey: "libraryFilter"), "garbage",
                       "the getter must not write the fallback back")
    }

    func test_libraryFilter_storesTheRawValueUnderTheDocumentedKey() {
        SettingsManager().libraryFilter = .inProgress
        XCTAssertEqual(defaults.string(forKey: "libraryFilter"), "In Progress")
    }

    /// Groups without any groups shows All; everything else is itself.
    func test_shown_groupsWithoutGroups_isAll() {
        let table: [(LibraryView.LibraryFilter, Bool, LibraryView.LibraryFilter)] = [
            (.groups, false, .all),
            (.groups, true, .groups),
            (.unplayed, false, .unplayed),
            (.favorites, true, .favorites),
            (.all, false, .all),
        ]
        for (stored, hasGroups, expected) in table {
            XCTAssertEqual(stored.shown(hasGroups: hasGroups), expected,
                           "\(stored) hasGroups=\(hasGroups)")
        }
    }

    /// Device-local: the filter is not part of the settings payload that syncs.
    func test_libraryFilter_isNotSynced() {
        let s = SettingsManager()
        s.libraryFilter = .favorites
        let keys = s.asProfilePayload().keys
        XCTAssertFalse(keys.contains { $0.contains("libraryFilter") }, "keys: \(keys.sorted())")
    }

    // MARK: - LibraryView keeps no filter state of its own

    /// The violations in a `LibraryView.swift` text: a `@State` of type `LibraryFilter`, and a missing
    /// `settingsManager.libraryFilter =` write in `applyPendingLibraryFilter` or the chip's action.
    static func filterStateViolations(in source: String) -> [String] {
        let text = SourceScanning.prepared(source)
        let flat = String(text)
        var out: [String] = []
        let stateOfFilter = try! NSRegularExpression(pattern: #"@State[^\n]*LibraryFilter"#)
        if stateOfFilter.firstMatch(in: flat, range: NSRange(flat.startIndex..., in: flat)) != nil {
            out.append("a @State declaration has type LibraryFilter")
        }
        let write = try! NSRegularExpression(pattern: #"settingsManager\.libraryFilter\s*=(?!=)"#)
        func hasWrite(afterMarker marker: String, opener: Character) -> Bool {
            guard let at = SourceScanning.indices(of: marker, in: text).first,
                  let open = text[at...].firstIndex(of: opener),
                  let close = SourceScanning.matching(text, open: open) else { return false }
            let body = String(text[open...close])
            return write.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)) != nil
        }
        if !hasWrite(afterMarker: "func applyPendingLibraryFilter", opener: "{") {
            out.append("applyPendingLibraryFilter does not write settingsManager.libraryFilter")
        }
        // The write must sit in the chip Button's action: the first `{` after the first `Button` that
        // follows the ForEach, not anywhere in the ForEach closure.
        var chipWrites = false
        if let forEach = SourceScanning.indices(of: "ForEach(LibraryFilter.allCases", in: text).first,
           let button = SourceScanning.indices(of: "Button", in: Array(text[forEach...])).first,
           let open = text[(forEach + button)...].firstIndex(of: "{"),
           let close = SourceScanning.matching(text, open: open) {
            let body = String(text[open...close])
            chipWrites = write.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)) != nil
        }
        if !chipWrites {
            out.append("the filter chip's action does not write settingsManager.libraryFilter")
        }
        return out
    }

    /// `filteredSubscriptions` runs at least once per render, and `filterMode` is a `UserDefaults`
    /// read, so the per-episode `contains { }` closure must use a local read once before the switch.
    static func filteredSubscriptionsClosureViolations(in source: String) -> [String] {
        let text = SourceScanning.prepared(source)
        guard let at = SourceScanning.indices(of: "var filteredSubscriptions", in: text).first,
              let open = text[at...].firstIndex(of: "{"),
              let close = SourceScanning.matching(text, open: open) else {
            return ["filteredSubscriptions not found"]
        }
        let function = Array(text[open...close])
        guard let contains = SourceScanning.indices(of: "contains", in: function).first,
              let inner = function[contains...].firstIndex(of: "{"),
              let innerClose = SourceScanning.matching(function, open: inner) else {
            return ["filteredSubscriptions has no contains { } closure"]
        }
        let body = String(function[inner...innerClose])
        return body.contains("filterMode") ? ["the per-episode contains { } closure reads filterMode"] : []
    }

    func test_filteredSubscriptions_readsTheFilterOncePerPass() throws {
        let url = SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/Views/LibraryView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(Self.filteredSubscriptionsClosureViolations(in: source), [])
    }

    /// Negative controls: the scanner fails on the per-episode read and passes on a hoisted local.
    func test_filteredSubscriptionsScanner_flagsAPerEpisodeRead() {
        let hoisted = """
        var filteredSubscriptions: [Podcast] {
            let filter = filterMode
            switch filter {
            case .unplayed:
                podcasts = podcasts.filter { podcast in
                    podcast.episodes.contains { LibraryEpisodeList.matches($0, filter: filter) }
                }
            default: break
            }
            return podcasts
        }
        """
        XCTAssertEqual(Self.filteredSubscriptionsClosureViolations(in: hoisted), [])
        let perEpisode = hoisted.replacingOccurrences(of: "filter: filter)", with: "filter: filterMode)")
        XCTAssertEqual(Self.filteredSubscriptionsClosureViolations(in: perEpisode).count, 1)
        XCTAssertEqual(Self.filteredSubscriptionsClosureViolations(in: "struct V {}").count, 1)
    }

    func test_libraryView_keepsNoFilterState() throws {
        let url = SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/Views/LibraryView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(Self.filterStateViolations(in: source), [])
    }

    /// Negative controls: the scanner must be able to fail on each of the three shapes.
    func test_filterStateScanner_flagsEachBrokenShape() {
        let good = """
        struct V {
            @State private var searchText = ""
            private var filterMode: LibraryFilter { settingsManager.libraryFilter }
            var chips: some View {
                ForEach(LibraryFilter.allCases, id: \\.self) { filter in
                    Button { withAnimation { settingsManager.libraryFilter = filter } } label: { Text("x") }
                }
            }
            private func applyPendingLibraryFilter() {
                settingsManager.libraryFilter = requested
            }
        }
        """
        XCTAssertEqual(Self.filterStateViolations(in: good), [])
        let withState = good.replacingOccurrences(of: "@State private var searchText = \"\"",
                                                  with: "@State private var filterMode: LibraryFilter = .all")
        XCTAssertEqual(Self.filterStateViolations(in: withState).count, 1)
        let drainBroken = good.replacingOccurrences(of: "settingsManager.libraryFilter = requested",
                                                    with: "settingsManager.libraryFilter == requested")
        XCTAssertEqual(Self.filterStateViolations(in: drainBroken).count, 1)
        let outsideButton = good.replacingOccurrences(
            of: "Button { withAnimation { settingsManager.libraryFilter = filter } } label: { Text(\"x\") }",
            with: "Button { withAnimation { localFilter = filter } } label: { Text(\"x\") }\n                    .onAppear { settingsManager.libraryFilter = filter }")
        XCTAssertNotEqual(outsideButton, good)
        XCTAssertEqual(Self.filterStateViolations(in: outsideButton).count, 1,
                       "a write outside the chip Button's action must not count")
        let chipBroken = good.replacingOccurrences(of: "settingsManager.libraryFilter = filter",
                                                   with: "localFilter = filter")
        XCTAssertEqual(Self.filterStateViolations(in: chipBroken).count, 1)
    }
}
