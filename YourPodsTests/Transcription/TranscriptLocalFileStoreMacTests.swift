import XCTest
@testable import YourPods

@MainActor
final class TranscriptLocalFileStoreMacTests: XCTestCase {
    private let directory = URL(fileURLWithPath: "/in-memory/transcripts")
    private let generatedName = "2702fe8f669af10f6ee796302cfa6b2103f160e1449dc5c1c09c8738f54881d8.json"
    private let publisherName = "fc2715dfc2f26dc7d5501cef5e32643254d54c416521400391736195dd055c2e.json"
    private let secondFeedName = "0432828c213195134e6cea352d4e146691618038882b952c3142df7ce30f0bce.json"

    func test_generatedRecord_roundTripsIdentitySchemaAndTimedCues() async throws {
        let files = MemoryTranscriptFiles()
        let store = TranscriptLocalFileStore(directory: directory, fileAccess: files)
        let original = record()
        try await store.save(original)
        let loaded = try await store.record(for: original.episode.id, source: .generatedOnThisMac)
        XCTAssertEqual(loaded?.episode.id, original.episode.id)
        XCTAssertEqual(loaded?.schemaVersion, 1)
        XCTAssertEqual(loaded?.cues, original.cues)
        XCTAssertEqual(loaded?.createdAt, original.createdAt)
        XCTAssertEqual(loaded?.inputSource, original.inputSource)
        let snapshot = await files.snapshot()
        let data = try XCTUnwrap(snapshot[directory.appendingPathComponent(generatedName)])
        let encoded = try JSONDecoder().decode(TranscriptRecord.self, from: data)
        XCTAssertEqual(encoded.episode.id.feedURL, "https://one.example/feed")
        XCTAssertEqual(encoded.episode.id.guid, "shared")
        XCTAssertEqual(encoded.schemaVersion, 1)
    }

    func test_sourceAndCompositeIdentity_useSeparateOpaquePaths() async throws {
        let files = MemoryTranscriptFiles()
        let store = TranscriptLocalFileStore(directory: directory, fileAccess: files)
        let cases: [(TranscriptRecord, String)] = [
            (record(), generatedName), (record(source: .publisher), publisherName),
            (record(feed: "https://two.example/feed"), secondFeedName)
        ]
        for (value, name) in cases {
            try await store.save(value)
            let loaded = try await store.record(for: value.episode.id, source: value.source)
            XCTAssertEqual(loaded?.source, value.source)
            XCTAssertEqual(loaded?.episode.id, value.episode.id)
            let snapshot = await files.snapshot()
            XCTAssertNotNil(snapshot[directory.appendingPathComponent(name)])
        }
        let snapshot = await files.snapshot()
        XCTAssertEqual(snapshot.count, 3)
        XCTAssertTrue(snapshot.keys.allSatisfy { $0.lastPathComponent.range(of: "^[0-9a-f]{64}\\.json$", options: .regularExpression) != nil })
    }

    func test_listing_keepsValidRecordsAndPreservesUnreadableFiles() async throws {
        let good = record(source: .publisher)
        var unknown = record()
        unknown.schemaVersion = 2
        let malformed = Data("broken".utf8)
        let cases: [(String, Data)] = [
            (generatedName, malformed), (generatedName, try JSONEncoder().encode(unknown)),
            (generatedName, try JSONEncoder().encode(record(feed: "https://two.example/feed"))),
            (generatedName, try JSONEncoder().encode(good))
        ]
        for (name, invalid) in cases {
            let seed = [directory.appendingPathComponent(publisherName): try JSONEncoder().encode(good),
                        directory.appendingPathComponent(name): invalid]
            let files = MemoryTranscriptFiles(bytes: seed)
            let store = TranscriptLocalFileStore(directory: directory, fileAccess: files)
            let collection = try await store.records()
            XCTAssertEqual(collection.records.count, 1, name)
            XCTAssertEqual(collection.records.first?.source, .publisher)
            XCTAssertEqual(collection.unreadableRecordCount, 1)
            let after = await files.snapshot()
            XCTAssertEqual(after, seed, "Unreadable records remain available for recovery")
        }
    }

    func test_singleLookup_rejectsInvalidSchemaSourceAndIdentity() async throws {
        var future = record()
        future.schemaVersion = 99
        let cases = [Data("bad json".utf8), try JSONEncoder().encode(future),
                     try JSONEncoder().encode(record(source: .publisher)),
                     try JSONEncoder().encode(record(feed: "https://two.example/feed"))]
        for data in cases {
            let files = MemoryTranscriptFiles(bytes: [directory.appendingPathComponent(generatedName): data])
            let store = TranscriptLocalFileStore(directory: directory, fileAccess: files)
            do {
                let result = try await store.record(for: record().episode.id, source: .generatedOnThisMac)
                XCTAssertNil(result, "Invalid records must never expose unrelated text")
                XCTFail("An unreadable existing record must report a recoverable error")
            } catch is CancellationError {
                XCTFail("Corruption must not be mislabeled cancellation")
            } catch {}
        }
    }

    func test_save_propagatesWriteFailureAndPreservesPreviousRecord() async throws {
        let old = try JSONEncoder().encode(record(text: "Older words"))
        let url = directory.appendingPathComponent(generatedName)
        let files = MemoryTranscriptFiles(bytes: [url: old], behavior: .failBeforeCommit)
        let store = TranscriptLocalFileStore(directory: directory, fileAccess: files)
        do { try await store.save(record()); XCTFail("Write failure must reach the caller") }
        catch is CancellationError { XCTFail("Write failure must remain distinguishable") }
        catch {}
        let after = await files.snapshot()
        XCTAssertEqual(after[url], old)
    }

    func test_save_cancellationBeforeAndAfterCommitCannotReportSuccess() async throws {
        let cases: [(MemoryTranscriptFiles.Behavior, Bool, Bool)] = [
            (.normal, true, false), (.cancelBeforeCommit, false, false), (.cancelAfterCommit, false, true)
        ]
        for (behavior, cancelInitially, committed) in cases {
            let old = try JSONEncoder().encode(record(text: "Older words"))
            let url = directory.appendingPathComponent(generatedName)
            let files = MemoryTranscriptFiles(bytes: [url: old], behavior: behavior)
            let store = TranscriptLocalFileStore(directory: directory, fileAccess: files)
            let replacement = record()
            let operation = Task {
                if cancelInitially { withUnsafeCurrentTask { $0?.cancel() } }
                do { try await store.save(replacement); return false }
                catch is CancellationError { return true }
                catch { return false }
            }
            let cancelled = await operation.value
            XCTAssertTrue(cancelled, "Cancelled saves cannot report late success")
            let after = await files.snapshot()
            if committed { XCTAssertNotEqual(after[url], old) }
            else { XCTAssertEqual(after[url], old) }
        }
    }

    // A cancellation that lands after rename(2) leaves a durable record. The revision is what tells a
    // reader that listed the directory earlier to read again, so it must move whenever a commit may have happened.
    func test_save_cancelledAfterCommitStillAdvancesRevisionButFailedOrUnstartedSavesDoNot() async throws {
        let cases: [(MemoryTranscriptFiles.Behavior, Bool, UInt64, String)] = [
            (.normal, false, 1, "committed save"),
            (.cancelAfterCommit, false, 1, "cancelled after the commit"),
            (.cancelBeforeCommit, false, 1, "cancelled inside the writer, which may have renamed"),
            (.failBeforeCommit, false, 0, "precommit write failure"),
            (.normal, true, 0, "cancelled before the save started")
        ]
        for (behavior, cancelInitially, expected, name) in cases {
            let files = MemoryTranscriptFiles(behavior: behavior)
            let store = TranscriptLocalFileStore(directory: directory, fileAccess: files)
            let replacement = record()
            let operation = Task {
                if cancelInitially { withUnsafeCurrentTask { $0?.cancel() } }
                do { try await store.save(replacement) } catch {}
            }
            await operation.value
            let revision = await store.revision
            XCTAssertEqual(revision, expected, name)
        }
    }

    func test_savedFileNames_areFrozen() async throws {
        XCTAssertEqual(TranscriptRecordSource.generatedOnThisMac.rawValue, "generatedOnThisMac")
        XCTAssertEqual(TranscriptRecordSource.publisher.rawValue, "publisher")
        let files = LibraryMemoryFiles()
        let store = TranscriptLocalFileStore(directory: URL(fileURLWithPath: "/memory/library"), fileAccess: files)
        try await store.save(libraryRecord(source: .generatedOnThisMac))   // feed https://one.example/feed, guid g
        try await store.save(libraryRecord(source: .publisher))
        let names = Set(await files.snapshot().keys.map(\.lastPathComponent))
        XCTAssertEqual(names, ["a29b020335dc16ff04f604e1e791f5683149439e5bf438a10ecf22f70ef12b42.json",
                               "ff2e6d26aeff128f3ad29b0f9b9fb4a863247c6d24506b782323e7d75974239c.json"])
    }

    private func record(source: TranscriptRecordSource = .generatedOnThisMac,
                        feed: String = "https://one.example/feed", text: String = "Timed words") -> TranscriptRecord {
        let episode = TranscriptEpisodeDescriptor(id: TranscriptEpisodeID(feedURL: feed, guid: "shared"),
            episodeTitle: "Episode", podcastTitle: "Podcast", feedLanguage: "en", audioURL: "https://one.example/audio.mp3",
            transcriptURL: nil, transcriptType: nil, durationSeconds: 60, publishedAt: nil, artworkURL: nil)
        return TranscriptRecord(source: source, episode: episode, createdAt: Date(timeIntervalSince1970: 42),
            languageIdentifier: "en-US", cues: [TranscriptCue(text: text, start: 3, duration: 2)],
            inputSource: DownloadSourceIdentity(podcastURL: feed, originalAudioURL: episode.audioURL,
                fileSizeBytes: 512, fileModificationTimeMilliseconds: 1000))
    }
}

private actor MemoryTranscriptFiles: TranscriptFileAccess {
    enum Behavior: Sendable { case normal, failBeforeCommit, cancelBeforeCommit, cancelAfterCommit }
    enum FixtureError: Error { case writeFailed }
    private var bytes: [URL: Data]
    private let behavior: Behavior
    init(bytes: [URL: Data] = [:], behavior: Behavior = .normal) { self.bytes = bytes; self.behavior = behavior }
    func read(_ url: URL) async throws -> Data? { bytes[url] }
    func listJSONFiles(in directory: URL) async throws -> [URL] {
        bytes.keys.filter { $0.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path && $0.pathExtension == "json" }
    }
    func writeAtomically(_ data: Data, to url: URL) async throws {
        if behavior == .failBeforeCommit { throw FixtureError.writeFailed }
        if behavior == .cancelBeforeCommit { withUnsafeCurrentTask { $0?.cancel() }; throw CancellationError() }
        bytes[url] = data
        if behavior == .cancelAfterCommit { withUnsafeCurrentTask { $0?.cancel() } }
    }
    func snapshot() -> [URL: Data] { bytes }
}
