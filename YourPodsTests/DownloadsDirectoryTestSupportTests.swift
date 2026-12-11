import XCTest
@testable import YourPods

/// `DownloadsDirectoryTestSupport` is the reader behind every download test's
/// cleanup and behind every `XCTAssertNil(pendingEntries()[guid])` /
/// `XCTAssertNil(manifestEntries()[guid])` row in the suite.
///
/// Both readers used to answer `[:]` for *any* problem — file absent, file
/// unreadable, file present but undecodable — because the whole read was one
/// `try?` chain. "Absent" is a legitimate answer; "present but I could not
/// parse it" is not, and answering `[:]` there is the worst possible failure
/// mode for a test helper:
///
/// - every `XCTAssertNil(pendingEntries()[guid])` passes vacuously,
/// - `test_zzz_thisClassLeavesNoPendingResidue` passes vacuously,
/// - `removeArtifacts(forGuids:)` becomes a silent no-op, so the residue it
///   exists to remove is left behind *and* reported as removed.
///
/// A field renamed on `DownloadManager.PendingProtectedDownload` is enough to
/// trigger all three at once. This class pins the loud-failure behaviour, and
/// the positive controls that stop it from being loud about nothing.
final class DownloadsDirectoryTestSupportTests: XCTestCase {

    /// The real on-disk bytes of the two files this class overwrites, so a
    /// planted corruption cannot outlive the test that planted it. `nil` means
    /// the file did not exist and must not exist afterwards either.
    private var pendingBackup: Data?
    private var manifestBackup: Data?
    private var recordsBackup: Data?
    private var pendingExisted = false
    private var manifestExisted = false
    private var recordsExisted = false

    override func setUp() {
        super.setUp()
        pendingBackup = try? Data(contentsOf: DownloadsDirectoryTestSupport.pendingURL)
        pendingExisted = pendingBackup != nil
        manifestBackup = try? Data(contentsOf: DownloadsDirectoryTestSupport.manifestURL)
        manifestExisted = manifestBackup != nil
        recordsBackup = try? Data(contentsOf: DownloadsDirectoryTestSupport.recordsURL)
        recordsExisted = recordsBackup != nil
    }

    override func tearDown() {
        restore(pendingBackup, existed: pendingExisted, at: DownloadsDirectoryTestSupport.pendingURL)
        restore(manifestBackup, existed: manifestExisted, at: DownloadsDirectoryTestSupport.manifestURL)
        restore(recordsBackup, existed: recordsExisted, at: DownloadsDirectoryTestSupport.recordsURL)
        super.tearDown()
    }

    private func restore(_ data: Data?, existed: Bool, at url: URL) {
        if existed, let data {
            try? data.write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func plant(_ bytes: Data, at url: URL) {
        try? FileManager.default.createDirectory(
            at: DownloadsDirectoryTestSupport.downloadsDirectory, withIntermediateDirectories: true)
        try? bytes.write(to: url, options: .atomic)
    }

    // MARK: - Present but undecodable must be loud

    func test_pendingEntries_reportsAFailure_whenTheFileIsPresentButUndecodable() {
        plant(Data(#"{"guid": {"audioUrl": 42}}"#.utf8), at: DownloadsDirectoryTestSupport.pendingURL)

        XCTExpectFailure(
            "a present-but-undecodable _pending.json must be reported — answering [:] makes every " +
            "pending assertion in the suite pass vacuously and turns removeArtifacts into a no-op"
        ) {
            _ = DownloadsDirectoryTestSupport.pendingEntries()
        }
    }

    func test_manifestEntries_reportsAFailure_whenTheFileIsPresentButUndecodable() {
        plant(Data("this is not json".utf8), at: DownloadsDirectoryTestSupport.manifestURL)

        XCTExpectFailure(
            "a present-but-undecodable _manifest.json must be reported — same vacuous-pass shape " +
            "as _pending.json, and it also silently spares the file removeArtifacts should delete"
        ) {
            _ = DownloadsDirectoryTestSupport.manifestEntries()
        }
    }

    // MARK: - Positive controls (a reader that always shouts is no better)

    func test_pendingEntries_isSilentAndEmpty_whenTheFileDoesNotExist() {
        try? FileManager.default.removeItem(at: DownloadsDirectoryTestSupport.pendingURL)

        // No XCTExpectFailure: "there is nothing pending" is a real answer, and
        // a helper that fails the run for it would fail every clean simulator.
        XCTAssertTrue(DownloadsDirectoryTestSupport.pendingEntries().isEmpty)
    }

    func test_pendingEntries_decodesAWellFormedFile() {
        plant(Data(#"{"g1":{"audioUrl":"https://e/1.mp3","podcastUrl":"https://f.xml","privacyMode":true}}"#.utf8),
              at: DownloadsDirectoryTestSupport.pendingURL)

        let entries = DownloadsDirectoryTestSupport.pendingEntries()
        XCTAssertEqual(entries["g1"]?.audioUrl, "https://e/1.mp3")
        XCTAssertEqual(entries["g1"]?.podcastUrl, "https://f.xml")
        XCTAssertEqual(entries["g1"]?.privacyMode, true)
    }

    func test_recordGuids_reportsAFailure_whenTheFileIsPresentButNotAJSONObject() {
        plant(Data("this is not json".utf8), at: DownloadsDirectoryTestSupport.recordsURL)

        XCTExpectFailure("a present-but-undecodable _download_records.json must be reported, or removeArtifacts becomes a silent no-op") {
            _ = DownloadsDirectoryTestSupport.recordGuids()
        }
    }

    func test_recordGuids_isSilentAndEmpty_whenTheFileDoesNotExist() {
        try? FileManager.default.removeItem(at: DownloadsDirectoryTestSupport.recordsURL)

        XCTAssertTrue(DownloadsDirectoryTestSupport.recordGuids().isEmpty)
    }

    func test_removeArtifacts_stripsTheRecordRowsOfTheGivenGuidsOnly() {
        plant(Data(#"{"keep":{"guid":"keep"},"drop":{"guid":"drop"}}"#.utf8), at: DownloadsDirectoryTestSupport.recordsURL)

        DownloadsDirectoryTestSupport.removeArtifacts(forGuids: ["drop"])

        XCTAssertEqual(DownloadsDirectoryTestSupport.recordGuids(), ["keep"])
    }

    func test_manifestEntries_decodesAWellFormedFile() {
        plant(Data(#"{"g1":"abc123.mp3"}"#.utf8), at: DownloadsDirectoryTestSupport.manifestURL)

        XCTAssertEqual(DownloadsDirectoryTestSupport.manifestEntries()["g1"], "abc123.mp3")
    }
}
