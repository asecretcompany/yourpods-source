// YourPodsTests/HomeDownloadedRecordsTests.swift
import XCTest
@testable import YourPods

/// Home's Downloaded preview: not-subscribed downloads fill what the library leaves.
@MainActor
final class HomeDownloadedRecordsTests: XCTestCase {

    private func records(_ n: Int) -> [DownloadRecord] {
        (0..<n).map { DownloadRecord(guid: "r\($0)", title: "R\($0)", podcastTitle: "P", podcastUrl: "",
                                     audioUrl: "https://j.example/\($0).mp3", artworkUrl: nil, durationSeconds: nil,
                                     pubDate: nil, episodeDescription: nil) }
    }

    private struct Case {
        let name: String
        let source: HomeEpisodeSource
        let libraryCount: Int
        let storedCount: Int
        let available: Int
        let expectedGuids: [String]
        let expectedEmpty: Bool
        /// Whether the (costly) not-subscribed list should be built at all.
        let expectedBuilt: Bool
    }

    // MARK: - The decision

    func test_downloadedPreview_decidesTheRecordRowsAndTheEmptyState() {
        let downloaded = HomeEpisodeSource.filter(.downloaded)
        let cases: [Case] = [
            Case(name: "records only: shown, section not empty", source: downloaded, libraryCount: 0, storedCount: 0,
                 available: 3, expectedGuids: ["r0", "r1", "r2"], expectedEmpty: false, expectedBuilt: true),
            Case(name: "the preview cap bounds the fill", source: downloaded, libraryCount: 0, storedCount: 0,
                 available: 7, expectedGuids: ["r0", "r1", "r2", "r3", "r4"], expectedEmpty: false, expectedBuilt: true),
            Case(name: "mixed: records take only the slots the library leaves", source: downloaded, libraryCount: 3,
                 storedCount: 0, available: 4, expectedGuids: ["r0", "r1"], expectedEmpty: false, expectedBuilt: true),
            Case(name: "one slot left", source: downloaded, libraryCount: 4, storedCount: 0, available: 4,
                 expectedGuids: ["r0"], expectedEmpty: false, expectedBuilt: true),
            Case(name: "library fills the preview: no record rows, not built", source: downloaded, libraryCount: 5,
                 storedCount: 0, available: 4, expectedGuids: [], expectedEmpty: false, expectedBuilt: false),
            Case(name: "EDGE: library beyond the cap clamps to nothing, no crash", source: downloaded, libraryCount: 7,
                 storedCount: 0, available: 4, expectedGuids: [], expectedEmpty: false, expectedBuilt: false),
            Case(name: "nothing anywhere: empty", source: downloaded, libraryCount: 0, storedCount: 0, available: 0,
                 expectedGuids: [], expectedEmpty: true, expectedBuilt: true),
            Case(name: "stored rows alone keep the section non-empty", source: downloaded, libraryCount: 0,
                 storedCount: 2, available: 0, expectedGuids: [], expectedEmpty: false, expectedBuilt: true),
            Case(name: "another filter draws no record rows and is empty without library rows",
                 source: .filter(.unplayed), libraryCount: 0, storedCount: 0, available: 3, expectedGuids: [],
                 expectedEmpty: true, expectedBuilt: false),
            Case(name: "a group draws no record rows", source: .group(id: "g"), libraryCount: 0, storedCount: 0,
                 available: 3, expectedGuids: [], expectedEmpty: true, expectedBuilt: false),
            Case(name: "Favorites draws no record rows but keeps its own rows", source: .filter(.favorites),
                 libraryCount: 1, storedCount: 0, available: 3, expectedGuids: [], expectedEmpty: false,
                 expectedBuilt: false),
        ]
        for c in cases {
            var built = false
            let result = EpisodePreviewSection.downloadedPreview(
                source: c.source, libraryCount: c.libraryCount, storedCount: c.storedCount,
                notSubscribed: { built = true; return self.records(c.available) }())
            XCTAssertEqual(result.records.map(\.guid), c.expectedGuids, c.name)
            XCTAssertEqual(result.isEmpty, c.expectedEmpty, c.name)
            XCTAssertEqual(built, c.expectedBuilt, "\(c.name): not-subscribed list built or skipped")
        }
    }

    // MARK: - Wiring

    /// The table proves the decision. This proves `body` draws from it, and from nothing else: the
    /// section reads its record rows and its empty state off the decision's result.
    func test_section_drawsRecordRowsAndTheEmptyStateFromTheDecision() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/Home/EpisodePreviewSection.swift")
        // Comments blanked: the file's doc comments are long.
        let source = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8)))
        XCTAssertTrue(source.contains("Self.downloadedPreview("))
        XCTAssertTrue(source.contains("if downloadedPreview.isEmpty {"))
        XCTAssertTrue(source.contains("ForEach(downloadedPreview.records, id: \\.guid)"))
        XCTAssertTrue(source.contains("DownloadedRecordListRow("))
    }
}
