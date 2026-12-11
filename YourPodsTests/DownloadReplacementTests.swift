import XCTest
@testable import YourPods

@MainActor
final class DownloadReplacementTests: XCTestCase {
    func test_explicitReplacementChangesExtensionAndCommitsMatchingBytesAndBothMaps() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let destination = fixture.directory.appendingPathComponent("new.m4a")
        do {
            _ = try await store.commitStagedDownload(context: fixture.context(replacement: true,
                audioURL: "https://original.example/new.m4a"), stagedURL: fixture.stage(), destination: destination)
        } catch { XCTFail("explicit replacement must commit: \(error)"); return }
        XCTAssertEqual(try Data(contentsOf: destination), fixture.newBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.audio.path))
        XCTAssertEqual(try fixture.manifest()[fixture.guid], "new.m4a")
        XCTAssertEqual(try fixture.sources()[fixture.guid], try fixture.identity(at: destination,
            audioURL: "https://original.example/new.m4a"))
    }

    func test_ordinaryCompletionCannotReplaceAnExistingDownload() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let identity = try fixture.seed()
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        do {
            _ = try await store.commitStagedDownload(context: fixture.context(), stagedURL: fixture.stage(), destination: fixture.audio)
            XCTFail("a completed file never grants ordinary retries replacement permission")
        } catch {}
        try assertOld(fixture, identity: identity)
    }

    func test_verifiedOtherFeedConflictIsRecheckedAtCommit() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        // The row changes after a hypothetical readiness read, before transfer commit.
        let conflicting = try fixture.identity(at: fixture.audio, feed: "https://another.example/feed")
        try fixture.write([fixture.guid: conflicting], to: fixture.sourcesURL)
        do {
            _ = try await store.commitStagedDownload(context: fixture.context(replacement: true), stagedURL: fixture.stage(), destination: fixture.audio)
            XCTFail("same GUID and audio URL cannot authorize replacing another feed")
        } catch {}
        try assertOld(fixture, identity: conflicting)
    }

    func test_eachTransactionFailureRestoresOldBytesIdentityAndExtensionMapping() async throws {
        for phase in DownloadSourceMetadataStore.MutationPhase.allCases {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let identity = try fixture.seed()
            let observed = DownloadPhaseRecorder()
            let store = DownloadSourceMetadataStore(directory: fixture.directory, mutationHook: { reached in
                await observed.record(reached)
                if reached == phase { throw Injected.failure }
            })
            let destination = fixture.directory.appendingPathComponent("replacement.m4a")
            do {
                _ = try await store.commitStagedDownload(context: fixture.context(replacement: true), stagedURL: fixture.stage(), destination: destination)
                XCTFail("injected \(phase) failure must reach caller")
            } catch {}
            let phases = await observed.values
            XCTAssertTrue(phases.contains(phase), "transaction never reached the injected \(phase) boundary")
            try assertOld(fixture, identity: identity)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
    }

    func test_eachCommitCancellationRestoresOldStateBeforeReturning() async throws {
        for phase in DownloadSourceMetadataStore.MutationPhase.allCases {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let identity = try fixture.seed()
            let observed = DownloadPhaseRecorder()
            let store = DownloadSourceMetadataStore(directory: fixture.directory, mutationHook: { reached in
                await observed.record(reached)
                if reached == phase { throw CancellationError() }
            })
            do {
                _ = try await store.commitStagedDownload(context: fixture.context(replacement: true), stagedURL: fixture.stage(), destination: fixture.audio)
                XCTFail("cancelled transaction cannot report success")
            } catch {}
            let phases = await observed.values
            XCTAssertTrue(phases.contains(phase), "missing cancellation boundary \(phase)")
            try assertOld(fixture, identity: identity)
        }
    }

    func test_sourceLeaseCoversAwaitedTranscriptSaveAndDeletion() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let identity = try fixture.seed()
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let gate = DownloadTestGate()
        let entered = expectation(description: "transcript final save owns source lease")
        let holder = Task {
            try await store.withSourceLease(guid: fixture.guid) {
                let source = try await store.verifiedIdentity(guid: fixture.guid, fileURL: fixture.audio)
                XCTAssertEqual(source, identity, "read inside lease must not deadlock or lose proof")
                entered.fulfill()
                await gate.wait()
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        let deletion = Task { try await store.deleteDownload(guid: fixture.guid) }
        for _ in 0..<50 { await Task.yield() }
        try assertOld(fixture, identity: identity)
        await gate.open()
        try await holder.value
        try await deletion.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.audio.path))
        XCTAssertNil(try fixture.sources()[fixture.guid])
        XCTAssertNil(try fixture.manifest()[fixture.guid])
    }

    func test_canceledLeaseWaiterNeverExecutesAndFollowingWaiterCanAcquire() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let gate = DownloadTestGate()
        let entered = expectation(description: "first owner")
        let ran = DownloadRunRecorder()
        let holder = Task {
            try await store.withSourceLease(guid: fixture.guid) {
                entered.fulfill()
                await gate.wait()
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        let canceled = Task {
            try await store.withSourceLease(guid: fixture.guid) { await ran.record("canceled") }
        }
        for _ in 0..<50 { await Task.yield() }
        canceled.cancel()
        await gate.open()
        try await holder.value
        do { try await canceled.value; XCTFail("cancelled waiter must throw") } catch {}
        try await store.withSourceLease(guid: fixture.guid) { await ran.record("next") }
        let values = await ran.values
        XCTAssertEqual(values, ["next"])
    }

    func test_twoGuidCommitsPreserveBothRowsAcrossAwaitedWrites() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let store = DownloadSourceMetadataStore(directory: fixture.directory,
            fileAccess: SystemTranscriptFileAccess(beforeCommit: { await Task.yield() }))
        let firstStage = try fixture.stage()
        let secondStage = try fixture.stage()
        let secondURL = fixture.directory.appendingPathComponent("second.mp3")
        async let first = store.commitStagedDownload(context: fixture.context(), stagedURL: firstStage, destination: fixture.audio)
        async let second = store.commitStagedDownload(context: fixture.context(guid: "second"), stagedURL: secondStage, destination: secondURL)
        do { _ = try await (first, second) } catch { XCTFail("independent commits should succeed: \(error)"); return }
        XCTAssertEqual(Set(try fixture.manifest().keys), [fixture.guid, "second"])
        XCTAssertEqual(Set(try fixture.sources().keys), [fixture.guid, "second"])
        XCTAssertEqual(try Data(contentsOf: fixture.audio), fixture.newBytes)
        XCTAssertEqual(try Data(contentsOf: secondURL), fixture.newBytes)
    }

    private func assertOld(_ fixture: DownloadSourceFixture, identity: DownloadSourceIdentity,
                           file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try Data(contentsOf: fixture.audio), fixture.oldBytes, file: file, line: line)
        XCTAssertEqual(try fixture.sources()[fixture.guid], identity, file: file, line: line)
        XCTAssertEqual(try fixture.manifest()[fixture.guid], fixture.audio.lastPathComponent, file: file, line: line)
    }
    private enum Injected: Error { case failure }
}

actor DownloadTestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}
private actor DownloadPhaseRecorder {
    var values: [DownloadSourceMetadataStore.MutationPhase] = []
    func record(_ phase: DownloadSourceMetadataStore.MutationPhase) { values.append(phase) }
}
private actor DownloadRunRecorder {
    var values: [String] = []
    func record(_ value: String) { values.append(value) }
}

@MainActor
extension DownloadReplacementTests {
    func test_realTaskCancellationDuringAtomicMetadataWriteRollsBackBeforeLeaseRelease() async throws {
        for filename in ["_transcript_sources.json", "_manifest.json"] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let identity = try fixture.seed()
            let writer = DownloadControlledWriter(holdFilename: filename)
            let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: writer)
            let staged = try fixture.stage()
            let transaction = Task {
                try await store.commitStagedDownload(context: fixture.context(replacement: true),
                    stagedURL: staged, destination: fixture.audio)
            }
            await writer.waitUntilHeld()
            transaction.cancel()
            await writer.release()
            do { _ = try await transaction.value; XCTFail("real task cancellation cannot report success") }
            catch is CancellationError {} catch { XCTFail("expected cancellation, got \(error)") }
            try assertOld(fixture, identity: identity)
            // An operation queued behind rollback must see the restored source.
            let after = try await store.withSourceLease(guid: fixture.guid) {
                try await store.verifiedIdentity(guid: fixture.guid, fileURL: fixture.audio)
            }
            XCTAssertEqual(after, identity)
        }
    }

    func test_rollbackFailureSurfacesAndPreservesOnlyBackup() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let writer = DownloadControlledWriter(holdFilename: "_manifest.json", failRollback: true)
        let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: writer)
        let staged = try fixture.stage()
        let transaction = Task {
            try await store.commitStagedDownload(context: fixture.context(replacement: true),
                stagedURL: staged, destination: fixture.audio)
        }
        await writer.waitUntilHeld()
        transaction.cancel()
        await writer.release()
        do { _ = try await transaction.value; XCTFail("rollback error must be surfaced") }
        catch DownloadSourceMetadataStore.MutationError.rollbackFailed(let backup) {
            let saved = try XCTUnwrap(backup)
            XCTAssertEqual(try Data(contentsOf: saved), fixture.oldBytes)
        } catch { XCTFail("rollback failure was hidden: \(error)") }
    }

    /// The recovery copy a failed rollback keeps is the only copy of the old file. Launch repair sweeps abandoned
    /// backups, so the copy is renamed out of the backup namespace before the error is thrown.
    func test_rollbackFailure_keepsTheRecoveryCopyOutOfTheNextLaunchsSweep() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let writer = DownloadControlledWriter(holdFilename: "_manifest.json", failRollback: true)
        let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: writer)
        let staged = try fixture.stage()
        let transaction = Task {
            try await store.commitStagedDownload(context: fixture.context(replacement: true),
                stagedURL: staged, destination: fixture.audio)
        }
        await writer.waitUntilHeld()
        transaction.cancel()
        await writer.release()
        let saved: URL
        do { _ = try await transaction.value; XCTFail("rollback error must be surfaced"); return }
        catch DownloadSourceMetadataStore.MutationError.rollbackFailed(let backup) { saved = try XCTUnwrap(backup) }
        catch { XCTFail("rollback failure was hidden: \(error)"); return }
        XCTAssertFalse(saved.lastPathComponent.hasPrefix(".download-backup-"),
                       "a backup-named file is what the next launch sweeps")

        // The next launch: a new store, so a new staging token, over the same directory.
        _ = try await DownloadSourceMetadataStore(directory: fixture.directory).initializeAndRepair()

        XCTAssertEqual(try Data(contentsOf: saved), fixture.oldBytes, "the recovery copy outlives the next launch's sweep")
    }

    func test_ordinaryManagerRequestRefusesCompletedFileAndRetryDoesNotGrantReplacement() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let identity = try fixture.seed()
        let manager = DownloadManager(downloadsDirectory: fixture.directory)
        try await manager.waitUntilReady()
        var transfers = 0
        manager.protectedDownloader = { _ in transfers += 1; throw URLError(.cancelled) }
        for failed in [false, true] {
            if failed {
                manager.activeDownloads[fixture.guid] = DownloadTask(guid: fixture.guid,
                    url: fixture.audioURL, progress: 0, status: .failed)
            }
            manager.downloadEpisode(guid: fixture.guid, audioUrl: fixture.audioURL,
                authHeaders: ["Authorization": "fixture"], podcastUrl: fixture.feed)
            await manager.waitForSettledOperations()
            XCTAssertEqual(transfers, 0, "ordinary retries must never replace an existing download")
            try assertOld(fixture, identity: identity)
        }
    }

    func test_explicitProtectedReplacementKeepsOldPlaybackAndPersistsOriginalContext() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let manager = DownloadManager(downloadsDirectory: fixture.directory)
        try await manager.waitUntilReady()
        let gate = DownloadTestGate()
        let transportEntered = expectation(description: "explicit replacement transport entered")
        var transfers = 0
        let original = "https://dts.podtrac.com/redirect.mp3/original.example/new.m4a"
        manager.protectedDownloader = { request in
            transfers += 1
            transportEntered.fulfill()
            await gate.wait()
            return (try fixture.stage(), URLResponse(url: request.url!, mimeType: "audio/mp4",
                expectedContentLength: fixture.newBytes.count, textEncodingName: nil))
        }
        manager.redownloadEpisode(guid: fixture.guid, audioUrl: original,
            authHeaders: ["Authorization": "secret-not-persisted"], privacyMode: true, podcastUrl: fixture.feed)
        let pendingURL = fixture.directory.appendingPathComponent("_pending.json")
        let pendingData = try? Data(contentsOf: pendingURL)
        XCTAssertNotNil(pendingData, "explicit protected intent must survive relaunch")
        if let pendingData {
            let rows = try XCTUnwrap(try JSONSerialization.jsonObject(with: pendingData) as? [String: [String: Any]])
            XCTAssertEqual(rows[fixture.guid]?["isUserRequestedReplacement"] as? Bool, true)
            XCTAssertEqual(rows[fixture.guid]?["audioUrl"] as? String, original)
            XCTAssertFalse(String(decoding: pendingData, as: UTF8.self).contains("secret-not-persisted"))
        }
        manager.downloadEpisode(guid: fixture.guid, audioUrl: original,
            authHeaders: ["Authorization": "fixture"], podcastUrl: fixture.feed)
        manager.redownloadEpisode(guid: fixture.guid, audioUrl: original,
            authHeaders: ["Authorization": "fixture"], podcastUrl: fixture.feed)
        await fulfillment(of: [transportEntered], timeout: 2)
        XCTAssertEqual(transfers, 1, "in-flight duplicate ordinary and explicit calls must both refuse")
        XCTAssertEqual(manager.localUrl(for: fixture.guid), fixture.audio)
        XCTAssertEqual(try Data(contentsOf: fixture.audio), fixture.oldBytes)
        await gate.open()
        await manager.waitForSettledOperations()
        XCTAssertEqual(transfers, 1, "duplicate requests must remain refused through settlement")
        let saved = try DownloadsDirectoryTestSupport.sourceEntries(in: fixture.directory)[fixture.guid]
        XCTAssertEqual(saved?.originalAudioURL, original, "proof must retain the URL before P3 stripping")
        XCTAssertEqual(saved?.podcastURL, fixture.feed)
    }

    func test_protectedPendingReplacementResumesWhileOldDownloadRemainsPlayable() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let pending: [String: [String: Any]] = [fixture.guid: ["audioUrl": fixture.audioURL,
            "podcastUrl": fixture.feed, "privacyMode": false, "isUserRequestedReplacement": true]]
        try JSONSerialization.data(withJSONObject: pending).write(to: fixture.directory.appendingPathComponent("_pending.json"))
        let manager = DownloadManager(downloadsDirectory: fixture.directory)
        try await manager.waitUntilReady()
        manager.authHeaderResolver = { _ in "fixture" }
        var transfers = 0
        manager.protectedDownloader = { request in
            transfers += 1
            return (try fixture.stage(), URLResponse(url: request.url!, mimeType: "audio/mpeg",
                expectedContentLength: fixture.newBytes.count, textEncodingName: nil))
        }
        manager.resumePendingProtectedDownloads()
        await manager.waitForSettledOperations()
        XCTAssertEqual(transfers, 1)
        if let current = manager.localUrl(for: fixture.guid) {
            XCTAssertEqual(try Data(contentsOf: current), fixture.newBytes)
        } else { XCTFail("replacement lost playback mapping") }
    }

    func test_cancelledOldProtectedTransferCannotStealNewerSlot() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let manager = DownloadManager(downloadsDirectory: fixture.directory)
        try await manager.waitUntilReady()
        let oldGate = DownloadTestGate()
        let newGate = DownloadTestGate()
        let firstEntered = expectation(description: "first transport entered")
        let secondEntered = expectation(description: "replacement transport entered")
        let oldReturned = expectation(description: "cancelled transport returned its late error")
        var transfers = 0
        manager.protectedDownloader = { request in
            transfers += 1
            if transfers == 1 {
                firstEntered.fulfill()
                await oldGate.wait()
                oldReturned.fulfill()
                throw URLError(.cancelled)
            }
            secondEntered.fulfill()
            await newGate.wait()
            return (try fixture.stage(), URLResponse(url: request.url!, mimeType: "audio/mpeg",
                expectedContentLength: fixture.newBytes.count, textEncodingName: nil))
        }
        manager.downloadEpisode(guid: fixture.guid, audioUrl: fixture.audioURL,
            authHeaders: ["Authorization": "fixture"], podcastUrl: fixture.feed)
        await fulfillment(of: [firstEntered], timeout: 2)
        manager.cancelDownload(guid: fixture.guid)
        manager.downloadEpisode(guid: fixture.guid, audioUrl: fixture.audioURL,
            authHeaders: ["Authorization": "fixture"], podcastUrl: fixture.feed)
        await fulfillment(of: [secondEntered], timeout: 2)
        await oldGate.open()
        await fulfillment(of: [oldReturned], timeout: 2)
        XCTAssertEqual(transfers, 2)
        XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .downloading,
            "old catch must not fail the new transfer")
        await newGate.open()
        await manager.waitForSettledOperations()
    }

    func test_deleteFacadeKeepsObservablePlaybackAndPlayedPolicyUntilSourceLeaseSettles() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let manager = DownloadManager(downloadsDirectory: fixture.directory, sourceMetadataStore: store)
        try await manager.waitUntilReady()
        manager.markPlayed(guid: fixture.guid, policy: .afterOneMonth)
        let gate = DownloadTestGate()
        let entered = expectation(description: "source in use")
        let holder = Task {
            try await store.withSourceLease(guid: fixture.guid) { entered.fulfill(); await gate.wait() }
        }
        await fulfillment(of: [entered], timeout: 2)
        manager.deleteDownload(guid: fixture.guid)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(manager.isDownloaded(fixture.guid), "publication must wait for disk transaction")
        XCTAssertNotNil(manager.playedDates[fixture.guid])
        XCTAssertEqual(try? Data(contentsOf: fixture.audio), fixture.oldBytes)
        await gate.open()
        try await holder.value
        await manager.waitForSettledOperations()
        XCTAssertFalse(manager.isDownloaded(fixture.guid))
        XCTAssertNil(manager.playedDates[fixture.guid])
        XCTAssertNil(try fixture.sources()[fixture.guid])
    }

    func test_realDelegateStagesBeforeReturnAndHoldsChainedBackgroundHandshakeUntilMetadataSettles() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let writer = DownloadControlledWriter(holdFilename: "_transcript_sources.json")
        let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: writer)
        let manager = DownloadManager(downloadsDirectory: fixture.directory, sourceMetadataStore: store)
        try await manager.waitUntilReady()
        let task = URLSession.shared.downloadTask(with: URL(string: fixture.audioURL)!)
        task.taskDescription = try fixture.context().taskDescription()
        let temporary = try fixture.stage()
        var calls = 0
        DownloadManager.handleBackgroundSessionEvents(identifier: DownloadManager.backgroundSessionIdentifier) { calls += 1 }
        DownloadManager.handleBackgroundSessionEvents(identifier: DownloadManager.backgroundSessionIdentifier) { calls += 1 }
        manager.urlSession(URLSession.shared, downloadTask: task, didFinishDownloadingTo: temporary)
        try? FileManager.default.removeItem(at: temporary) // URLSession owns and discards this path on callback return.
        manager.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        XCTAssertEqual(calls, 0, "pending count must register before callback returns")
        await writer.waitUntilHeld()   // a condition, not a yield count: the store and writer hops run off the main actor
        let held = await writer.isHeld
        XCTAssertTrue(held, "real callback must reach asynchronous source persistence")
        XCTAssertEqual(calls, 0)
        await writer.release()
        await manager.waitForSettledOperations()
        XCTAssertEqual(calls, 2)
        manager.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        XCTAssertEqual(calls, 2)
        XCTAssertTrue(manager.isDownloaded(fixture.guid))
        XCTAssertEqual(try fixture.sources()[fixture.guid]?.originalAudioURL, fixture.audioURL)
        task.cancel()
    }

    func test_handlerArrivingAfterDeliveryFinishedDrainsImmediately() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let manager = DownloadManager(downloadsDirectory: fixture.directory)
        try await manager.waitUntilReady()
        manager.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        var calls = 0
        DownloadManager.handleBackgroundSessionEvents(identifier: DownloadManager.backgroundSessionIdentifier) { calls += 1 }
        XCTAssertEqual(calls, 1)
    }
}

/// Holds one metadata commit after the real atomic write. Cancellation therefore exercises
/// rollback of already-persisted bytes, not merely a thrown error before the transaction starts.
private actor DownloadControlledWriter: TranscriptFileAccess {
    private let backing = SystemTranscriptFileAccess()
    private let holdFilename: String
    private let failRollback: Bool
    private let gate = DownloadTestGate()
    private let arrival = DownloadTestGate()
    private var didHold = false
    private(set) var isHeld = false
    init(holdFilename: String, failRollback: Bool = false) {
        self.holdFilename = holdFilename
        self.failRollback = failRollback
    }
    func read(_ url: URL) async throws -> Data? { try await backing.read(url) }
    func listJSONFiles(in directory: URL) async throws -> [URL] { try await backing.listJSONFiles(in: directory) }
    func writeAtomically(_ data: Data, to url: URL) async throws {
        if didHold && failRollback { throw CocoaError(.fileWriteNoPermission) }
        try await backing.writeAtomically(data, to: url)
        if url.lastPathComponent == holdFilename && !didHold {
            didHold = true
            isHeld = true
            await arrival.open()
            await gate.wait()
            isHeld = false
            try Task.checkCancellation()
        }
    }
    func waitUntilHeld() async { await arrival.wait() }
    func release() async { await gate.open() }
}

@MainActor
extension DownloadReplacementTests {
    func test_genericLeaseReturnsCommittedOutcomeWhenCancelledAfterOperationSettlement() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let destination = fixture.directory.appendingPathComponent("settled.m4a")
        let staged = try fixture.stage()
        let settled = expectation(description: "filesystem transaction returned settled success")
        let returnGate = DownloadTestGate()
        let operation = Task {
            try await store.withSourceLease(guid: "outer-operation") {
                let result = try await store.commitStagedDownload(context: fixture.context(replacement: true,
                    audioURL: "https://original.example/settled.m4a"), stagedURL: staged, destination: destination)
                settled.fulfill()
                await returnGate.wait()
                return result
            }
        }
        await fulfillment(of: [settled], timeout: 2)
        operation.cancel()
        await returnGate.open()
        do {
            let outcome = try await operation.value
            XCTAssertEqual(outcome, destination)
        } catch { XCTFail("generic lease must not manufacture failure after committed success: \(error)") }
        XCTAssertEqual(try Data(contentsOf: destination), fixture.newBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.audio.path))
        XCTAssertEqual(try fixture.manifest()[fixture.guid], destination.lastPathComponent)
        XCTAssertEqual(try fixture.sources()[fixture.guid], try fixture.identity(at: destination,
            audioURL: "https://original.example/settled.m4a"))
    }

    func test_cancelAfterExtensionReplacementSettlementStillPublishesPlayablePathAndRefusesOrdinaryRetry() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let manager = DownloadManager(downloadsDirectory: fixture.directory)
        try await manager.waitUntilReady()
        var events: [VerifiedDownloadCompletion] = []
        manager.onVerifiedDownloadCompleted = { events.append($0) }
        let reached = expectation(description: "settled replacement before live publication")
        let gate = DownloadTestGate()
        var committedURL: URL?
        manager.beforePublishingCommittedDownload = { _, url in
            committedURL = url
            reached.fulfill()
            await gate.wait()
        }
        var transfers = 0
        manager.protectedDownloader = { request in
            transfers += 1
            return (try fixture.stage(), URLResponse(url: request.url!, mimeType: "audio/mp4",
                expectedContentLength: fixture.newBytes.count, textEncodingName: nil))
        }
        let newAudio = "https://original.example/settled.m4a"
        manager.redownloadEpisode(guid: fixture.guid, audioUrl: newAudio,
            authHeaders: ["Authorization": "fixture"], podcastUrl: fixture.feed)
        await fulfillment(of: [reached], timeout: 2)
        let settled = try XCTUnwrap(committedURL)
        XCTAssertEqual(settled.pathExtension, "m4a")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.audio.path))
        manager.cancelDownload(guid: fixture.guid)
        await gate.open()
        await manager.waitForSettledOperations()
        XCTAssertTrue(events.isEmpty,
            "Retiring a cancelled transfer must not authorize publisher capture after settled publication")
        XCTAssertEqual(manager.localUrl(for: fixture.guid), settled,
            "settled disk publication must survive retiring its transfer token")
        XCTAssertEqual(try Data(contentsOf: settled), fixture.newBytes)
        XCTAssertEqual(try fixture.manifest()[fixture.guid], settled.lastPathComponent)
        XCTAssertEqual(try fixture.sources()[fixture.guid], try fixture.identity(at: settled, audioURL: newAudio))
        manager.downloadEpisode(guid: fixture.guid, audioUrl: fixture.audioURL,
            authHeaders: ["Authorization": "fixture"], podcastUrl: fixture.feed)
        await manager.waitForSettledOperations()
        XCTAssertEqual(transfers, 1)
        XCTAssertEqual(manager.localUrl(for: fixture.guid), settled)
    }

    // Insert inside existing DownloadReplacementTests so its private isolated fixture is reused.
    func test_verifiedCompletionEventFiresOnlyAfterInitializationAndPublishedTransactionSettle() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let manager = DownloadManager(downloadsDirectory: fixture.directory)
        var events: [VerifiedDownloadCompletion] = []
        var readyAtEvent: [Bool] = []
        var pathsAtEvent: [URL?] = []
        manager.onVerifiedDownloadCompleted = { [weak manager] event in
            guard let manager else { return }
            events.append(event)
            readyAtEvent.append(manager.isReady)
            pathsAtEvent.append(manager.localUrl(for: event.episodeID.guid))
        }
        try await manager.waitUntilReady()
        XCTAssertTrue(events.isEmpty, "Startup repair does not authorize publisher fetching")
        let reached = expectation(description: "transaction settled before publication")
        let gate = DownloadTestGate()
        manager.beforePublishingCommittedDownload = { _, _ in reached.fulfill(); await gate.wait() }
        manager.protectedDownloader = { request in
            (try fixture.stage(), URLResponse(url: request.url!, mimeType: "audio/mp4", expectedContentLength: fixture.newBytes.count, textEncodingName: nil))
        }
        let audio = "https://original.example/settled.m4a"
        manager.redownloadEpisode(guid: fixture.guid, audioUrl: audio, authHeaders: ["Authorization": "fixture"], podcastUrl: fixture.feed)
        await fulfillment(of: [reached], timeout: 2)
        XCTAssertTrue(events.isEmpty, "Pre-publication transaction success is not the completion boundary")
        await gate.open()
        await manager.waitForSettledOperations()
        XCTAssertEqual(events.count, 1)
        let event = try XCTUnwrap(events.first)
        let path = try XCTUnwrap(manager.localUrl(for: fixture.guid))
        XCTAssertEqual(event.episodeID, .init(feedURL: fixture.feed, guid: fixture.guid))
        XCTAssertEqual(event.inputSource, try fixture.identity(at: path, audioURL: audio))
        XCTAssertEqual(readyAtEvent, [true])
        XCTAssertEqual(pathsAtEvent, [path])
        XCTAssertEqual(try fixture.sources()[fixture.guid], event.inputSource)
        manager.deleteDownload(guid: fixture.guid)
        await manager.waitForSettledOperations()
        XCTAssertEqual(events.count, 1, "Deletion invalidates readiness but never produces completion capture")
    }

    func test_failedDownloadProducesNoVerifiedCompletionEvent() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let manager = DownloadManager(downloadsDirectory: fixture.directory)
        try await manager.waitUntilReady()
        var events: [VerifiedDownloadCompletion] = []
        manager.onVerifiedDownloadCompleted = { events.append($0) }
        manager.protectedDownloader = { _ in throw URLError(.networkConnectionLost) }
        manager.redownloadEpisode(guid: fixture.guid, audioUrl: "https://original.example/new.m4a", authHeaders: ["Authorization": "fixture"], podcastUrl: fixture.feed)
        await manager.waitForSettledOperations()
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(manager.localUrl(for: fixture.guid), fixture.audio)
    }

    func test_unverifiedReplacedFileProducesNoVerifiedCompletionEvent() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let manager = DownloadManager(downloadsDirectory: fixture.directory)
        try await manager.waitUntilReady()
        var events: [VerifiedDownloadCompletion] = []
        manager.onVerifiedDownloadCompleted = { events.append($0) }
        manager.beforePublishingCommittedDownload = { _, path in
            try? Data("external replacement with different fingerprint".utf8).write(to: path)
        }
        manager.protectedDownloader = { request in
            (try fixture.stage(), URLResponse(url: request.url!, mimeType: "audio/mp4", expectedContentLength: fixture.newBytes.count, textEncodingName: nil))
        }
        manager.redownloadEpisode(guid: fixture.guid, audioUrl: "https://original.example/new.m4a", authHeaders: ["Authorization": "fixture"], podcastUrl: fixture.feed)
        await manager.waitForSettledOperations()
        XCTAssertTrue(events.isEmpty)
    }

    func test_retiredCommittedPublicationPreservesNewerTransferSlotAndOrderedDeletion() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let manager = DownloadManager(downloadsDirectory: fixture.directory)
        try await manager.waitUntilReady()
        let reached = expectation(description: "old replacement settled")
        let publicationGate = DownloadTestGate()
        let nextTransferGate = DownloadTestGate()
        let nextStarted = expectation(description: "newer transfer owns active slot")
        var committedURL: URL?
        manager.beforePublishingCommittedDownload = { _, url in
            committedURL = url
            reached.fulfill()
            await publicationGate.wait()
        }
        var transfers = 0
        manager.protectedDownloader = { request in
            transfers += 1
            if transfers > 1 {
                nextStarted.fulfill()
                await nextTransferGate.wait()
                throw URLError(.networkConnectionLost)
            }
            return (try fixture.stage(), URLResponse(url: request.url!, mimeType: "audio/mp4",
                expectedContentLength: fixture.newBytes.count, textEncodingName: nil))
        }
        manager.redownloadEpisode(guid: fixture.guid, audioUrl: "https://original.example/settled.m4a",
            authHeaders: ["Authorization": "fixture"], podcastUrl: fixture.feed)
        await fulfillment(of: [reached], timeout: 2)
        let settledURL = try XCTUnwrap(committedURL)
        manager.cancelDownload(guid: fixture.guid)
        manager.redownloadEpisode(guid: fixture.guid, audioUrl: "https://original.example/newer.mp3",
            authHeaders: ["Authorization": "fixture"], podcastUrl: fixture.feed)
        await fulfillment(of: [nextStarted], timeout: 2)
        let newSlot = manager.activeDownloads[fixture.guid]?.id
        let finalized = expectation(description: "old ordered publication and finalization finished")
        manager.backgroundSessionCompletionHandler = { finalized.fulfill() }
        manager.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        await publicationGate.open()
        await fulfillment(of: [finalized], timeout: 2)
        XCTAssertEqual(manager.localUrl(for: fixture.guid), settledURL)
        XCTAssertEqual(manager.activeDownloads[fixture.guid]?.id, newSlot)
        XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .downloading)
        // Later deletion must run after old publication, even while another transfer is in flight.
        manager.deleteDownload(guid: fixture.guid)
        await nextTransferGate.open()
        await manager.waitForSettledOperations()
        XCTAssertNil(manager.localUrl(for: fixture.guid))
        XCTAssertFalse(FileManager.default.fileExists(atPath: settledURL.path))
        XCTAssertNil(try fixture.manifest()[fixture.guid])
        XCTAssertNil(try fixture.sources()[fixture.guid])
    }
}

// MARK: - A finished download survives a failure that may pass

/// Refuses the first `failing` writes to `name`, the way a nearly full disk does, then behaves.
private actor DownloadFlakyWriter: TranscriptFileAccess {
    private let backing = SystemTranscriptFileAccess()
    private let name: String
    private var remaining: Int
    init(failing: Int, name: String) { self.remaining = failing; self.name = name }
    func read(_ url: URL) async throws -> Data? { try await backing.read(url) }
    func listJSONFiles(in directory: URL) async throws -> [URL] { try await backing.listJSONFiles(in: directory) }
    func writeAtomically(_ data: Data, to url: URL) async throws {
        if url.lastPathComponent == name, remaining > 0 {
            remaining -= 1
            throw CocoaError(.fileWriteOutOfSpace)
        }
        try await backing.writeAtomically(data, to: url)
    }
}

/// Refuses every write to `name` until `freeSpace()`, the way a full disk does.
private actor DownloadFullDisk: TranscriptFileAccess {
    private let backing = SystemTranscriptFileAccess()
    private let name: String
    private var isFull = true
    init(name: String) { self.name = name }
    func freeSpace() { isFull = false }
    func read(_ url: URL) async throws -> Data? { try await backing.read(url) }
    func listJSONFiles(in directory: URL) async throws -> [URL] { try await backing.listJSONFiles(in: directory) }
    func writeAtomically(_ data: Data, to url: URL) async throws {
        if url.lastPathComponent == name, isFull { throw CocoaError(.fileWriteOutOfSpace) }
        try await backing.writeAtomically(data, to: url)
    }
}

/// Fails the first read of the manifest, so launch repair fails once.
private actor DownloadFlakyManifestReader: TranscriptFileAccess {
    private let backing = SystemTranscriptFileAccess()
    private var failed = false
    func read(_ url: URL) async throws -> Data? {
        if url.lastPathComponent == "_manifest.json", !failed { failed = true; throw CocoaError(.fileReadNoPermission) }
        return try await backing.read(url)
    }
    func listJSONFiles(in directory: URL) async throws -> [URL] { try await backing.listJSONFiles(in: directory) }
    func writeAtomically(_ data: Data, to url: URL) async throws { try await backing.writeAtomically(data, to: url) }
}

@MainActor
extension DownloadReplacementTests {
    func test_delegateOwnsBytesDurablyBeforeReturning() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let transport = FakeDownloadTransport()
        let manager = DownloadManager(downloadsDirectory: fixture.directory, transport: transport)
        try await manager.waitUntilReady()
        await manager.waitForSettledOperations()
        manager.download(DownloadRequest(queueItem: DownloadRecordFixtures.queueItem(
            fixture.guid, title: "Episode", podcastUrl: fixture.feed, audioUrl: fixture.audioURL)))
        await manager.waitForSettledOperations()
        let started = try transport.lastStart(of: fixture.guid)
        let temporary = try DownloadTestFiles.episodeFile()
        let original = try Data(contentsOf: temporary)
        manager.handleTaskFinished(taskIdentifier: started.taskIdentifier, context: started.context,
                                   location: temporary, responseStatus: 200, requestURL: started.url)
        let recovery = fixture.directory.appendingPathComponent(".download-resume", isDirectory: true)
        let enumerator = FileManager.default.enumerator(at: recovery, includingPropertiesForKeys: nil)
        let files = (enumerator?.allObjects as? [URL]) ?? []
        XCTAssertTrue(files.contains { (try? Data(contentsOf: $0)) == original },
                      "the delegate must retain the exact payload outside the ordinary staging sweep before returning")
        await manager.waitForSettledOperations()
        await manager.waitForRecordWrites()
    }

    func test_restartDuringFirstFinalizationRetry_recoversOriginalBytesWithoutNetwork() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let retryEntered = expectation(description: "first finalization retry is parked")
        let gate = DownloadTestGate()
        let firstTransport = FakeDownloadTransport()
        let firstStore = DownloadSourceMetadataStore(directory: fixture.directory,
            fileAccess: DownloadFlakyWriter(failing: 1, name: "_manifest.json"))
        let first = DownloadManager(downloadsDirectory: fixture.directory, sourceMetadataStore: firstStore,
                                    transport: firstTransport)
        first.sleepBeforeRetry = { _ in retryEntered.fulfill(); await gate.wait() }
        try await first.waitUntilReady()
        await first.waitForSettledOperations()
        first.download(DownloadRequest(queueItem: DownloadRecordFixtures.queueItem(
            fixture.guid, title: "Episode", podcastUrl: fixture.feed, audioUrl: fixture.audioURL)))
        await first.waitForSettledOperations()
        await first.waitForRecordWrites()
        let started = try firstTransport.lastStart(of: fixture.guid)
        let temporary = try DownloadTestFiles.episodeFile()
        let original = try Data(contentsOf: temporary)
        first.handleTaskFinished(taskIdentifier: started.taskIdentifier, context: started.context,
                                 location: temporary, responseStatus: 200, requestURL: started.url)
        await fulfillment(of: [retryEntered], timeout: 2)

        let nextTransport = FakeDownloadTransport()
        let next = DownloadManager(downloadsDirectory: fixture.directory, transport: nextTransport)
        try await next.waitUntilReady()
        await next.waitForSettledOperations()
        XCTAssertEqual(try next.localUrl(for: fixture.guid).map { try Data(contentsOf: $0) }, original)
        XCTAssertEqual(nextTransport.started.count + nextTransport.resumed.count, 0)
        await gate.open()
        await first.waitForSettledOperations()
        await first.waitForRecordWrites()
        await next.waitForRecordWrites()
    }

    func test_isRetryableFinalizationFailure_separatesPassingFailuresFromDecisions() {
        typealias Mutation = DownloadSourceMetadataStore.MutationError
        let retryable: [Error] = [CocoaError(.fileWriteOutOfSpace), POSIXError(.ENOSPC), CocoaError(.fileReadNoPermission),
                                  URLError(.notConnectedToInternet)]
        let decisions: [Error] = [CancellationError(), Mutation.rejectedResponse, Mutation.sourceConflict,
                                  Mutation.alreadyDownloaded, Mutation.invalidContext, Mutation.unsafePath,
                                  Mutation.invalidFile, Mutation.rollbackFailed(backup: nil)]
        for error in retryable { XCTAssertTrue(DownloadManager.isRetryableFinalizationFailure(error), "\(error)") }
        for error in decisions { XCTAssertFalse(DownloadManager.isRetryableFinalizationFailure(error), "\(error)") }
    }

    /// When the small map writes fail after the audio was installed, the rollback used to delete the installed
    /// audio: the whole transfer was lost. It now hands the bytes back to the staged name.
    func test_commitFailingAfterTheInstall_handsTheDownloadedBytesBackToTheStagedName() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let store = DownloadSourceMetadataStore(directory: fixture.directory,
                                                fileAccess: DownloadFlakyWriter(failing: 1, name: "_manifest.json"))
        let staged = try fixture.stage()
        do {
            _ = try await store.commitStagedDownload(context: fixture.context(), stagedURL: staged, destination: fixture.audio)
            XCTFail("the manifest write was refused, so the commit must fail")
        } catch is CocoaError {} catch { XCTFail("expected the write error, got \(error)") }

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.audio.path), "nothing stays installed")
        XCTAssertEqual(try? Data(contentsOf: staged), fixture.newBytes, "the downloaded bytes are back under the staged name")
        XCTAssertEqual(try fixture.manifest(), [:])
        XCTAssertEqual(try fixture.sources(), [:])

        let landed = try await store.commitStagedDownload(context: fixture.context(), stagedURL: staged, destination: fixture.audio)
        XCTAssertEqual(try Data(contentsOf: landed), fixture.newBytes, "and a second attempt installs them")
    }

    private func makeManager(_ fixture: DownloadSourceFixture, access: any TranscriptFileAccess,
                             transport: FakeDownloadTransport = FakeDownloadTransport(),
                             waits: @escaping @MainActor (Duration) -> Void) -> DownloadManager {
        let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: access)
        let manager = DownloadManager(downloadsDirectory: fixture.directory, sourceMetadataStore: store,
                                      transport: transport)
        manager.initializationRetryDelays = []
        manager.finalizationRetryDelays = [.seconds(2), .seconds(10)]
        manager.sleepBeforeRetry = { waits($0) }
        return manager
    }

    private func finish(_ manager: DownloadManager, _ fixture: DownloadSourceFixture, status: Int = 200) throws {
        let url = try XCTUnwrap(URL(string: fixture.audioURL))
        manager.handleTaskFinished(taskIdentifier: DownloadTaskID.make(taskIdentifier: 9, session: .anyNetwork),
                                   context: fixture.context(), location: try DownloadTestFiles.episodeFile(),
                                   responseStatus: status, requestURL: url)
    }

    private func stagedFiles(_ fixture: DownloadSourceFixture) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).filter { $0.hasPrefix(".download-stage-") }
    }

    func test_aDiskFullOnTheMapWrites_costsARetry_notTheDownload() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        var waits: [Duration] = []
        let manager = makeManager(fixture, access: DownloadFlakyWriter(failing: 1, name: "_manifest.json")) { waits.append($0) }
        try await manager.waitUntilReady()

        try finish(manager, fixture)
        await manager.waitForSettledOperations()

        XCTAssertTrue(manager.isDownloaded(fixture.guid), "the finished episode landed on the second attempt")
        XCTAssertEqual(waits, [.seconds(2)])
        XCTAssertNil(manager.activeDownloads[fixture.guid], "no failed row for a download that landed")
        XCTAssertEqual(try stagedFiles(fixture), [])
        await manager.waitForRecordWrites()
    }

    func test_aFailedLaunchRepair_costsARetry_notAFinishedDownload() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        var waits: [Duration] = []
        let manager = makeManager(fixture, access: DownloadFlakyManifestReader()) { waits.append($0) }
        // The delegate hands over a finished file before launch repair has run, and repair fails the first time.
        try finish(manager, fixture)

        await manager.waitForSettledOperations()

        XCTAssertTrue(manager.isDownloaded(fixture.guid), "the finished episode waited out the failed repair and landed")
        XCTAssertEqual(waits, [.seconds(2)])
        XCTAssertEqual(try stagedFiles(fixture), [])
        await manager.waitForRecordWrites()
    }

    /// The finished downloads kept for a Retry, beside the resume data.
    private func keptFiles(_ fixture: DownloadSourceFixture) throws -> [URL] {
        let directory = fixture.directory.appendingPathComponent(".download-resume", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let recovery = CompletedDownloadRecovery(directory: fixture.directory)
        let durable = try recovery.recoverableCompletedDownloads().map { recovery.payloadURL($0) }
        let legacy = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "finished" }
        return durable + legacy
    }

    /// A finished download whose commit kept failing (a full disk) was deleted after its retries, about 12 s, and the
    /// user downloaded the whole episode again. The file is kept and the row fails, retryable: Retry lands
    /// the kept file with no new transfer, after a relaunch too, and Remove deletes it.
    func test_finalizeFailure_keepsDownloadedFile() async throws {
        for ending in ["retry", "retry after a relaunch", "remove"] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            var waits: [Duration] = []
            let disk = DownloadFullDisk(name: "_manifest.json")
            let transport = FakeDownloadTransport()
            let manager = makeManager(fixture, access: disk, transport: transport) { waits.append($0) }
            try await manager.waitUntilReady()
            await manager.waitForSettledOperations()   // a request is decided once launch rehydration has finished
            // Requested as the app does, so the download has the record Retry and Remove act on.
            manager.download(DownloadRequest(queueItem: DownloadRecordFixtures.queueItem(
                fixture.guid, title: "Episode", podcastUrl: fixture.feed, audioUrl: fixture.audioURL)))
            await manager.waitForSettledOperations()
            let started = try transport.lastStart(of: fixture.guid)
            manager.handleTaskFinished(taskIdentifier: started.taskIdentifier, context: started.context,
                                       location: try DownloadTestFiles.episodeFile(), responseStatus: 200,
                                       requestURL: started.url)
            await manager.waitForSettledOperations()
            let transfers = transport.started.count + transport.resumed.count

            XCTAssertEqual(waits, [.seconds(2), .seconds(10)], "two retries, then it gives up")
            XCTAssertFalse(manager.isDownloaded(fixture.guid))
            XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .failed)
            XCTAssertEqual(manager.activeDownloads[fixture.guid]?.failure, .notEnoughStorage)
            XCTAssertEqual(try stagedFiles(fixture), [])
            let kept = try keptFiles(fixture)
            XCTAssertEqual(kept.count, 1, "the finished bytes are kept")
            let bytes = try kept.first.map { try Data(contentsOf: $0) }

            if ending == "remove" {
                manager.removeFailed(guid: fixture.guid)
                XCTAssertEqual(try keptFiles(fixture), [], "Remove deletes the kept file")
                await manager.waitForRecordWrites()
                continue
            }
            await disk.freeSpace()
            var retrying = manager
            var retryTransport = transport
            var transfersBefore = transfers
            if ending == "retry after a relaunch" {
                await manager.waitForRecordWrites()
                retryTransport = FakeDownloadTransport()    // the system no longer reports the finished task
                retrying = makeManager(fixture, access: disk, transport: retryTransport) { waits.append($0) }
                try await retrying.waitUntilReady()
                await retrying.waitForSettledOperations()
                transfersBefore = 0
                XCTAssertEqual(retrying.activeDownloads[fixture.guid]?.status, .failed, "the failed row survives a relaunch")
                XCTAssertEqual(try keptFiles(fixture).count, 1, "and launch repair leaves the kept file")
            }
            retrying.retry(guid: fixture.guid)
            await retrying.waitForSettledOperations()
            XCTAssertTrue(retrying.isDownloaded(fixture.guid), "\(ending): Retry lands the kept file")
            XCTAssertEqual(try retrying.localUrl(for: fixture.guid).map { try Data(contentsOf: $0) }, bytes, ending)
            XCTAssertEqual(retryTransport.started.count + retryTransport.resumed.count, transfersBefore,
                           "\(ending): without downloading it again")
            XCTAssertNil(retrying.activeDownloads[fixture.guid], ending)
            XCTAssertEqual(try keptFiles(fixture), [], ending)
            await retrying.waitForRecordWrites()
            await manager.waitForRecordWrites()
        }
    }

    func test_aRefusedResponse_isNotRetried() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        var waits: [Duration] = []
        let manager = makeManager(fixture, access: SystemTranscriptFileAccess()) { waits.append($0) }
        try await manager.waitUntilReady()

        try finish(manager, fixture, status: 404)
        await manager.waitForSettledOperations()

        XCTAssertEqual(waits, [], "a 404 is a decision, not something that passes")
        XCTAssertEqual(manager.activeDownloads[fixture.guid]?.failure, .serverRefused(statusCode: 404))
        XCTAssertEqual(try stagedFiles(fixture), [])
        await manager.waitForRecordWrites()
    }
}
