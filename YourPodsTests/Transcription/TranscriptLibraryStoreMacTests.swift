import XCTest
@testable import YourPods

@MainActor
final class TranscriptLibraryStoreMacTests: XCTestCase {
    func test_loadSnapshotPreservesValidRecordsAndUnreadableCountWithoutFetching() async throws {
        let files = LibraryMemoryFiles()
        let local = TranscriptLocalFileStore(directory: URL(fileURLWithPath: "/memory/library"), fileAccess: files)
        try await local.save(libraryRecord())
        await files.seedUnreadable()
        let library = TranscriptLibraryStore(localFiles: local)
        let snapshot = try await library.loadSnapshot()
        XCTAssertEqual(snapshot.records.count, 1)
        XCTAssertEqual(snapshot.unreadableRecordCount, 1)
        XCTAssertEqual(TranscriptLibrarySearch.findMatches(query: "common", in: snapshot.records).count, 1)
        let bytes = await files.snapshot()
        XCTAssertEqual(bytes.count, 2)
    }

    func test_snapshotSelectsPreferredAvailableSourcePerCompositeEpisode() {
        let publisher = libraryRecord()
        let generated = libraryRecord(source: .generatedOnThisMac)
        let otherFeed = libraryRecord(source: .generatedOnThisMac, feed: "https://two.example/feed")
        for preferred in [false, true] {
            let snapshot = TranscriptLibrarySnapshot(records: [publisher, generated, otherFeed], preferGenerated: preferred)
            XCTAssertEqual(snapshot.records.count, 2)
            XCTAssertEqual(snapshot.records.first { $0.episode.id == publisher.episode.id }?.source, preferred ? .generatedOnThisMac : .publisher)
            XCTAssertEqual(TranscriptLibrarySearch.findMatches(query: "common", in: snapshot.records).count, 2)
        }
    }

    func test_successfulSaveAdvancesCorpusRevisionAndPriorSnapshotStaysImmutable() async throws {
        let files = LibraryMemoryFiles()
        let local = TranscriptLocalFileStore(directory: URL(fileURLWithPath: "/memory/library"), fileAccess: files)
        let library = TranscriptLibraryStore(localFiles: local)
        let first = try await library.loadSnapshot()
        try await local.save(libraryRecord())
        let second = try await library.loadSnapshot()
        XCTAssertGreaterThan(second.revision, first.revision)
        XCTAssertTrue(first.records.isEmpty)
        XCTAssertEqual(second.records.count, 1)
    }
}

extension TranscriptLibraryStoreMacTests {
    // Catches a burst of saves keeping the loader re-reading the whole library without ever finishing.
    func test_loadSnapshotGivesUpRetryingWhileSavesKeepLandingAndStillReturnsWhatItRead() async throws {
        let files = ChurningLibraryFiles()
        let local = TranscriptLocalFileStore(directory: URL(fileURLWithPath: "/memory/library"), fileAccess: files)
        try await local.save(libraryRecord(guid: "seed"))
        // Every listing of the directory is overtaken by another save, for the first ten listings.
        await files.overtakeListings(limit: 10) { index in try? await local.save(libraryRecord(guid: "late-\(index)")) }
        let library = TranscriptLibraryStore(localFiles: local)
        let snapshot = try await library.loadSnapshot()
        let listings = await files.listings
        XCTAssertEqual(listings, TranscriptLibraryStore.maximumSnapshotAttempts, "a bounded number of directory reads")
        XCTAssertFalse(snapshot.records.isEmpty, "the last read is returned rather than nothing")
        // Once the saves stop, the next load sees a settled store and reads it once.
        await files.stopOvertaking()
        let before = await files.listings
        let settled = try await library.loadSnapshot()
        let after = await files.listings
        XCTAssertEqual(after - before, 1)
        XCTAssertGreaterThanOrEqual(settled.records.count, snapshot.records.count)
    }
}

/// A directory that gets another record written between the store's listing and its second revision check.
actor ChurningLibraryFiles: TranscriptFileAccess {
    private var bytes: [URL: Data] = [:]
    private(set) var listings = 0
    private var limit = 0
    private var overtake: (@Sendable (Int) async -> Void)?
    func overtakeListings(limit: Int, _ body: @escaping @Sendable (Int) async -> Void) { self.limit = limit; overtake = body }
    func stopOvertaking() { overtake = nil }
    func read(_ url: URL) async throws -> Data? { bytes[url] }
    func writeAtomically(_ data: Data, to url: URL) async throws { try Task.checkCancellation(); bytes[url] = data }
    func listJSONFiles(in directory: URL) async throws -> [URL] {
        listings += 1
        if let overtake, listings <= limit { await overtake(listings) }
        return bytes.keys.filter { $0.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path }.sorted { $0.path < $1.path }
    }
}

actor LibraryMemoryFiles: TranscriptFileAccess {
    private var bytes: [URL: Data] = [:]
    func read(_ url: URL) async throws -> Data? { bytes[url] }
    func writeAtomically(_ data: Data, to url: URL) async throws { try Task.checkCancellation(); bytes[url] = data }
    func listJSONFiles(in directory: URL) async throws -> [URL] { bytes.keys.filter { $0.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path }.sorted { $0.path < $1.path } }
    func seedUnreadable() { bytes[URL(fileURLWithPath: "/memory/library/broken.json")] = Data("broken".utf8) }
    func snapshot() -> [URL: Data] { bytes }
}
