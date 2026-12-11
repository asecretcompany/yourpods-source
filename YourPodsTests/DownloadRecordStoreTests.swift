import XCTest
@testable import YourPods

/// The record methods of `DownloadSourceMetadataStore`.
@MainActor
final class DownloadRecordStoreTests: DownloadRecordTestCase {

    private func record(_ guid: String, title: String = "T") -> DownloadRecord {
        DownloadRecordFixtures.record(guid, title: title)
    }

    // MARK: - The three methods

    func test_upsertRecords_mergesByGuid_andRoundTripsEveryField() async throws {
        let fixture = try makeFixture()
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        var full = record("a", title: "First")
        full.artworkUrl = "https://e.example/a.jpg"
        full.durationSeconds = 90
        full.pubDate = DownloadRecordFixtures.created
        full.privacyMode = true
        full.cellularAllowed = false
        full.capturedCleanupPolicy = .afterOneWeek
        full.failure = .serverRefused(statusCode: 404)
        full.isPaused = true

        try await store.upsertRecords([full, record("b")])
        var stored = try await store.records()
        XCTAssertEqual(stored, ["a": full, "b": record("b")])

        try await store.upsertRecords([record("a", title: "Second"), record("c")])
        stored = try await store.records()
        XCTAssertEqual(Set(stored.keys), ["a", "b", "c"], "an upsert merges by guid and keeps the other rows")
        XCTAssertEqual(stored["a"]?.title, "Second")

        let file = fixture.directory.appendingPathComponent(DownloadRecordFixtures.recordsFilename)
        let raw = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: [String: Any]])
        XCTAssertEqual(raw["b"]?["createdAt"] as? String, "2023-11-14T22:13:20Z",
                       "the file stores .iso8601 dates")
    }

    func test_removeRecords_removesOnlyTheNamedGuids_andWritesNothingWhenNothingMatches() async throws {
        let fixture = try makeFixture()
        let probe = DownloadRecordsFileProbe()
        let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: probe)
        try await store.upsertRecords([record("a"), record("b"), record("c")])

        try await store.removeRecords(guids: ["a", "absent"])
        let remaining = try await DownloadRecordFixtures.onDisk(in: fixture.directory)
        XCTAssertEqual(Set(remaining.keys), ["b", "c"])

        let writesBefore = await probe.writes.count
        try await store.removeRecords(guids: ["absent"])
        let writesAfter = await probe.writes.count
        XCTAssertEqual(writesAfter, writesBefore, "a call that removes nothing must not rewrite the file")
    }

    func test_records_ofAMissingFile_isEmpty() async throws {
        let fixture = try makeFixture()
        let stored = try await DownloadSourceMetadataStore(directory: fixture.directory).records()
        XCTAssertEqual(stored, [:])
    }

    func test_records_ofACorruptFile_isEmptyNotAThrow_andTheNextUpsertReplacesIt() async throws {
        let fixture = try makeFixture()
        let file = fixture.directory.appendingPathComponent(DownloadRecordFixtures.recordsFilename)
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        for corrupt in ["not json", "[1, 2, 3]", #"{"a":{"guid":"a"}}"#] {
            try Data(corrupt.utf8).write(to: file)
            let stored = try await store.records()
            XCTAssertEqual(stored, [:], "\(corrupt): lost display metadata must never throw or remove audio")
        }

        try await store.upsertRecords([record("fresh")])
        let after = try await store.records()
        XCTAssertEqual(Set(after.keys), ["fresh"])
    }

    func test_recordWrites_leaveManifestAndProvenanceBytesAlone() async throws {
        let fixture = try makeFixture()
        try fixture.seed()
        let manifestBefore = try Data(contentsOf: fixture.manifestURL)
        let sourcesBefore = try Data(contentsOf: fixture.sourcesURL)
        let store = DownloadSourceMetadataStore(directory: fixture.directory)

        try await store.upsertRecords([record(fixture.guid)])
        try await store.removeRecords(guids: [fixture.guid])

        XCTAssertEqual(try Data(contentsOf: fixture.manifestURL), manifestBefore)
        XCTAssertEqual(try Data(contentsOf: fixture.sourcesURL), sourcesBefore)
    }

    func test_recordOnlyWrites_takeTheMapsLeaseAlone_soAHeldSourceLeaseDoesNotBlockThem() async throws {
        let fixture = try makeFixture()
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let gate = DownloadTestGate()
        let entered = expectation(description: "a GUID's source lease is held")
        let holder = Task {
            try await store.withSourceLease(guid: fixture.guid) { entered.fulfill(); await gate.wait() }
        }
        await fulfillment(of: [entered], timeout: 2)
        let wrote = expectation(description: "a record write for that GUID finishes while its lease is held")
        let writer = Task {
            try await store.upsertRecords([record(fixture.guid)])
            wrote.fulfill()
        }

        await fulfillment(of: [wrote], timeout: 2)

        await gate.open()
        try await holder.value
        try await writer.value
        let stored = try await store.records()
        XCTAssertNotNil(stored[fixture.guid], "a request-time record must not wait behind a GUID's audio install")
    }

    // MARK: - A user delete

    func test_userDelete_removesManifestProvenanceAndRecordTogether() async throws {
        let fixture = try makeFixture()
        try fixture.seed()
        try DownloadRecordFixtures.writeRecordsFile([record(fixture.guid), record("other")], in: fixture.directory)
        let store = DownloadSourceMetadataStore(directory: fixture.directory)

        try await store.deleteDownload(guid: fixture.guid)

        XCTAssertNil(try fixture.manifest()[fixture.guid])
        XCTAssertNil(try fixture.sources()[fixture.guid])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.audio.path))
        let stored = try await store.records()
        XCTAssertNil(stored[fixture.guid], "the record goes with the file it describes")
        XCTAssertNotNil(stored["other"])
    }

    func test_userDelete_ofAGuidWithNoFile_leavesItsRecord_andAFallbackFileCountsAsAFile() async throws {
        let fixture = try makeFixture()
        try DownloadRecordFixtures.writeRecordsFile([record("inFlight"), record("unlisted")], in: fixture.directory)
        let store = DownloadSourceMetadataStore(directory: fixture.directory)

        try await store.deleteDownload(guid: "inFlight")
        var stored = try await store.records()
        XCTAssertNotNil(stored["inFlight"],
                        "no manifest row and no file: this is a download in flight, and its record is not this delete's to remove")

        // A file the manifest does not list but the caller names is still a file.
        let unlisted = fixture.directory.appendingPathComponent("unlisted.mp3")
        try fixture.oldBytes.write(to: unlisted)
        try await store.deleteDownload(guid: "unlisted", fileURL: unlisted)
        stored = try await store.records()
        XCTAssertNil(stored["unlisted"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: unlisted.path))
    }

    func test_failedDelete_restoresManifestProvenanceAndRecordTogether() async throws {
        for fault in [DownloadRecordsFileProbe.Fault.throwError, .cancelCaller] {
            let fixture = try makeFixture()
            let identity = try fixture.seed()
            try DownloadRecordFixtures.writeRecordsFile([record(fixture.guid, title: "Keep me"), record("other")],
                                                        in: fixture.directory)
            // Fire after the LAST write the transaction makes, so all three files have been rewritten.
            let probe = DownloadRecordsFileProbe(faultAfterWriting: "_manifest.json", fault: fault)
            let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: probe)

            let deletion = Task { try await store.deleteDownload(guid: fixture.guid) }
            do {
                try await deletion.value
                XCTFail("\(fault): a failed transaction cannot report success")
            } catch {
                if fault == .cancelCaller { XCTAssertTrue(error is CancellationError, "\(fault): \(error)") }
            }

            // Not vacuous: the transaction had already rewritten the record when it failed.
            let atFault = await probe.recordsAtFault
            let rewritten = try XCTUnwrap(atFault, "\(fault): the fault never fired after a records write")
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let duringTransaction = try decoder.decode([String: DownloadRecord].self, from: rewritten)
            XCTAssertNil(duringTransaction[fixture.guid], "\(fault): the record was removed before the failure")

            // All three are back, and the audio was never touched.
            XCTAssertEqual(try fixture.manifest()[fixture.guid], fixture.audio.lastPathComponent, "\(fault)")
            XCTAssertEqual(try fixture.sources()[fixture.guid], identity, "\(fault)")
            let restored = try await DownloadRecordFixtures.onDisk(in: fixture.directory)
            XCTAssertEqual(restored[fixture.guid]?.title, "Keep me", "\(fault)")
            XCTAssertNotNil(restored["other"], "\(fault)")
            XCTAssertEqual(try Data(contentsOf: fixture.audio), fixture.oldBytes, "\(fault)")
        }
    }

    // MARK: - Launch repair

    func test_repair_keepsTheRecord_whenItDropsTheFileOrTheProvenanceRowItCovers() async throws {
        enum Damage: CaseIterable { case undersizedAudio, missingAudio, provenanceWithoutManifestRow }
        for damage in Damage.allCases {
            let fixture = try makeFixture()
            try fixture.seed()
            switch damage {
            case .undersizedAudio: try Data("bad".utf8).write(to: fixture.audio)
            case .missingAudio: try FileManager.default.removeItem(at: fixture.audio)
            case .provenanceWithoutManifestRow: try fixture.write([String: String](), to: fixture.manifestURL)
            }
            try DownloadRecordFixtures.writeRecordsFile([record(fixture.guid, title: "Keep me"), record("other")],
                                                        in: fixture.directory)
            let probe = DownloadRecordsFileProbe()
            let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: probe)

            let files = try await store.initializeAndRepair()

            // Not vacuous: repair really dropped this download.
            XCTAssertNil(files[fixture.guid], "\(damage)")
            XCTAssertNil(try fixture.manifest()[fixture.guid], "\(damage)")
            XCTAssertNil(try fixture.sources()[fixture.guid], "\(damage)")
            let stored = try await DownloadRecordFixtures.onDisk(in: fixture.directory)
            XCTAssertEqual(stored[fixture.guid]?.title, "Keep me",
                           "\(damage): the record stays, so the episode shows as Failed with Retry instead of vanishing")
            XCTAssertNotNil(stored["other"])
            let reads = await probe.reads
            let writes = await probe.writes
            XCTAssertFalse((reads + writes).contains(DownloadRecordFixtures.recordsFilename),
                           "\(damage): launch repair never reads or writes the records file")
        }
    }

    // MARK: - Provenance reads

    /// Verifying every downloaded file read and decoded the whole provenance file once per file (N downloads, N reads
    /// of an N-row file), and Siri and passage playback wait for that. The decoded map is reused while the file is
    /// unchanged, and read again the moment it changes.
    func test_verifiedIdentity_readsTheProvenanceFileOncePerVersion_notOncePerDownload() async throws {
        let fixture = try makeFixture()
        let identity = try fixture.seed()
        let probe = DownloadRecordsFileProbe()
        let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: probe)

        for _ in 0..<30 {
            let verified = try await store.verifiedIdentity(guid: fixture.guid, fileURL: fixture.audio)
            XCTAssertEqual(verified, identity)
        }
        let reads = await probe.reads.filter { $0 == "_transcript_sources.json" }.count
        XCTAssertEqual(reads, 1, "30 verifications of an unchanged file are one read")

        // A change to the file (here an atomic replace, as every writer does) is seen by the next call.
        let changed = DownloadSourceIdentity(podcastURL: fixture.feed, originalAudioURL: "https://original.example/other.mp3",
                                             fileSizeBytes: identity.fileSizeBytes,
                                             fileModificationTimeMilliseconds: identity.fileModificationTimeMilliseconds)
        try await SystemTranscriptFileAccess().writeAtomically(JSONEncoder().encode([fixture.guid: changed]),
                                                                to: fixture.sourcesURL)
        let after = try await store.verifiedIdentity(guid: fixture.guid, fileURL: fixture.audio)
        XCTAssertEqual(after, changed, "a changed provenance file is never served from the old copy")
        let readsAfter = await probe.reads.filter { $0 == "_transcript_sources.json" }.count
        XCTAssertEqual(readsAfter, 2)
    }

    func test_repair_neverCreatesRecords() async throws {
        let fixture = try makeFixture()
        try fixture.seed()

        _ = try await DownloadSourceMetadataStore(directory: fixture.directory).initializeAndRepair()

        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.directory.appendingPathComponent(DownloadRecordFixtures.recordsFilename).path),
            "creating records for existing downloads is backfill's job")
    }

    func test_repair_neverAdoptsTheRecordsFileResumeDataOrADirectory() async throws {
        let fixture = try makeFixture()
        try fixture.seed()
        var bulky = record("bulky")
        bulky.episodeDescription = String(repeating: "x", count: 12_000)
        try DownloadRecordFixtures.writeRecordsFile([bulky], in: fixture.directory)
        let recordsFile = fixture.directory.appendingPathComponent(DownloadRecordFixtures.recordsFilename)
        let size = (try FileManager.default.attributesOfItem(atPath: recordsFile.path)[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertGreaterThanOrEqual(size, 8 * 1_024,
                                    "precondition: past repair's 8 KB floor, so only the file's name can keep it out")
        let resume = fixture.directory.appendingPathComponent(".download-resume", isDirectory: true)
        try FileManager.default.createDirectory(at: resume, withIntermediateDirectories: true)
        try fixture.oldBytes.write(to: resume.appendingPathComponent("\(fixture.guid).resumedata"))
        let directoryNamedLikeAudio = fixture.directory.appendingPathComponent("leftover.mp3", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryNamedLikeAudio, withIntermediateDirectories: true)
        try fixture.oldBytes.write(to: directoryNamedLikeAudio.appendingPathComponent("inner.mp3"))

        let files = try await DownloadSourceMetadataStore(directory: fixture.directory).initializeAndRepair()

        XCTAssertEqual(Set(files.keys), [fixture.guid])
        XCTAssertEqual(Set(try fixture.manifest().keys), [fixture.guid])
    }
}

// MARK: - Shared fixtures for the download-record tests

/// Fixtures shared by the download-record tests.
enum DownloadRecordFixtures {
    /// Whole seconds. The records file stores `.iso8601` dates, which drop the fraction, so a record
    /// built with `Date()` would not compare equal to itself after a round trip.
    static let created = Date(timeIntervalSince1970: 1_700_000_000)

    static let recordsFilename = "_download_records.json"

    static func record(_ guid: String, title: String = "T",
                       podcastUrl: String = "https://e.example/feed") -> DownloadRecord {
        DownloadRecord(guid: guid, title: title, podcastTitle: "P", podcastUrl: podcastUrl,
                       audioUrl: "https://e.example/\(guid).mp3", artworkUrl: nil, durationSeconds: nil,
                       pubDate: nil, episodeDescription: nil, createdAt: created)
    }

    static func queueItem(_ guid: String, title: String = "T", podcastUrl: String = "https://e.example/feed",
                          audioUrl: String? = nil) -> QueueItem {
        QueueItem(id: guid, title: title, podcastTitle: "P", audioUrl: audioUrl ?? "https://e.example/\(guid).mp3",
                  artworkUrl: nil, durationSeconds: nil, podcastUrl: podcastUrl, pubDate: nil)
    }

    /// The records on disk, read through a fresh store, so nothing the code under test cached is trusted.
    static func onDisk(in directory: URL) async throws -> [String: DownloadRecord] {
        try await DownloadSourceMetadataStore(directory: directory).records()
    }

    /// Writes `_download_records.json` directly, the way a previous launch left it. Setup for tests of what the store
    /// does to records that are already there; it must not depend on the store's own write path.
    static func writeRecordsFile(_ records: [DownloadRecord], in directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let byGuid = Dictionary(uniqueKeysWithValues: records.map { ($0.guid, $0) })
        try encoder.encode(byGuid).write(to: directory.appendingPathComponent(recordsFilename))
    }
}

/// Wraps the real file access. Counts every read and write by file name, can fire one fault right after a named
/// file's write lands (the bytes are on disk, then the writer reports failure or cancels its caller), and can hold
/// the first write to a named file before it happens.
actor DownloadRecordsFileProbe: TranscriptFileAccess {
    enum Fault: Sendable { case throwError, cancelCaller }

    private let backing = SystemTranscriptFileAccess()
    private let faultAfterWriting: String?
    private let fault: Fault
    private let holdBeforeWriting: String?
    private let onHeld: (@Sendable () -> Void)?
    private let gate = DownloadTestGate()
    private var faulted = false
    private var held = false
    private(set) var reads: [String] = []
    private(set) var writes: [String] = []
    /// The records file as it stood when the fault fired.
    private(set) var recordsAtFault: Data?

    init(faultAfterWriting: String? = nil, fault: Fault = .throwError,
         holdBeforeWriting: String? = nil, onHeld: (@Sendable () -> Void)? = nil) {
        self.faultAfterWriting = faultAfterWriting
        self.fault = fault
        self.holdBeforeWriting = holdBeforeWriting
        self.onHeld = onHeld
    }

    func read(_ url: URL) async throws -> Data? {
        reads.append(url.lastPathComponent)
        return try await backing.read(url)
    }

    func listJSONFiles(in directory: URL) async throws -> [URL] { try await backing.listJSONFiles(in: directory) }

    func writeAtomically(_ data: Data, to url: URL) async throws {
        let name = url.lastPathComponent
        if name == holdBeforeWriting, !held {
            held = true
            onHeld?()
            await gate.wait()
        }
        try await backing.writeAtomically(data, to: url)
        writes.append(name)
        if name == faultAfterWriting, !faulted {
            // Once only: the rollback's own rewrite of this file must go through.
            faulted = true
            recordsAtFault = try? Data(contentsOf: url.deletingLastPathComponent()
                .appendingPathComponent(DownloadRecordFixtures.recordsFilename))
            switch fault {
            case .throwError:
                throw CocoaError(.fileWriteOutOfSpace)
            case .cancelCaller:
                // The caller's own task: an actor method runs on it. Cancelling here is what the user's
                // quitting the app or a superseded transfer looks like to the transaction.
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            }
        }
    }

    /// Lets a held write go.
    func release() async { await gate.open() }
}

/// Builds fixtures and managers on temporary directories, and drains every manager before removing its
/// directory: a record write still queued when a test ends would recreate the directory behind `tearDown`.
@MainActor
class DownloadRecordTestCase: XCTestCase {
    private var fixtures: [DownloadSourceFixture] = []
    private var managers: [DownloadManager] = []

    override func tearDown() async throws {
        for manager in managers {
            await manager.waitForRecordWrites()
            await manager.waitForSettledOperations()
        }
        managers = []
        for fixture in fixtures { fixture.remove() }
        fixtures = []
        try await super.tearDown()
    }

    func makeFixture() throws -> DownloadSourceFixture {
        let fixture = try DownloadSourceFixture()
        fixtures.append(fixture)
        return fixture
    }

    func makeManager(in fixture: DownloadSourceFixture,
                     store: DownloadSourceMetadataStore? = nil) -> DownloadManager {
        let manager = DownloadManager(downloadsDirectory: fixture.directory, sourceMetadataStore: store)
        managers.append(manager)
        return manager
    }
}
