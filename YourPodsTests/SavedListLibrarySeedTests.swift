import XCTest

/// R27: `\.savedListLibrary` is seeded beside `\.ultraStore` everywhere the store is seeded.
///
/// On macOS a `.sheet` is a separate window that inherits no environment, custom keys included (`AppEnvironmentModifier.swift`), so
/// every presenter that carries `\.ultraStore` into a sheet reads its own value and seeds it on the sheet. Add to Playlist reads the
/// optional key `\.savedListLibrary` from inside those sheets (the episode page, the full player, the Ultra clip menu), so it travels
/// the same way: with no allow-list, because a seed is harmless where nothing reads it and the rule stays one line long. A presenter
/// that seeds the Ultra store and not the library leaves a Mac sheet with no Add to Playlist and nothing to say so.
///
/// Source scans in the shape of `UltraSheetInjectionTests`, whose chain parser they reuse. Planted sources prove each scan can fail.
@MainActor
final class SavedListLibrarySeedTests: XCTestCase {

    static let ultraSeed = ".environment(\\.ultraStore,"
    static let librarySeed = ".environment(\\.savedListLibrary,"
    /// The most characters (whitespace removed) that may sit between an Ultra seed and the library seed beside it: room for the
    /// `\.ultraRun` or `\.transcriptPresentation` seed that follows the store in some chains, and not enough to reach another chain.
    static let besideReach = 200

    // MARK: Reading the source

    /// Code only (comments and string text blanked), whitespace removed.
    private static func squeezed(_ source: String) -> String {
        String(SourceScanning.masked(source)).filter { !$0.isWhitespace }
    }

    /// Where each occurrence of `needle` starts, as offsets into `text`.
    private static func offsets(of needle: String, in text: String) -> [Int] {
        var found: [Int] = []
        var from = text.startIndex
        while let range = text.range(of: needle, range: from..<text.endIndex) {
            found.append(text.distance(from: text.startIndex, to: range.lowerBound))
            from = range.upperBound
        }
        return found
    }

    /// What a file's seeds get wrong, one sentence each. The scan covers every file that seeds `\.ultraStore` or presents
    /// `AddToSavedListSheet(`; any other file has nothing to check.
    ///
    /// - Each `\.ultraStore` seed has a `\.savedListLibrary` seed after it, before the next Ultra seed, within `besideReach`.
    /// - The library seeds number the Ultra seeds plus the sheets this file presents: each `AddToSavedListSheet(` chain carries its
    ///   own, which the first rule cannot tell from a pair's.
    /// - Each `AddToSavedListSheet(` chain seeds the library.
    static func seedProblems(in source: String) throws -> [String] {
        let code = squeezed(source)
        let ultra = offsets(of: ultraSeed, in: code)
        let library = offsets(of: librarySeed, in: code)
        let sheets = try EpisodeDetailSheetEnvironmentParityTests.modifierChains(
            afterConstructorCall: "AddToSavedListSheet(", in: String(SourceScanning.masked(source))).map { $0.filter { !$0.isWhitespace } }
        // A file that seeds neither the store nor a sheet is out of scope: previews and `AppEnvironmentModifier` seed the library alone.
        guard !ultra.isEmpty || !sheets.isEmpty else { return [] }
        var out: [String] = []
        for (index, start) in ultra.enumerated() {
            let nextUltra = index + 1 < ultra.count ? ultra[index + 1] : Int.max
            let beside = library.first { $0 > start }
            guard let beside, beside < nextUltra, beside - start <= besideReach else {
                out.append("the \\.ultraStore seed number \(index + 1) has no \\.savedListLibrary seed beside it")
                continue
            }
        }
        if library.count != ultra.count + sheets.count {
            out.append("\(library.count) \\.savedListLibrary seeds for \(ultra.count) \\.ultraStore seeds and \(sheets.count) AddToSavedListSheet( presentations: they must add up")
        }
        for (index, chain) in sheets.enumerated() where !chain.contains(librarySeed) {
            out.append("the AddToSavedListSheet( chain number \(index + 1) does not seed \\.savedListLibrary")
        }
        return out
    }

    // MARK: The app

    func test_everyUltraStoreSeed_hasTheLibrarySeedBesideIt() throws {
        var found = 0
        var files = 0
        var problems: [String] = []
        for file in try SourceScanning.swiftSources(under: ["YourPods/YourPods"]) {
            let seeds = Self.offsets(of: Self.ultraSeed, in: Self.squeezed(file.text)).count
            found += seeds
            if seeds > 0 { files += 1 }
            for problem in try Self.seedProblems(in: file.text) { problems.append("\(file.path): \(problem)") }
        }
        XCTAssertGreaterThanOrEqual(found, 30, "the scan found \(found) \\.ultraStore seeds: a scan that finds none passes vacuously")
        XCTAssertGreaterThanOrEqual(files, 18, "the scan found seeds in \(files) files")
        XCTAssertEqual(problems, [], "every place that seeds \\.ultraStore seeds \\.savedListLibrary beside it (R27)")
    }

    // MARK: The scan can fail

    func test_theScan_catchesEachPlantedDefect() throws {
        let rows: [(source: String, expected: Int, why: String)] = [
            ("""
             Thing().environment(\\.ultraStore, ultraStore).environment(\\.savedListLibrary, savedListLibrary)
             """, 0, "a pair is clean"),
            ("""
             Thing()
                 .environment(\\.ultraStore, ultraStore)
                 .environment(\\.ultraRun, ultraRun)
                 .environment(\\.savedListLibrary, savedListLibrary)
             """, 0, "the run seed may sit between the pair"),
            ("""
             Thing()
                 .environment(\\.ultraStore, ultraStore)
                 .environment(\\.transcriptPresentation, transcriptPresentation)
                 .environment(\\.savedListLibrary, savedListLibrary)
             """, 0, "so may another seed, within reach"),
            ("""
             Thing().environment(\\.ultraStore, ultraStore)
             """, 2, "an Ultra seed with no library seed: it has none beside it, and the seeds do not add up"),
            ("""
             A().environment(\\.ultraStore, ultraStore)
             B().environment(\\.ultraStore, ultraStore).environment(\\.savedListLibrary, savedListLibrary)
             """, 2, "a library seed after the next chain's Ultra seed does not pair the first"),
            ("""
             A().environment(\\.ultraStore, ultraStore)
             // a long gap
             \(String(repeating: "    .padding()\n", count: 40))
             .environment(\\.savedListLibrary, savedListLibrary)
             """, 1, "a library seed too far away is not beside it"),
            ("""
             // Thing().environment(\\.ultraStore, ultraStore)
             let sample = "Thing().environment(\\\\.ultraStore, ultraStore)"
             """, 0, "a seed in a comment or a string is not a seed"),
            ("""
             .sheet(item: $item) { item in
                 AddToSavedListSheet(draft: item.draft)
             }
             """, 2, "a sheet presented with no seed: its chain has none, and the seeds do not add up"),
            ("""
             .sheet(item: $item) { item in
                 AddToSavedListSheet(draft: item.draft)
                     .environment(\\.savedListLibrary, savedListLibrary)
             }
             """, 0, "a sheet with its seed is clean, with no Ultra seed at all"),
            ("""
             .sheet(item: $item) { item in
                 AddToSavedListSheet(draft: item.draft)
                     .environment(\\.savedListLibrary, savedListLibrary)
             }
             Other().environment(\\.ultraStore, ultraStore)
             """, 2, "a sheet's seed is not the Ultra seed's pair"),
        ]
        for row in rows {
            XCTAssertEqual(try Self.seedProblems(in: row.source).count, row.expected, row.why)
        }
    }
}
