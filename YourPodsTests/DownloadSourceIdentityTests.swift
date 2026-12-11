import XCTest
@testable import YourPods

/// Real isolated files: a provenance claim is useful only while its fingerprint still matches.
@MainActor
final class DownloadSourceIdentityTests: XCTestCase {
    func test_completionRecordsExactOriginalSourceAndLiveFingerprint() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let staged = try fixture.stage()
        let result: URL
        do {
            result = try await store.commitStagedDownload(context: fixture.context(), stagedURL: staged,
                                                          destination: fixture.audio)
        } catch { XCTFail("completion must record a source: \(error)"); return }
        XCTAssertEqual(result, fixture.audio)
        let identity = try await store.verifiedIdentity(guid: fixture.guid, fileURL: result)
        XCTAssertEqual(identity, try fixture.identity(at: result))
        XCTAssertEqual(try fixture.sources()[fixture.guid], identity)
        XCTAssertEqual(try fixture.manifest()[fixture.guid], result.lastPathComponent)
    }

    func test_verifiedIdentityRejectsMissingCorruptWrongKeyEmptyAndStaleProof() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let original = try fixture.seed()
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let verified = try await store.verifiedIdentity(guid: fixture.guid, fileURL: fixture.audio)
        XCTAssertEqual(verified, original, "positive control: a real matching fingerprint verifies")
        for invalid in [
            [:],
            ["another-guid": original],
            [fixture.guid: DownloadSourceIdentity(podcastURL: "", originalAudioURL: fixture.audioURL,
                fileSizeBytes: original.fileSizeBytes, fileModificationTimeMilliseconds: original.fileModificationTimeMilliseconds)],
            [fixture.guid: DownloadSourceIdentity(podcastURL: fixture.feed, originalAudioURL: "",
                fileSizeBytes: original.fileSizeBytes, fileModificationTimeMilliseconds: original.fileModificationTimeMilliseconds)],
            [fixture.guid: DownloadSourceIdentity(podcastURL: fixture.feed, originalAudioURL: fixture.audioURL,
                fileSizeBytes: original.fileSizeBytes + 1, fileModificationTimeMilliseconds: original.fileModificationTimeMilliseconds)],
            [fixture.guid: DownloadSourceIdentity(podcastURL: fixture.feed, originalAudioURL: fixture.audioURL,
                fileSizeBytes: original.fileSizeBytes, fileModificationTimeMilliseconds: original.fileModificationTimeMilliseconds - 1)]
        ] {
            try fixture.write(invalid, to: fixture.sourcesURL)
            let value = try await store.verifiedIdentity(guid: fixture.guid, fileURL: fixture.audio)
            XCTAssertNil(value)
            XCTAssertEqual(try Data(contentsOf: fixture.audio), fixture.oldBytes)
        }
        try Data("{broken".utf8).write(to: fixture.sourcesURL)
        let corrupt = try await store.verifiedIdentity(guid: fixture.guid, fileURL: fixture.audio)
        XCTAssertNil(corrupt)
        XCTAssertThrowsError(try fixture.sources(), "strict fixture readers must expose corruption")
    }

    func test_legacyCompletionRemainsPlayableWithoutInventingProof() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let context = DownloadTaskSourceContext(guid: fixture.guid, podcastURL: nil, originalAudioURL: nil)
        do {
            _ = try await store.commitStagedDownload(context: context, stagedURL: fixture.stage(), destination: fixture.audio)
        } catch { XCTFail("legacy completion must remain playable: \(error)"); return }
        XCTAssertEqual(try Data(contentsOf: fixture.audio), fixture.newBytes)
        XCTAssertEqual(try fixture.manifest()[fixture.guid], fixture.audio.lastPathComponent)
        let identity = try await store.verifiedIdentity(guid: fixture.guid, fileURL: fixture.audio)
        XCTAssertNil(identity)
    }

    func test_contextEnvelopeRetainsOriginalURLsAndExplicitReplacementWithoutCredentials() throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let context = fixture.context(replacement: true)
        let encoded = try context.taskDescription()
        XCTAssertEqual(try DownloadTaskSourceContext.decodeTaskDescription(encoded), context)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["guid", "podcastURL", "originalAudioURL", "isUserRequestedReplacement"])
        XCTAssertEqual(json["originalAudioURL"] as? String, fixture.audioURL)
    }

    func test_contextDecodesRawGuidAndOldEnvelopeButRejectsMalformedJSON() throws {
        let raw = try DownloadTaskSourceContext.decodeTaskDescription("legacy-guid")
        XCTAssertEqual(raw.guid, "legacy-guid")
        XCTAssertNil(raw.podcastURL)
        XCTAssertNil(raw.originalAudioURL)
        XCTAssertFalse(raw.isUserRequestedReplacement)
        let old = try DownloadTaskSourceContext.decodeTaskDescription("{\"guid\":\"legacy-guid\",\"originalAudioURL\":\"https://host/audio.mp3\"}")
        XCTAssertEqual(old.guid, "legacy-guid")
        XCTAssertFalse(old.isUserRequestedReplacement)
        for malformed in ["{broken", "{}", "[]", "{\"guid\":5}"] {
            XCTAssertThrowsError(try DownloadTaskSourceContext.decodeTaskDescription(malformed))
        }
    }

    func test_scanRemovesRejectedSourceRowsAndSkipsHiddenStagingWhileKeepingLegacyAudio() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        _ = try fixture.seed()
        try Data("bad".utf8).write(to: fixture.audio)
        let legacy = fixture.directory.appendingPathComponent("legacy.mp3")
        try fixture.oldBytes.write(to: legacy)
        let hidden = fixture.directory.appendingPathComponent(".download-staging", isDirectory: true)
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        try fixture.oldBytes.write(to: hidden.appendingPathComponent("pending.mp3"))
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let files = try await store.initializeAndRepair()
        XCTAssertNil(files[fixture.guid])
        XCTAssertNil(try fixture.sources()[fixture.guid])
        XCTAssertEqual(files["legacy"], legacy)
        XCTAssertFalse(files.values.contains(hidden))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.audio.path))
    }
}

/// Deliberately independent of the production filename/fingerprint implementation.
struct DownloadSourceFixture: Sendable {
    let directory: URL
    let guid = "fixture-guid"
    let feed = "https://feed.example/podcast.xml"
    let audioURL = "https://original.example/episode.mp3"
    let oldBytes = Data(repeating: 0x41, count: 12_000)
    let newBytes = Data(repeating: 0x42, count: 16_000)
    var audio: URL { directory.appendingPathComponent("old.mp3") }
    var sourcesURL: URL { directory.appendingPathComponent("_transcript_sources.json") }
    var manifestURL: URL { directory.appendingPathComponent("_manifest.json") }
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("source-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
    func context(replacement: Bool = false, feed: String? = nil, audioURL: String? = nil, guid: String? = nil) -> DownloadTaskSourceContext {
        DownloadTaskSourceContext(guid: guid ?? self.guid, podcastURL: feed ?? self.feed,
            originalAudioURL: audioURL ?? self.audioURL, isUserRequestedReplacement: replacement)
    }
    func stage() throws -> URL {
        let url = directory.appendingPathComponent(".staged-\(UUID().uuidString)")
        try newBytes.write(to: url)
        return url
    }
    func write<T: Encodable>(_ value: T, to url: URL) throws { try JSONEncoder().encode(value).write(to: url) }
    func sources() throws -> [String: DownloadSourceIdentity] {
        guard FileManager.default.fileExists(atPath: sourcesURL.path) else { return [:] }
        return try JSONDecoder().decode([String: DownloadSourceIdentity].self, from: Data(contentsOf: sourcesURL))
    }
    func manifest() throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: manifestURL.path) else { return [:] }
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: manifestURL))
    }
    func identity(at url: URL, feed: String? = nil, audioURL: String? = nil) throws -> DownloadSourceIdentity {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return DownloadSourceIdentity(podcastURL: feed ?? self.feed, originalAudioURL: audioURL ?? self.audioURL,
            fileSizeBytes: (attributes[.size] as! NSNumber).int64Value,
            fileModificationTimeMilliseconds: Int64((attributes[.modificationDate] as! Date).timeIntervalSince1970 * 1_000))
    }
    @discardableResult func seed() throws -> DownloadSourceIdentity {
        try oldBytes.write(to: audio)
        let identity = try identity(at: audio)
        try write([guid: identity], to: sourcesURL)
        try write([guid: audio.lastPathComponent], to: manifestURL)
        return identity
    }
}

@MainActor
extension DownloadSourceIdentityTests {
    func test_strictSidecarHelperThrowsOnCorruptionAndKeepsUnrelatedRows() throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let identity = try fixture.seed()
        try fixture.write([fixture.guid: identity, "unrelated": identity], to: fixture.sourcesURL)
        XCTAssertEqual(Set(try DownloadsDirectoryTestSupport.sourceEntries(in: fixture.directory).keys),
            [fixture.guid, "unrelated"])
        try Data("not json".utf8).write(to: fixture.sourcesURL)
        XCTAssertThrowsError(try DownloadsDirectoryTestSupport.sourceEntries(in: fixture.directory))
    }

    func test_backgroundProgressAndErrorDecodeEnvelopeAndLegacyGuid() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let manager = DownloadManager(downloadsDirectory: fixture.directory)
        try await manager.waitUntilReady()
        for description in [fixture.guid, try fixture.context().taskDescription()] {
            manager.activeDownloads[fixture.guid] = DownloadTask(guid: fixture.guid, url: fixture.audioURL,
                progress: 0, status: .downloading)
            let task = URLSession.shared.downloadTask(with: URL(string: fixture.audioURL)!)
            task.taskDescription = description
            manager.urlSession(URLSession.shared, downloadTask: task, didWriteData: 10,
                totalBytesWritten: 10, totalBytesExpectedToWrite: 20)
            XCTAssertEqual(manager.activeDownloads[fixture.guid]?.progress, 0.5)
            manager.urlSession(URLSession.shared, task: task, didCompleteWithError: URLError(.badServerResponse))
            XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .failed)
            task.cancel()
        }
    }
}

@MainActor
extension DownloadSourceIdentityTests {
    func test_startupReadinessRetainsResolverUntilCurrentAndQueuedDownloadsAreAuthoritative() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let queuedURL = fixture.directory.appendingPathComponent("queued.mp3")
        try fixture.oldBytes.write(to: queuedURL)
        try fixture.write([fixture.guid: fixture.audio.lastPathComponent, "queued": queuedURL.lastPathComponent],
                          to: fixture.manifestURL)
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let gate = DownloadTestGate()
        let entered = expectation(description: "source lease blocks launch repair")
        let holder = Task {
            try await store.withSourceLease(guid: fixture.guid) {
                entered.fulfill()
                await gate.wait()
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        let suite = "download-startup-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(sessionActivator: DownloadStartupNoSession(), queueDefaults: defaults,
                                 queueTransitionProtection: { _ in nil })
        func item(_ id: String) -> QueueItem {
            QueueItem(id: id, title: id, podcastTitle: "Fixture", audioUrl: fixture.audioURL,
                artworkUrl: nil, durationSeconds: 60, podcastUrl: fixture.feed, pubDate: nil)
        }
        audio.currentItem = item(fixture.guid)
        audio.appendToQueue([item("queued"), item("not-downloaded")])
        let manager = DownloadManager(downloadsDirectory: fixture.directory, sourceMetadataStore: store)
        var resolutions = 0
        manager.whenReady { ready in
            resolutions += 1
            audio.rehydrateLocalFileUrls { ready.localUrl(for: $0.id) }
        }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(resolutions, 0, "do not publish an empty pre-repair map as authoritative")
        XCTAssertNil(audio.currentItem?.localFileUrl)
        XCTAssertNil(audio.queue.first?.localFileUrl)
        await gate.open()
        try await holder.value
        try await manager.waitUntilReady()
        XCTAssertEqual(resolutions, 1, "manager must retain the bootstrap action across suspension")
        XCTAssertEqual(audio.currentItem?.localFileUrl, fixture.audio)
        XCTAssertEqual(audio.queue.first?.localFileUrl, queuedURL)
        XCTAssertNil(audio.queue.last?.localFileUrl)
        try await manager.waitUntilReady()
        XCTAssertEqual(resolutions, 1, "a second readiness read must not replay startup")
        audio.currentItem = nil
        audio.clearQueue()
    }

    func test_startupCallbackRegisteredAfterReadinessRunsImmediatelyOnce() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let manager = DownloadManager(downloadsDirectory: fixture.directory)
        try await manager.waitUntilReady()
        var calls = 0
        manager.whenReady { ready in
            calls += 1
            XCTAssertEqual(ready.localUrl(for: fixture.guid), fixture.audio)
        }
        XCTAssertEqual(calls, 1)
        try await manager.waitUntilReady()
        XCTAssertEqual(calls, 1)
    }

    func test_transientReadFailureRetainsCallbacksAndRetryRehydratesWithoutExternalRepair() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let reader = DownloadFailFirstManifestRead()
        let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: reader)
        let manager = DownloadManager(downloadsDirectory: fixture.directory, sourceMetadataStore: store)
        var paths: [URL?] = []
        manager.whenReady { ready in paths.append(ready.localUrl(for: fixture.guid)) }
        do { try await manager.waitUntilReady(); XCTFail("transient unreadable manifest must surface initialization failure") }
        catch {}
        XCTAssertTrue(paths.isEmpty, "failure must not call a success-only resolver with empty state")
        manager.retryInitialization()
        do { try await manager.waitUntilReady() }
        catch { XCTFail("retry must start a fresh initialization operation: \(error)"); return }
        XCTAssertEqual(paths.count, 1)
        XCTAssertEqual(paths.first ?? nil, fixture.audio)
        manager.retryInitialization()
        try await manager.waitUntilReady()
        XCTAssertEqual(paths.count, 1)
    }

    func test_appRehydratesRestoredAudioInsideDownloadReadinessCallback() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("download.whenReady {"),
                      "app bootstrap must retain the audio resolver until download repair has settled")
        XCTAssertTrue(source.contains("audio.whenQueueReady { [weak audio, weak checkedSources, weak ready] in"),
                      "local relinking must also survive a failed queue restore until its retry succeeds")
        XCTAssertTrue(source.contains("audio.rehydrateLocalFileUrls { item in"),
                      "use the full queue item for both current and queued episodes")
        XCTAssertTrue(source.contains("item.localAudioResolutionPolicy == .verifiedSource"))
        XCTAssertTrue(source.contains("checkedSources.resolve(item) : ready.localUrl(for: item.id)"),
                      "verified items require checked proof while legacy items retain GUID lookup")
    }
}

private struct DownloadStartupNoSession: AudioSessionActivating {
    func activate() async {}
}


private actor DownloadFailFirstManifestRead: TranscriptFileAccess {
    private let backing = SystemTranscriptFileAccess()
    private var failed = false
    func read(_ url: URL) async throws -> Data? {
        if url.lastPathComponent == "_manifest.json", !failed {
            failed = true
            throw CocoaError(.fileReadNoPermission)
        }
        return try await backing.read(url)
    }
    func writeAtomically(_ data: Data, to url: URL) async throws { try await backing.writeAtomically(data, to: url) }
    func listJSONFiles(in directory: URL) async throws -> [URL] { try await backing.listJSONFiles(in: directory) }
}

@MainActor
extension DownloadSourceIdentityTests {
    func test_malformedManifestPreservesEvidenceAndRecoversLegacyPlaybackWithoutExternalRepair() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let legacy = fixture.directory.appendingPathComponent("legacy-guid.mp3")
        try fixture.oldBytes.write(to: legacy)
        let provenGuid = "proven-guid"
        let provenFile = fixture.directory.appendingPathComponent(
            DownloadsDirectoryTestSupport.safeFilePrefix(for: provenGuid) + ".mp3")
        try fixture.oldBytes.write(to: provenFile)
        let provenIdentity = try fixture.identity(at: provenFile)
        // An exact source-row key and its established filename may recover. Merely sharing
        // the same fingerprint under a different GUID must never claim this file.
        try fixture.write([provenGuid: provenIdentity, "unrelated-proof": provenIdentity], to: fixture.sourcesURL)
        let corrupt = Data("{readable but malformed manifest".utf8)
        try corrupt.write(to: fixture.manifestURL)
        let manager = DownloadManager(downloadsDirectory: fixture.directory)
        var callbackPaths: [URL?] = []
        manager.whenReady { ready in callbackPaths.append(ready.localUrl(for: "legacy-guid")) }
        do { try await manager.waitUntilReady() }
        catch { XCTFail("production initialization must recover readable malformed metadata: \(error)"); return }
        XCTAssertEqual(manager.localUrl(for: "legacy-guid"), legacy)
        XCTAssertEqual(callbackPaths.count, 1)
        XCTAssertEqual(callbackPaths.first ?? nil, legacy)
        XCTAssertEqual(try Data(contentsOf: legacy), fixture.oldBytes)
        XCTAssertEqual(try fixture.manifest()["legacy-guid"], legacy.lastPathComponent)
        XCTAssertEqual(manager.localUrl(for: provenGuid), provenFile)
        XCTAssertEqual(try fixture.manifest()[provenGuid], provenFile.lastPathComponent)
        XCTAssertEqual(try fixture.sources(), [provenGuid: provenIdentity], "recover only existing, filename-bound proof")
        XCTAssertNil(manager.localUrl(for: "unrelated-proof"), "fingerprint alone cannot assign a GUID")
        XCTAssertNil(try fixture.sources()["legacy-guid"], "legacy adoption must not fabricate provenance")
        let files = try FileManager.default.contentsOfDirectory(at: fixture.directory, includingPropertiesForKeys: nil)
        let evidence = files.filter { $0.lastPathComponent.hasPrefix(".") && (try? Data(contentsOf: $0)) == corrupt }
        XCTAssertEqual(evidence.count, 1, "preserve original bytes in an excluded recovery file")
        var transfers = 0
        manager.protectedDownloader = { request in
            transfers += 1
            return (try fixture.stage(), URLResponse(url: request.url!, mimeType: "audio/mpeg",
                expectedContentLength: fixture.newBytes.count, textEncodingName: nil))
        }
        manager.downloadEpisode(guid: "new-episode", audioUrl: fixture.audioURL,
            authHeaders: ["Authorization": "fixture"], podcastUrl: fixture.feed)
        await manager.waitForSettledOperations()
        XCTAssertEqual(transfers, 1)
        XCTAssertTrue(manager.isDownloaded("new-episode"), "repaired initialization must admit later downloads")
        manager.retryInitialization()
        try await manager.waitUntilReady()
        XCTAssertEqual(callbackPaths.count, 1)
        let after = try FileManager.default.contentsOfDirectory(at: fixture.directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(after.filter { $0.lastPathComponent.hasPrefix(".") && (try? Data(contentsOf: $0)) == corrupt }.count, 1)
    }
}

@MainActor
extension DownloadSourceIdentityTests {
    func test_interruptedMalformedManifestRepairRetriesOriginalGuidMappingsAndProofWithoutExternalRepair() async throws {
        // Both an empty reset and a partially rebuilt map must remain recoverable on retry.
        for recoveredRowCount in [0, 1] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let guids = ["a-proven", "z-proven"]
            var files: [String: URL] = [:]
            var identities: [String: DownloadSourceIdentity] = [:]
            for guid in guids {
                let file = fixture.directory.appendingPathComponent(
                    DownloadsDirectoryTestSupport.safeFilePrefix(for: guid) + ".mp3")
                try fixture.oldBytes.write(to: file)
                files[guid] = file
                identities[guid] = try fixture.identity(at: file)
            }
            try fixture.write(identities, to: fixture.sourcesURL)
            let corrupt = Data("{interrupted recovery fixture".utf8)
            try corrupt.write(to: fixture.manifestURL)
            let access = DownloadFailSourceReadAfterManifestWrite(rowCount: recoveredRowCount)
            let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: access)
            let manager = DownloadManager(downloadsDirectory: fixture.directory, sourceMetadataStore: store)
            var callbacks = 0
            var deliveredPaths: [String: URL] = [:]
            manager.whenReady { ready in
                callbacks += 1
                deliveredPaths = ready.downloadedFiles
            }
            do { try await manager.waitUntilReady(); XCTFail("injected source read failure must surface") }
            catch {}
            let injected = await access.didFail
            XCTAssertTrue(injected, "failure must occur after the production manifest write")
            XCTAssertEqual(try fixture.manifest().count, recoveredRowCount)
            XCTAssertFalse(manager.isReady)
            XCTAssertEqual(callbacks, 0)
            XCTAssertEqual(try fixture.sources(), identities, "a failed read cannot revoke valid proof")

            // No file rewrite by the test: this is the same retry the app can perform.
            manager.retryInitialization()
            do { try await manager.waitUntilReady() }
            catch { XCTFail("production retry must resume the interrupted repair: \(error)"); continue }
            XCTAssertTrue(manager.isReady)
            XCTAssertEqual(callbacks, 1)
            XCTAssertEqual(deliveredPaths, files)
            XCTAssertEqual(try fixture.sources(), identities)
            XCTAssertEqual(try fixture.manifest(), files.mapValues(\.lastPathComponent))
            for guid in guids {
                let file = try XCTUnwrap(files[guid])
                XCTAssertEqual(manager.localUrl(for: guid), file)
                XCTAssertEqual(try Data(contentsOf: file), fixture.oldBytes)
                XCTAssertNil(manager.localUrl(for: DownloadsDirectoryTestSupport.safeFilePrefix(for: guid)),
                             "a hash basename is not a substitute for the episode's original GUID")
            }
            manager.retryInitialization()
            try await manager.waitUntilReady()
            XCTAssertEqual(callbacks, 1)
            let disk = try FileManager.default.contentsOfDirectory(at: fixture.directory, includingPropertiesForKeys: nil)
            XCTAssertEqual(disk.filter { $0.lastPathComponent.hasPrefix(".") && (try? Data(contentsOf: $0)) == corrupt }.count, 1)
        }
    }
}

/// Fault is armed only by the real initialization's empty/partial manifest write.
private actor DownloadFailSourceReadAfterManifestWrite: TranscriptFileAccess {
    private let backing = SystemTranscriptFileAccess()
    private let rowCount: Int
    private var armed = false
    private(set) var didFail = false
    init(rowCount: Int) { self.rowCount = rowCount }
    func read(_ url: URL) async throws -> Data? {
        if armed, !didFail, url.lastPathComponent == "_transcript_sources.json" {
            didFail = true
            throw CocoaError(.fileReadNoPermission)
        }
        return try await backing.read(url)
    }
    func writeAtomically(_ data: Data, to url: URL) async throws {
        try await backing.writeAtomically(data, to: url)
        if url.lastPathComponent == "_manifest.json",
           let rows = try? JSONDecoder().decode([String: String].self, from: data), rows.count == rowCount {
            armed = true
        }
    }
    func listJSONFiles(in directory: URL) async throws -> [URL] { try await backing.listJSONFiles(in: directory) }
}

// MARK: - Launch repair cost (audit downloads-7)

@MainActor
extension DownloadSourceIdentityTests {
    /// Writes `count` healthy downloads (audio, manifest row and a matching provenance row each), the library a
    /// long-time listener has, and returns their GUIDs.
    private func seedHealthyLibrary(_ fixture: DownloadSourceFixture, count: Int) throws -> [String] {
        var manifest: [String: String] = [:]
        var sources: [String: DownloadSourceIdentity] = [:]
        for index in 0..<count {
            let guid = "library-\(String(format: "%03d", index))"
            let file = fixture.directory.appendingPathComponent("lib-\(index).mp3")
            try fixture.oldBytes.write(to: file)
            manifest[guid] = file.lastPathComponent
            sources[guid] = try fixture.identity(at: file, audioURL: "https://original.example/\(index).mp3")
        }
        try fixture.write(manifest, to: fixture.manifestURL)
        try fixture.write(sources, to: fixture.sourcesURL)
        return manifest.keys.sorted()
    }

    /// The map files are read a constant number of times however many downloads there are: launch repair
    /// used to re-read and re-decode both for every download (about 4n full reads), inside the window where the
    /// manager is not ready.
    func test_launchRepair_readsTheMapsAConstantNumberOfTimes_whateverTheLibrarySize() async throws {
        for count in [5, 40] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let guids = try seedHealthyLibrary(fixture, count: count)
            let probe = DownloadRecordsFileProbe()
            let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: probe)

            let files = try await store.initializeAndRepair()

            XCTAssertEqual(Set(files.keys), Set(guids), "[\(count)] a healthy library is published whole")
            let reads = await probe.reads
            let manifestReads = reads.filter { $0 == "_manifest.json" }.count
            let sourcesReads = reads.filter { $0 == "_transcript_sources.json" }.count
            XCTAssertLessThanOrEqual(manifestReads, 3, "[\(count)] manifest reads must not grow with the library")
            XCTAssertLessThanOrEqual(sourcesReads, 2, "[\(count)] provenance reads must not grow with the library")
            let writes = await probe.writes
            XCTAssertTrue(writes.isEmpty, "[\(count)] repairing nothing writes nothing")
        }
    }
}

// MARK: - Launch repair is best-effort per download (audit downloads-3)

/// Refuses every write to the named files, the way a full disk does, and reads normally.
private actor DownloadFullDiskWriter: TranscriptFileAccess {
    private let backing = SystemTranscriptFileAccess()
    private let refusing: Set<String>
    private(set) var refused: [String] = []
    init(refusing: Set<String>) { self.refusing = refusing }
    func read(_ url: URL) async throws -> Data? { try await backing.read(url) }
    func writeAtomically(_ data: Data, to url: URL) async throws {
        if refusing.contains(url.lastPathComponent) {
            refused.append(url.lastPathComponent)
            throw CocoaError(.fileWriteOutOfSpace)
        }
        try await backing.writeAtomically(data, to: url)
    }
    func listJSONFiles(in directory: URL) async throws -> [URL] { try await backing.listJSONFiles(in: directory) }
}

@MainActor
extension DownloadSourceIdentityTests {
    /// A healthy library plus the two things repair has to write for: a refused-response body sitting in the
    /// manifest (dropped), and an audio file nothing claims (adopted).
    private func seedLibraryNeedingRepairWrites(_ fixture: DownloadSourceFixture) throws -> [String] {
        let guids = try seedHealthyLibrary(fixture, count: 3)
        let poisoned = fixture.directory.appendingPathComponent("poisoned.mp3")
        try Data("denied".utf8).write(to: poisoned)
        var manifest = try fixture.manifest()
        manifest["poisoned-guid"] = poisoned.lastPathComponent
        try fixture.write(manifest, to: fixture.manifestURL)
        try fixture.oldBytes.write(to: fixture.directory.appendingPathComponent("legacy-orphan.mp3"))
        return guids
    }

    /// One download whose repair cannot be written (a full disk) must not take down the library: the audit
    /// found the whole map empty, the offline resolver never installed, and every download refused.
    func test_launchRepair_aRepairWriteThatFails_leavesTheOtherDownloadsPublished() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let guids = try seedLibraryNeedingRepairWrites(fixture)
        let writer = DownloadFullDiskWriter(refusing: ["_manifest.json", "_transcript_sources.json"])
        let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: writer)

        let files: [String: URL]
        do { files = try await store.initializeAndRepair() }
        catch { XCTFail("one download's refused write must not fail launch repair: \(error)"); return }

        XCTAssertEqual(Set(files.keys), Set(guids), "the healthy downloads are published; the unrepaired entry is not")
        let refused = await writer.refused
        XCTAssertFalse(refused.isEmpty, "not vacuous: repair tried to write and the disk refused")
        XCTAssertEqual(try fixture.manifest()["poisoned-guid"], "poisoned.mp3", "nothing was written, so the row is still there to retry")
    }

    func test_manager_becomesReadyAndInstallsItsResolver_whenARepairWriteFails() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let guids = try seedLibraryNeedingRepairWrites(fixture)
        let writer = DownloadFullDiskWriter(refusing: ["_manifest.json", "_transcript_sources.json"])
        let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: writer)
        let manager = DownloadManager(downloadsDirectory: fixture.directory, sourceMetadataStore: store,
                                      transport: FakeDownloadTransport())
        var resolved: [String: URL] = [:]
        manager.whenReady { ready in resolved = ready.downloadedFiles }

        do { try await manager.waitUntilReady() }
        catch { XCTFail("a refused repair write must not leave the manager unready: \(error)"); return }

        XCTAssertTrue(manager.isReady)
        XCTAssertNil(manager.initializationFailure)
        XCTAssertEqual(Set(resolved.keys), Set(guids), "the readiness callback (the offline resolver) ran with the healthy downloads")
        for guid in guids { XCTAssertTrue(manager.isDownloaded(guid)) }
        await manager.waitForSettledOperations()
    }
}

// MARK: - Abandoned staging, backup and restore files (audit downloads-4)

@MainActor
extension DownloadSourceIdentityTests {
    func test_abandonedWorkNames_picksOutAnotherProcessesStageBackupAndRestoreFiles_only() {
        let own = "pa1b2c3d4"
        let stale = [
            ".download-stage-pdead0000-1", ".download-backup-pdead0000-2", ".download-restore-pdead0000-3",
            ".download-stage-8F3A9C1D-1111-2222-3333-444455556666",   // a 26.10 build's un-tokened name
            ".download-stage-\(own)x-7",                              // a token that merely starts like ours
        ]
        let kept = [
            ".download-stage-\(own)-4", ".download-backup-\(own)-5", ".download-restore-\(own)-6",
            ".download-corrupt-manifest-abc.json", ".download-recovery-pdead0000-8", ".download-resume",
            "_manifest.json", "episode.mp3",
        ]
        XCTAssertEqual(DownloadSourceMetadataStore.abandonedWorkNames(in: stale + kept, ownToken: own).sorted(), stale.sorted())
    }

    func test_launchRepair_sweepsWhatAnEarlierProcessLeftHalfDone_butKeepsItsOwnWorkAndTheEvidence() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        func plant(_ url: URL) throws -> URL { try fixture.oldBytes.write(to: url); return url }
        func plant(_ name: String) throws -> URL { try plant(fixture.directory.appendingPathComponent(name)) }
        let stale = [
            try plant(".download-stage-pdead0000-1"), try plant(".download-backup-pdead0000-2"),
            try plant(".download-restore-pdead0000-3"),
            try plant(".download-stage-8F3A9C1D-1111-2222-3333-444455556666"),
        ]
        let kept = [
            try plant(".download-corrupt-manifest-abc.json"), try plant(".download-recovery-pdead0000-4"),
            try plant(store.newStagedURL()),
        ]

        let files = try await store.initializeAndRepair()

        XCTAssertEqual(files[fixture.guid], fixture.audio, "repair still publishes the library")
        for url in stale {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "an earlier process's \(url.lastPathComponent) is unreachable, and was sweeping-worthy")
        }
        for url in kept {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) is evidence, or this process's own live work")
        }
    }

    /// A background relaunch hands the delegate its finished file before launch repair has run. The sweep must
    /// not take it, and the download must land.
    func test_aFileStagedBeforeLaunchRepairRuns_isNotSwept_andItsDownloadLands() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let stale = fixture.directory.appendingPathComponent(".download-stage-pdead0000-1")
        try fixture.oldBytes.write(to: stale)
        let manager = DownloadManager(downloadsDirectory: fixture.directory, transport: FakeDownloadTransport())
        XCTAssertFalse(manager.isReady, "precondition: repair has not run, which is the window the delegate can stage in")
        let url = try XCTUnwrap(URL(string: "https://m.example/landed.mp3"))
        let context = DownloadTaskSourceContext(guid: "landed", podcastURL: nil, originalAudioURL: url.absoluteString)

        manager.handleTaskFinished(taskIdentifier: DownloadTaskID.make(taskIdentifier: 3, session: .anyNetwork),
                                   context: context, location: try DownloadTestFiles.episodeFile(),
                                   responseStatus: 200, requestURL: url)
        await manager.waitForSettledOperations()

        XCTAssertTrue(manager.isDownloaded("landed"), "the file staged before repair ran must survive the sweep and land")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "while an earlier process's staged file is swept")
        await manager.waitForRecordWrites()
    }
}

// MARK: - A file nothing claims at the episode's own destination (audit gap6-2)

@MainActor
extension DownloadSourceIdentityTests {
    /// A 26.9 download whose manifest write failed, a 26.10 process killed between the install and the map writes,
    /// or a manifest that was reset, all leave `<sha256(guid)[0..16]>.mp3` on disk with no row for its GUID. The
    /// launch adoption pass may even have claimed it under its own name. Either way it is the episode's own
    /// file, and downloading the episode again must replace it rather than fail with `alreadyDownloaded` forever.
    func test_commit_replacesAFileNothingClaimsAtTheEpisodesOwnDestination() async throws {
        for adoptedUnderItsOwnName in [false, true] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let guid = "real-episode"
            let hashed = DownloadsDirectoryTestSupport.safeFilePrefix(for: guid)
            let destination = fixture.directory.appendingPathComponent("\(hashed).mp3")
            try fixture.oldBytes.write(to: destination)
            if adoptedUnderItsOwnName {
                try fixture.write([hashed: destination.lastPathComponent], to: fixture.manifestURL)
                try fixture.write([hashed: try fixture.identity(at: destination)], to: fixture.sourcesURL)
            }
            let store = DownloadSourceMetadataStore(directory: fixture.directory)

            let landed: URL
            do {
                landed = try await store.commitStagedDownload(context: fixture.context(guid: guid),
                                                              stagedURL: fixture.stage(), destination: destination)
            } catch { XCTFail("[adopted: \(adoptedUnderItsOwnName)] the re-download must replace the orphan: \(error)"); continue }

            XCTAssertEqual(landed, destination)
            XCTAssertEqual(try Data(contentsOf: destination), fixture.newBytes)
            XCTAssertEqual(try fixture.manifest(), [guid: destination.lastPathComponent],
                           "[adopted: \(adoptedUnderItsOwnName)] the episode owns the file, and no junk row still points at it")
            XCTAssertEqual(Set(try fixture.sources().keys), [guid], "[adopted: \(adoptedUnderItsOwnName)] nor a junk provenance row")
        }
    }

    /// The refusal stays for a file somebody does claim: the GUID's own manifest row, or another episode's row.
    func test_commit_stillRefusesAFileSomeEpisodeClaims() async throws {
        for claimant in ["the episode itself", "another episode"] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let guid = "claimed-episode"
            let destination = fixture.directory.appendingPathComponent("claimed.mp3")
            try fixture.oldBytes.write(to: destination)
            try fixture.write([claimant == "the episode itself" ? guid : "someone-else": destination.lastPathComponent],
                              to: fixture.manifestURL)
            let store = DownloadSourceMetadataStore(directory: fixture.directory)

            do {
                _ = try await store.commitStagedDownload(context: fixture.context(guid: guid),
                                                         stagedURL: fixture.stage(), destination: destination)
                XCTFail("[\(claimant)] a claimed file must not be overwritten by an ordinary download")
            } catch DownloadSourceMetadataStore.MutationError.alreadyDownloaded {
            } catch { XCTFail("[\(claimant)] expected alreadyDownloaded, got \(error)") }
            XCTAssertEqual(try Data(contentsOf: destination), fixture.oldBytes, "[\(claimant)] the claimed file is untouched")
        }
    }
}

// MARK: - A failed initialization retries itself (audit gap4-3)

private actor DownloadAlwaysFailManifestRead: TranscriptFileAccess {
    func read(_ url: URL) async throws -> Data? {
        if url.lastPathComponent == "_manifest.json" { throw CocoaError(.fileReadNoPermission) }
        return nil
    }
    func writeAtomically(_ data: Data, to url: URL) async throws {}
    func listJSONFiles(in directory: URL) async throws -> [URL] { [] }
}

@MainActor
extension DownloadSourceIdentityTests {
    /// A process that never becomes active (a background refresh, a CarPlay or Siri launch) used to keep a failed
    /// initialization for its whole life: the offline resolver stayed uninstalled and every episode streamed.
    func test_failedInitialization_retriesItself_withoutAScenePhase() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: DownloadFailFirstManifestRead())
        let manager = DownloadManager(downloadsDirectory: fixture.directory, sourceMetadataStore: store,
                                      transport: FakeDownloadTransport())
        var waits: [Duration] = []
        manager.initializationRetryDelays = [.seconds(2), .seconds(10)]
        manager.sleepBeforeRetry = { waits.append($0) }
        let recovered = expectation(description: "the manager retried and became ready")
        manager.whenReady { _ in recovered.fulfill() }

        await fulfillment(of: [recovered], timeout: 30)

        XCTAssertEqual(waits, [.seconds(2)], "one failure, one backoff step, then it worked")
        XCTAssertTrue(manager.isReady)
        XCTAssertEqual(manager.localUrl(for: fixture.guid), fixture.audio, "the offline resolver can be installed")
        await manager.waitForSettledOperations()
    }

    func test_failedInitialization_retriesAreBounded() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: DownloadAlwaysFailManifestRead())
        let manager = DownloadManager(downloadsDirectory: fixture.directory, sourceMetadataStore: store,
                                      transport: FakeDownloadTransport())
        var waits: [Duration] = []
        var attempts = 0
        let exhausted = expectation(description: "the first attempt and both retries failed")
        manager.initializationRetryDelays = [.seconds(2), .seconds(10)]
        manager.sleepBeforeRetry = { waits.append($0) }
        manager.onSourceMutationDidSettle = { attempts += 1; if attempts == 3 { exhausted.fulfill() } }

        await fulfillment(of: [exhausted], timeout: 30)
        for _ in 0..<100 { await Task.yield() }

        XCTAssertEqual(waits, [.seconds(2), .seconds(10)], "backoff steps, then it stops retrying on its own")
        XCTAssertFalse(manager.isReady)
        XCTAssertNotNil(manager.initializationFailure)
    }

    /// Every consumer that waits for readiness (a download, a delete, a sync) gets a fresh attempt after a failure,
    /// instead of the cached failure.
    func test_waitUntilReady_afterAFailure_startsAFreshInitialization() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: DownloadFailFirstManifestRead())
        let manager = DownloadManager(downloadsDirectory: fixture.directory, sourceMetadataStore: store,
                                      transport: FakeDownloadTransport())
        manager.initializationRetryDelays = []
        do { try await manager.waitUntilReady(); XCTFail("the attempt in flight fails, and its awaiter sees that") }
        catch {}
        XCTAssertFalse(manager.isReady)

        do { try await manager.waitUntilReady() }
        catch { XCTFail("a wait after a failure must start a fresh attempt, not re-throw the cached one: \(error)"); return }

        XCTAssertTrue(manager.isReady)
        XCTAssertEqual(manager.localUrl(for: fixture.guid), fixture.audio)
    }
}

// MARK: - Progress callbacks do not decode JSON (audit downloads-8)

@MainActor
extension DownloadSourceIdentityTests {
    /// `urlSession(_:downloadTask:didWriteData:)` fires several times a second on the main queue while an episode
    /// downloads (also while audio plays). A task's description is a JSON document, and decoding it on every tick
    /// just to recover the GUID is JSON coding on a hot path. It is decoded once per task.
    func test_progressTicks_decodeATasksDescriptionOnce_notOncePerTick() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let manager = DownloadManager(downloadsDirectory: fixture.directory, transport: FakeDownloadTransport())
        try await manager.waitUntilReady()
        var decodes = 0
        manager.decodeTaskDescription = { decodes += 1; return try? DownloadTaskSourceContext.decodeTaskDescription($0) }
        manager.activeDownloads[fixture.guid] = DownloadTask(guid: fixture.guid, url: fixture.audioURL,
                                                             progress: 0, status: .downloading)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: try XCTUnwrap(URL(string: fixture.audioURL)))
        task.taskDescription = try fixture.context().taskDescription()

        for tick in 1...25 {
            manager.urlSession(session, downloadTask: task, didWriteData: 10,
                               totalBytesWritten: Int64(tick * 10), totalBytesExpectedToWrite: 1_000)
        }

        XCTAssertEqual(manager.activeDownloads[fixture.guid]?.bytesWritten, 250, "the ticks still reach the row")
        XCTAssertEqual(decodes, 1, "one decode for 25 ticks")

        // Positive control: a different description on the same task identifier is read again, not served stale.
        task.taskDescription = try fixture.context(guid: "someone-else").taskDescription()
        manager.activeDownloads["someone-else"] = DownloadTask(guid: "someone-else", url: fixture.audioURL,
                                                               progress: 0, status: .downloading)
        manager.urlSession(session, downloadTask: task, didWriteData: 10, totalBytesWritten: 70, totalBytesExpectedToWrite: 1_000)
        XCTAssertEqual(decodes, 2)
        XCTAssertEqual(manager.activeDownloads["someone-else"]?.bytesWritten, 70)
    }
}

// MARK: - Backups (audit gap6-3)

@MainActor
extension DownloadSourceIdentityTests {
    /// Read through a fresh URL: a `URL` caches resource values, and would report a removed directory's flag.
    private func isExcludedFromBackup(_ url: URL) -> Bool {
        let fresh = URL(fileURLWithPath: url.path, isDirectory: true)
        return (try? fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) == true
    }

    /// Downloaded audio is re-downloadable, and tens of gigabytes of it would fill a listener's iCloud backup. The
    /// directory is excluded at every place it is created: by the manager, by launch repair for a directory an older
    /// build created, and by a commit that has to create it again.
    func test_downloadsDirectory_isExcludedFromBackup_atEveryPlaceItIsCreated() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("backup-flag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = parent.appendingPathComponent("Downloads", isDirectory: true)

        let manager = DownloadManager(downloadsDirectory: directory, transport: FakeDownloadTransport())
        XCTAssertTrue(isExcludedFromBackup(directory), "created by the manager")
        try await manager.waitUntilReady()
        await manager.waitForSettledOperations()

        var olderBuildsDirectory = URL(fileURLWithPath: directory.path, isDirectory: true)
        var included = URLResourceValues()
        included.isExcludedFromBackup = false
        try olderBuildsDirectory.setResourceValues(included)
        XCTAssertFalse(isExcludedFromBackup(directory), "precondition: a directory an older build created")
        let store = DownloadSourceMetadataStore(directory: directory)
        _ = try await store.initializeAndRepair()
        XCTAssertTrue(isExcludedFromBackup(directory), "launch repair marks an existing directory")

        try FileManager.default.removeItem(at: directory)
        let staged = parent.appendingPathComponent("staged.bin")
        try Data(repeating: 0x42, count: 16_000).write(to: staged)
        _ = try await store.commitStagedDownload(
            context: DownloadTaskSourceContext(guid: "g", podcastURL: nil, originalAudioURL: nil),
            stagedURL: staged, destination: directory.appendingPathComponent("g.mp3"))
        XCTAssertTrue(isExcludedFromBackup(directory), "a commit that recreates the directory marks it")
    }
}
