import XCTest
@testable import YourPods

/// Which group each download belongs in on the Downloads screen.
final class DownloadsLibraryTests: XCTestCase {

    private func record(_ guid: String) -> DownloadRecord {
        DownloadRecord(guid: guid, title: guid, podcastTitle: "P", podcastUrl: "", audioUrl: "https://i.example/\(guid).mp3",
                       artworkUrl: nil, durationSeconds: nil, pubDate: nil, episodeDescription: nil)
    }

    func test_make_recordedDownloadIsNotSubscribed_notUnknown() {
        let library = DownloadsLibrary.make(downloadedGuids: ["lib", "single", "mystery"],
                                            libraryGuids: ["lib", "notDownloaded"],
                                            records: ["single": record("single"), "lib": record("lib")])

        XCTAssertEqual(library.libraryGuids, ["lib"])
        XCTAssertEqual(library.notSubscribed.map(\.guid), ["single"],
                       "the reported bug: a download of a show you don't follow has a record and must be listed")
        XCTAssertEqual(library.unknownGuids, ["mystery"],
                       "only what nothing can name is unknown, so Delete Unknown Files never deletes a playable episode")
    }

    func test_make_aRecordWithoutAFileIsNotListed() {
        let library = DownloadsLibrary.make(downloadedGuids: [], libraryGuids: [],
                                            records: ["inFlight": record("inFlight")])

        XCTAssertTrue(library.notSubscribed.isEmpty, "a record for a download still in flight isn't a downloaded episode")
        XCTAssertTrue(library.unknownGuids.isEmpty)
    }

    func test_sorted_genericOrdersRecordsByDateThenGuid() {
        // Input order differs from the expected order, so a pass-through can't satisfy the assertion.
        let records = [record("a"), record("c"), record("b")]
        let dates: [String: Date] = ["a": Date(timeIntervalSince1970: 100), "b": Date(timeIntervalSince1970: 300)]

        let sorted = DownloadsOrder.sorted(records, guid: \.guid, by: .dateAdded,
                                           downloadDate: { dates[$0] }, fileSize: { _ in 0 })

        XCTAssertEqual(sorted.map(\.guid), ["b", "a", "c"], "newest first; an unreadable date sorts last")
    }
}
