import XCTest
@testable import YourPods

@MainActor
final class CompletedDownloadRecoveryTests: XCTestCase {
    private enum Injected: Error { case interruption }

    private func record(_ fixture: DownloadSourceFixture, recovery: CompletedDownloadRecovery,
                        replacement: Bool = false, status: Int? = 200) throws -> CompletedDownloadRecoveryRecord {
        let id = UUID()
        let generation = try recovery.accept(guid: fixture.guid, id: id)
        let context = DownloadTaskSourceContext(guid: fixture.guid, podcastURL: fixture.feed,
            originalAudioURL: fixture.audioURL, isUserRequestedReplacement: replacement, transferID: id)
        let download = DownloadRecord(queueItem: DownloadRecordFixtures.queueItem(fixture.guid, title: "Original title",
            podcastUrl: fixture.feed, audioUrl: fixture.audioURL))
        return CompletedDownloadRecoveryRecord(transferID: id, generation: generation, context: context,
            download: download, responseStatus: status, requestURL: try XCTUnwrap(URL(string: fixture.audioURL)))
    }

    func test_preparationInterruption_onlyCompleteUnitsRecover_andOriginalIntentSurvives() async throws {
        for phase in [CompletedDownloadRecovery.Phase.recordWritten, .payloadMoved, .published] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let recovery = CompletedDownloadRecovery(directory: fixture.directory, hook: {
                if $0 == phase { throw Injected.interruption }
            })
            let expected = try record(fixture, recovery: recovery, replacement: true)
            let temporary = try fixture.stage()
            XCTAssertThrowsError(try recovery.retainCompletedDownload(temporaryURL: temporary, record: expected))
            let restarted = CompletedDownloadRecovery(directory: fixture.directory)
            let recovered = try restarted.recoverableCompletedDownloads()
            if phase == .recordWritten {
                XCTAssertTrue(recovered.isEmpty)
                XCTAssertEqual(try Data(contentsOf: temporary), fixture.newBytes)
            } else {
                let unit = try XCTUnwrap(recovered.first)
                XCTAssertEqual(unit.transferID, expected.transferID)
                XCTAssertEqual(unit.context, expected.context)
                XCTAssertEqual(unit.download, expected.download)
                XCTAssertTrue(unit.context.isUserRequestedReplacement)
                XCTAssertEqual(try Data(contentsOf: restarted.payloadURL(unit)), fixture.newBytes)
            }
        }
    }

    func test_restartAtEveryInstallBoundary_keepsOriginalBytesAndReplacementIntentWithoutNetwork() async throws {
        for phase in DownloadSourceMetadataStore.MutationPhase.allCases {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            try fixture.seed()
            let snapshot = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-crash-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: snapshot) }
            let store = DownloadSourceMetadataStore(directory: fixture.directory, mutationHook: { reached in
                if reached == phase {
                    // Snapshot disk at the crash boundary. Unwinding the original process cannot alter the copy.
                    try FileManager.default.copyItem(at: fixture.directory, to: snapshot)
                    throw Injected.interruption
                }
            })
            let unit = try record(fixture, recovery: store.completedRecovery, replacement: true)
            _ = try await store.retainCompletedDownload(temporaryURL: fixture.stage(), record: unit)
            do { _ = try await store.commitCompletedDownload(unit); XCTFail("missing injected boundary \(phase)") }
            catch {}
            XCTAssertEqual(try Data(contentsOf: fixture.audio), fixture.oldBytes, "failed replacement preserves old audio")
            let transport = FakeDownloadTransport()
            let restarted = DownloadManager(downloadsDirectory: snapshot, transport: transport)
            try await restarted.waitUntilReady()
            await restarted.waitForSettledOperations()
            let local = try XCTUnwrap(restarted.localUrl(for: fixture.guid), "\(phase)")
            XCTAssertEqual(try Data(contentsOf: local), fixture.newBytes, "\(phase)")
            XCTAssertEqual(transport.started.count + transport.resumed.count, 0, "\(phase)")
            XCTAssertEqual(restarted.records[fixture.guid]?.title, "Original title")
            await restarted.waitForRecordWrites()
        }
    }

    func test_successBeforeCleanup_isRecoveredIdempotently_andUniqueFilenameRepairsOnlyVerifiedSource() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let unit = try record(fixture, recovery: store.completedRecovery, replacement: true)
        _ = try await store.retainCompletedDownload(temporaryURL: fixture.stage(), record: unit)
        let installed = try await store.commitCompletedDownload(unit)
        XCTAssertEqual(try Data(contentsOf: store.completedRecovery.payloadURL(unit)), fixture.newBytes)
        let transport = FakeDownloadTransport()
        let restarted = DownloadManager(downloadsDirectory: fixture.directory, transport: transport)
        try await restarted.waitUntilReady()
        await restarted.waitForSettledOperations()
        XCTAssertEqual(restarted.localUrl(for: fixture.guid), installed)
        XCTAssertEqual(transport.started.count + transport.resumed.count, 0)
        XCTAssertTrue(try store.completedRecovery.recoverableCompletedDownloads().isEmpty)
        await restarted.waitForRecordWrites()

        try FileManager.default.removeItem(at: fixture.manifestURL)
        let repaired = try await DownloadSourceMetadataStore(directory: fixture.directory).initializeAndRepair()
        XCTAssertEqual(repaired[fixture.guid], installed, "exact GUID prefix plus unique source fingerprint repairs the mapping")
        try FileManager.default.removeItem(at: fixture.manifestURL)
        try FileManager.default.removeItem(at: fixture.sourcesURL)
        let unproven = try await DownloadSourceMetadataStore(directory: fixture.directory).initializeAndRepair()
        XCTAssertTrue(unproven.isEmpty, "a retired generated filename never becomes a guessed legacy GUID")
    }

    func test_newerAcceptedIntentAndCancellation_neverFallBackToOlderUnits() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let recovery = CompletedDownloadRecovery(directory: fixture.directory)
        let old = try record(fixture, recovery: recovery, replacement: true)
        _ = try recovery.retainCompletedDownload(temporaryURL: fixture.stage(), record: old)
        let newer = try record(fixture, recovery: recovery, replacement: true)
        XCTAssertGreaterThan(newer.generation, old.generation)
        XCTAssertTrue(try CompletedDownloadRecovery(directory: fixture.directory).recoverableCompletedDownloads().isEmpty,
                      "new intent with no completed bytes must still supersede old completion")
        _ = try recovery.retainCompletedDownload(temporaryURL: fixture.stage(), record: newer)
        XCTAssertEqual(try recovery.recoverableCompletedDownloads().map(\.transferID), [newer.transferID])
        try recovery.invalidate(guid: fixture.guid)
        XCTAssertTrue(try CompletedDownloadRecovery(directory: fixture.directory).recoverableCompletedDownloads().isEmpty)
        XCTAssertThrowsError(try recovery.generation(guid: fixture.guid, id: newer.transferID))
        XCTAssertEqual(try Data(contentsOf: recovery.payloadURL(old)), fixture.newBytes, "unowned evidence is never guessed playable")
    }

    func test_cancelAfterInterruptedMapWrite_restoresOldPlayableFileWithoutReplayingReplacement() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let snapshot = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-retired-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: snapshot) }
        let store = DownloadSourceMetadataStore(directory: fixture.directory, mutationHook: { phase in
            if phase == .sourcesWritten {
                try FileManager.default.copyItem(at: fixture.directory, to: snapshot)
                throw Injected.interruption
            }
        })
        let unit = try record(fixture, recovery: store.completedRecovery, replacement: true)
        _ = try await store.retainCompletedDownload(temporaryURL: fixture.stage(), record: unit)
        do { _ = try await store.commitCompletedDownload(unit); XCTFail("missing source boundary") } catch {}
        try CompletedDownloadRecovery(directory: snapshot).invalidate(guid: fixture.guid)
        let transport = FakeDownloadTransport()
        let restarted = DownloadManager(downloadsDirectory: snapshot, transport: transport)
        try await restarted.waitUntilReady()
        await restarted.waitForSettledOperations()
        XCTAssertEqual(try restarted.localUrl(for: fixture.guid).map { try Data(contentsOf: $0) }, fixture.oldBytes)
        XCTAssertEqual(transport.started.count + transport.resumed.count, 0)
        await restarted.waitForRecordWrites()
    }

    func test_restartRemovesOnlyProvablyRetiredUnits_preservingCurrentAndUnknownEvidence() async throws {
        for owner in ["retired", "superseded", "corrupt", "missing"] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let recovery = CompletedDownloadRecovery(directory: fixture.directory)
            let old = try record(fixture, recovery: recovery)
            let oldStage = try fixture.stage()
            let oldBytes = Data("retired payload".utf8)
            try oldBytes.write(to: oldStage)
            let oldPayload = try recovery.retainCompletedDownload(temporaryURL: oldStage, record: old)
            var currentPayload: URL?
            if owner == "superseded" {
                let current = try record(fixture, recovery: recovery)
                let stage = try fixture.stage()
                try Data("current payload".utf8).write(to: stage)
                currentPayload = try recovery.retainCompletedDownload(temporaryURL: stage, record: current)
            } else if owner == "retired" {
                try recovery.invalidate(guid: fixture.guid)
            } else {
                let ownerURL = fixture.directory.appendingPathComponent(".download-resume")
                    .appendingPathComponent("owner-\(CompletedDownloadRecovery.key(fixture.guid)).json")
                if owner == "corrupt" { try Data("{".utf8).write(to: ownerURL) }
                else { try FileManager.default.removeItem(at: ownerURL) }
            }
            // A fresh store models process loss after durable retirement and before queued cleanup.
            _ = try await DownloadSourceMetadataStore(directory: fixture.directory).initializeAndRepair()
            if owner == "retired" || owner == "superseded" {
                XCTAssertFalse(FileManager.default.fileExists(atPath: oldPayload.path),
                    "\(owner): remove the exact obsolete payload after reconciliation")
            } else {
                XCTAssertEqual(try Data(contentsOf: oldPayload), oldBytes,
                    "\(owner): unknown authority is evidence, not permission to delete")
            }
            if let currentPayload {
                XCTAssertEqual(try Data(contentsOf: currentPayload), Data("current payload".utf8),
                    "a current sole copy survives cleanup of its predecessor")
            }
        }
    }

    func test_invalidRecoveryEvidence_neverBecomesPlayable() async throws {
        for damage in ["truncated", "missing", "traversal", "response", "symlink"] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let recovery = CompletedDownloadRecovery(directory: fixture.directory)
            let unit = try record(fixture, recovery: recovery)
            let payload = try recovery.retainCompletedDownload(temporaryURL: fixture.stage(), record: unit)
            let metadata = payload.deletingLastPathComponent().appendingPathComponent("record.json")
            switch damage {
            case "truncated": try Data("{".utf8).write(to: metadata)
            case "missing": try FileManager.default.removeItem(at: payload)
            case "symlink":
                try FileManager.default.removeItem(at: payload)
                try FileManager.default.createSymbolicLink(at: payload, withDestinationURL: fixture.stage())
            default:
                var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: metadata)) as? [String: Any])
                if damage == "traversal" { json["payloadName"] = "../../old.mp3" }
                else { json["responseStatus"] = 403 }
                try JSONSerialization.data(withJSONObject: json).write(to: metadata)
            }
            let store = DownloadSourceMetadataStore(directory: fixture.directory)
            let recovered = try await store.recoverableCompletedDownloads()
            let playable = try await store.initializeAndRepair()
            XCTAssertTrue(recovered.isEmpty, damage)
            XCTAssertTrue(playable.isEmpty, damage)
        }
    }

    func test_failedRetirementWrite_removesAuthorityAndCannotReplay() throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let recovery = CompletedDownloadRecovery(directory: fixture.directory, hook: { phase in
            if phase == .retiring { throw Injected.interruption }
        })
        let unit = try record(fixture, recovery: recovery)
        _ = try recovery.retainCompletedDownload(temporaryURL: fixture.stage(), record: unit)
        try recovery.invalidate(guid: fixture.guid)
        XCTAssertTrue(try CompletedDownloadRecovery(directory: fixture.directory).recoverableCompletedDownloads().isEmpty)
        XCTAssertEqual(try Data(contentsOf: recovery.payloadURL(unit)), fixture.newBytes)
    }
    func test_retiredOrSupersededTransportAfterRestart_cannotReclaimStateOrDeliverLateCallbacks() async throws {
        for ending in ["retired", "superseded"] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let recovery = CompletedDownloadRecovery(directory: fixture.directory)
            let old = try record(fixture, recovery: recovery)
            if ending == "retired" { try recovery.invalidate(guid: fixture.guid) }
            else { _ = try record(fixture, recovery: recovery) }
            let transport = FakeDownloadTransport()
            let taskID = DownloadTaskID.make(taskIdentifier: 7, session: .anyNetwork)
            transport.tasks = [DownloadTransportTask(taskIdentifier: taskID, context: old.context,
                session: .anyNetwork, bytesReceived: 200, bytesExpected: 1000)]
            let manager = DownloadManager(downloadsDirectory: fixture.directory, transport: transport)
            try await manager.waitUntilReady()
            await manager.waitForSettledOperations()
            XCTAssertNil(manager.activeDownloads[fixture.guid], ending)
            XCTAssertEqual(transport.cancelled, [taskID], ending)
            manager.handleTaskProgress(taskIdentifier: taskID, context: old.context, written: 900, expected: 1000)
            manager.handleTaskCompleted(taskIdentifier: taskID, context: old.context,
                requestURL: old.requestURL, error: URLError(.networkConnectionLost))
            XCTAssertNil(manager.activeDownloads[fixture.guid], "late progress/error cannot create or replace a row")
            XCTAssertEqual(transport.started.count + transport.resumed.count, 0)
            await manager.waitForRecordWrites()
        }
    }

    func test_committedReceiptWithMissingInstalledLink_recoversExactRetainedPayloadWithoutNetwork() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let unit = try record(fixture, recovery: store.completedRecovery)
        _ = try await store.retainCompletedDownload(temporaryURL: fixture.stage(), record: unit)
        let installed = try await store.commitCompletedDownload(unit)
        try FileManager.default.removeItem(at: installed)
        let transport = FakeDownloadTransport()
        let manager = DownloadManager(downloadsDirectory: fixture.directory, transport: transport)
        try await manager.waitUntilReady()
        await manager.waitForSettledOperations()
        XCTAssertEqual(try manager.localUrl(for: fixture.guid).map { try Data(contentsOf: $0) }, fixture.newBytes)
        XCTAssertEqual(transport.started.count + transport.resumed.count, 0)
        let files = try await DownloadSourceMetadataStore(directory: fixture.directory).initializeAndRepair()
        XCTAssertEqual(files[fixture.guid], manager.localUrl(for: fixture.guid))
        await manager.waitForRecordWrites()
    }

    func test_retirementFallback_preservesMonotonicGenerationEvenBeforePayloadArrives() throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let recovery = CompletedDownloadRecovery(directory: fixture.directory, hook: { phase in
            if phase == .retiring { throw Injected.interruption }
        })
        let first = try recovery.accept(guid: fixture.guid, id: UUID())
        try recovery.invalidate(guid: fixture.guid)
        let restarted = CompletedDownloadRecovery(directory: fixture.directory)
        let next = try restarted.accept(guid: fixture.guid, id: UUID())
        XCTAssertGreaterThan(next, first, "retiring authority must not reset accepted intent order")
    }

    func test_legacyFinishedFile_remainsRetryableWithoutNetwork() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        var metadata = DownloadRecord(queueItem: DownloadRecordFixtures.queueItem(fixture.guid, title: "Legacy",
            podcastUrl: fixture.feed, audioUrl: fixture.audioURL))
        metadata.failure = .interrupted
        try await store.upsertRecords([metadata])
        let directory = fixture.directory.appendingPathComponent(".download-resume", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacy = directory.appendingPathComponent("\(CompletedDownloadRecovery.key(fixture.guid)).finished")
        try fixture.newBytes.write(to: legacy)
        let transport = FakeDownloadTransport()
        let manager = DownloadManager(downloadsDirectory: fixture.directory, sourceMetadataStore: store, transport: transport)
        try await manager.waitUntilReady()
        await manager.waitForSettledOperations()
        manager.retry(guid: fixture.guid)
        await manager.waitForSettledOperations()
        XCTAssertEqual(try manager.localUrl(for: fixture.guid).map { try Data(contentsOf: $0) }, fixture.newBytes)
        XCTAssertEqual(transport.started.count + transport.resumed.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        await manager.waitForRecordWrites()
    }

    func test_malformedOwner_isolatesItsUnitWithoutBlockingHealthyDownloads() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        try fixture.seed()
        let recovery = CompletedDownloadRecovery(directory: fixture.directory)
        let unit = try record(fixture, recovery: recovery, replacement: true)
        let payload = try recovery.retainCompletedDownload(temporaryURL: fixture.stage(), record: unit)
        let owner = fixture.directory.appendingPathComponent(".download-resume/owner-\(CompletedDownloadRecovery.key(fixture.guid)).json")
        try Data("{".utf8).write(to: owner)
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let recovered = try? await store.recoverableCompletedDownloads()
        XCTAssertNotNil(recovered, "one malformed owner must not fail the recovery scan")
        XCTAssertEqual(recovered?.count, 0, "malformed authority must fail closed for this unit")
        let playable = try await store.initializeAndRepair()
        XCTAssertEqual(playable[fixture.guid], fixture.audio)
        XCTAssertEqual(try Data(contentsOf: payload), fixture.newBytes, "invalid owner preserves unowned evidence")
    }

    func test_corruptManifestWithInterruptedOrCommittedJournal_recoversBeforeNormalRepair() async throws {
        for committed in [false, true] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            try fixture.seed()
            let snapshot = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-corrupt-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: snapshot) }
            let store = DownloadSourceMetadataStore(directory: fixture.directory, mutationHook: { phase in
                if !committed && phase == .sourcesWritten {
                    try FileManager.default.copyItem(at: fixture.directory, to: snapshot)
                    throw Injected.interruption
                }
            })
            let unit = try record(fixture, recovery: store.completedRecovery, replacement: true)
            _ = try await store.retainCompletedDownload(temporaryURL: fixture.stage(), record: unit)
            if committed {
                _ = try await store.commitCompletedDownload(unit)
                try FileManager.default.copyItem(at: fixture.directory, to: snapshot)
            } else {
                do { _ = try await store.commitCompletedDownload(unit); XCTFail("missing interruption") } catch {}
            }
            try Data("{".utf8).write(to: snapshot.appendingPathComponent("_manifest.json"))
            let transport = FakeDownloadTransport()
            let manager = DownloadManager(downloadsDirectory: snapshot, transport: transport)
            manager.initializationRetryDelays = []
            do { try await manager.waitUntilReady() }
            catch { XCTFail("journal recovery must cooperate with corrupt-manifest repair: \(error)") }
            await manager.waitForSettledOperations()
            XCTAssertEqual(try manager.localUrl(for: fixture.guid).map { try Data(contentsOf: $0) }, fixture.newBytes)
            XCTAssertEqual(transport.started.count + transport.resumed.count, 0)
            let evidence = try FileManager.default.contentsOfDirectory(atPath: snapshot.path)
                .filter { $0.hasPrefix(".download-corrupt-manifest-") }
            XCTAssertEqual(evidence.count, 1, "normal corrupt-manifest evidence is still retained")
            await manager.waitForRecordWrites()
        }
    }

    func test_retirementWhileStartupRecordsReadIsParked_doesNotRestoreExhaustedUnitOrMetadata() async throws {
        for action in ["cancel", "delete"] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let recovery = CompletedDownloadRecovery(directory: fixture.directory)
            var unit = try record(fixture, recovery: recovery)
            unit.automaticRetryExhausted = true
            _ = try recovery.retainCompletedDownload(temporaryURL: fixture.stage(), record: unit)
            let recordsRead = expectation(description: "startup captured completed units and is reading records: \(action)")
            let reader = DownloadStartupRecordsReadGate { recordsRead.fulfill() }
            let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: reader)
            let transport = FakeDownloadTransport()
            let manager = DownloadManager(downloadsDirectory: fixture.directory,
                sourceMetadataStore: store, transport: transport)
            await fulfillment(of: [recordsRead], timeout: 2)
            XCTAssertFalse(manager.isReady)
            if action == "cancel" { manager.cancelDownload(guid: fixture.guid) }
            else { manager.deleteDownload(guid: fixture.guid) }
            XCTAssertTrue(try recovery.recoverableCompletedDownloads().isEmpty, "retirement must already be durable")
            await reader.release()
            try await manager.waitUntilReady()
            await manager.waitForSettledOperations()
            await manager.waitForRecordWrites()
            XCTAssertNil(manager.activeDownloads[fixture.guid], "\(action): stale snapshot must not recreate a Failed row")
            XCTAssertNil(manager.record(for: fixture.guid), "\(action): stale snapshot must not restore display metadata")
            let stored = try await DownloadSourceMetadataStore(directory: fixture.directory).records()
            XCTAssertNil(stored[fixture.guid], "\(action): restored metadata must not be written back after retirement")
            XCTAssertNil(manager.localUrl(for: fixture.guid))
            XCTAssertEqual(transport.started.count + transport.resumed.count, 0)
        }
    }

    func test_retiredStartupTransfer_doesNotSynthesizeRowsFromRetainedHistoricalMetadata() async throws {
        for action in ["cancel", "delete"] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let recovery = CompletedDownloadRecovery(directory: fixture.directory)
            var unit = try record(fixture, recovery: recovery)
            unit.automaticRetryExhausted = true
            _ = try recovery.retainCompletedDownload(temporaryURL: fixture.stage(), record: unit)
            let seedStore = DownloadSourceMetadataStore(directory: fixture.directory)
            var history = unit.download
            history.title = "Historical display metadata"
            history.failure = .notEnoughStorage
            try await seedStore.upsertRecords([history])
            let persistedRows = try await seedStore.records()
            let persisted = try XCTUnwrap(persistedRows[fixture.guid])
            let expectedRecord = action == "delete" ? persisted : nil
            let recordsRead = expectation(description: "startup historical records read parked: \(action)")
            let reader = DownloadStartupRecordsReadGate { recordsRead.fulfill() }
            let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: reader)
            let transport = FakeDownloadTransport()
            let manager = DownloadManager(downloadsDirectory: fixture.directory,
                sourceMetadataStore: store, transport: transport)
            await fulfillment(of: [recordsRead], timeout: 2)
            if action == "cancel" { manager.cancelDownload(guid: fixture.guid) }
            else { manager.deleteDownload(guid: fixture.guid) }
            await reader.release()
            try await manager.waitUntilReady()
            await manager.waitForSettledOperations()
            await manager.waitForRecordWrites()
            XCTAssertNil(manager.activeDownloads[fixture.guid], "\(action): retained metadata is not an active transfer")
            XCTAssertEqual(manager.record(for: fixture.guid), expectedRecord,
                "cancel forgets unfinished metadata; a no-file delete preserves its existing record policy")
            let stored = try await seedStore.records()
            XCTAssertEqual(stored[fixture.guid], expectedRecord)
            XCTAssertEqual(transport.started.count + transport.resumed.count, 0)

            let restartedTransport = FakeDownloadTransport()
            let restarted = DownloadManager(downloadsDirectory: fixture.directory, transport: restartedTransport)
            try await restarted.waitUntilReady()
            await restarted.waitForSettledOperations()
            await restarted.waitForRecordWrites()
            XCTAssertNil(restarted.activeDownloads[fixture.guid], "\(action): durable retirement also suppresses restart synthesis")
            XCTAssertEqual(restarted.record(for: fixture.guid), expectedRecord)
            XCTAssertEqual(restartedTransport.started.count + restartedTransport.resumed.count, 0)
        }
    }

    func test_historicalRecordRehydration_distinguishesRetiredAuthorityFromLegacyAndActiveOwners() async throws {
        for authority in ["retired", "unlinked", "corrupt", "legacy", "active"] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let recovery = CompletedDownloadRecovery(directory: fixture.directory, hook: { phase in
                if authority == "unlinked", phase == .retiring { throw Injected.interruption }
            })
            if authority != "legacy" {
                _ = try recovery.accept(guid: fixture.guid, id: UUID())
                if authority == "retired" || authority == "unlinked" { try recovery.invalidate(guid: fixture.guid) }
                if authority == "corrupt" {
                    let owner = fixture.directory.appendingPathComponent(".download-resume/owner-\(CompletedDownloadRecovery.key(fixture.guid)).json")
                    try Data("{".utf8).write(to: owner)
                }
            }
            let store = DownloadSourceMetadataStore(directory: fixture.directory)
            var metadata = DownloadRecord(queueItem: DownloadRecordFixtures.queueItem(fixture.guid, title: "Retained history",
                podcastUrl: fixture.feed, audioUrl: fixture.audioURL))
            metadata.failure = .notEnoughStorage
            try await store.upsertRecords([metadata])
            let stored = try await store.records()
            let transport = FakeDownloadTransport()
            let manager = DownloadManager(downloadsDirectory: fixture.directory, transport: transport)
            try await manager.waitUntilReady()
            await manager.waitForSettledOperations()
            if authority == "legacy" || authority == "active" {
                XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .failed, authority)
                XCTAssertEqual(manager.activeDownloads[fixture.guid]?.failure, .notEnoughStorage, authority)
            } else {
                XCTAssertNil(manager.activeDownloads[fixture.guid], "\(authority): retained metadata does not authorize an old transfer row")
            }
            XCTAssertEqual(manager.record(for: fixture.guid), stored[fixture.guid], "authority only governs transfer state, never historical metadata")
            XCTAssertEqual(transport.started.count + transport.resumed.count, 0)
            await manager.waitForRecordWrites()
        }
    }

}

/// Pauses only the initial display-record read, after recovery has captured its completed-unit snapshot.
/// All disk work still delegates to the existing off-main adapter; release does not alter the returned snapshot.
private actor DownloadStartupRecordsReadGate: TranscriptFileAccess {
    private let backing = SystemTranscriptFileAccess()
    private let gate = DownloadTestGate()
    private let onRead: @Sendable () -> Void
    private var didHold = false

    init(onRead: @escaping @Sendable () -> Void) { self.onRead = onRead }

    func read(_ url: URL) async throws -> Data? {
        let snapshot = try await backing.read(url)
        if url.lastPathComponent == "_download_records.json", !didHold {
            didHold = true
            onRead()
            await gate.wait()
        }
        return snapshot
    }

    func writeAtomically(_ data: Data, to url: URL) async throws {
        try await backing.writeAtomically(data, to: url)
    }

    func listJSONFiles(in directory: URL) async throws -> [URL] {
        try await backing.listJSONFiles(in: directory)
    }

    func release() async { await gate.open() }
}

// MARK: - A downloads path that runs through a symlink

/// On a device the app's container is `/var/mobile/…`, and `/var` is a symlink to `/private/var`. A listing of
/// `.download-resume` comes back symlink-resolved, while every unit and owner URL the recovery code builds starts
/// from the unresolved root, so a URL comparison between the two never matched and every finished download was
/// dropped. A simulator container has no symlink in its path, so these tests build one: `<tmp>/link` is a symlink
/// to `<tmp>/real`, and the downloads directory is `<tmp>/link/Downloads`. The symlink is an ancestor, as `/var`
/// is; a symlinked final component fails differently (launch repair stops with ENOTDIR).
@MainActor
final class CompletedDownloadRecoverySymlinkTests: XCTestCase {
    private enum Injected: Error { case interruption }

    private let feed = "https://feed.example/podcast.xml"
    private let bytes = Data(repeating: 0x42, count: 16_000)
    private var base: URL!
    /// `<base>/link/Downloads`, where `<base>/link` is a symlink to `<base>/real`.
    private var directory: URL!
    private var resumeRoot: URL { directory.appendingPathComponent(".download-resume", isDirectory: true) }
    private var managers: [DownloadManager] = []

    override func setUp() async throws {
        try await super.setUp()
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("recovery-symlink-\(UUID().uuidString)", isDirectory: true)
        let real = base.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real.appendingPathComponent("Downloads", isDirectory: true),
                                                withIntermediateDirectories: true)
        let link = base.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        directory = link.appendingPathComponent("Downloads", isDirectory: true)
        DownloadManager.current = nil
        DownloadManager.pendingBackgroundSessionCompletionHandlers = [:]
    }

    override func tearDown() async throws {
        for manager in managers {
            await manager.waitForSettledOperations()
            await manager.waitForRecordWrites()
        }
        managers.removeAll()
        DownloadManager.current = nil
        DownloadManager.pendingBackgroundSessionCompletionHandlers = [:]
        try? FileManager.default.removeItem(at: base)
        try await super.tearDown()
    }

    private func audioURL(_ guid: String) -> String { "https://original.example/\(guid).mp3" }

    private func download(_ guid: String) -> DownloadRecord {
        DownloadRecord(queueItem: DownloadRecordFixtures.queueItem(guid, title: "Title \(guid)", podcastUrl: feed,
            audioUrl: audioURL(guid)), createdAt: DownloadRecordFixtures.created)
    }

    /// A finished transfer's bytes where URLSession leaves them, outside the downloads directory.
    private func temporaryFile() throws -> URL {
        let url = base.appendingPathComponent("transfer-\(UUID().uuidString).tmp")
        try bytes.write(to: url)
        return url
    }

    /// Takes ownership of `guid` for a new transfer, as `startDownload` does, and describes its finished bytes.
    private func record(_ guid: String, recovery: CompletedDownloadRecovery) throws -> CompletedDownloadRecoveryRecord {
        let id = UUID()
        let generation = try recovery.accept(guid: guid, id: id)
        return CompletedDownloadRecoveryRecord(transferID: id, generation: generation,
            context: DownloadTaskSourceContext(guid: guid, podcastURL: feed, originalAudioURL: audioURL(guid), transferID: id),
            download: download(guid), responseStatus: 200, requestURL: try XCTUnwrap(URL(string: audioURL(guid))))
    }

    private func acceptedPayload(_ guid: String) throws -> DownloadAcceptancePayload {
        DownloadAcceptancePayload(context: DownloadTaskSourceContext(guid: guid, podcastURL: feed,
            originalAudioURL: audioURL(guid), transferID: UUID()), download: download(guid),
            requestURL: try XCTUnwrap(URL(string: audioURL(guid))), requiresCredentials: false, waiting: .none, origin: nil)
    }

    private func manager(_ transport: FakeDownloadTransport) -> DownloadManager {
        let manager = DownloadManager(downloadsDirectory: directory, transport: transport)
        manager.platform = .iOS
        manager.authHeaderResolver = { _ in nil }
        managers.append(manager)
        return manager
    }

    private func settle(_ manager: DownloadManager) async throws {
        try await manager.waitUntilReady()
        await manager.waitForSettledOperations()
        await manager.waitForRecordWrites()
    }

    /// Unit directories left under `.download-resume`, read by name so the check does not depend on the listing.
    private func unitNamesOnDisk() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: resumeRoot.path)
            .filter { $0.hasPrefix("ready-") || $0.hasPrefix("prepared-") }.sorted()
    }

    // MARK: - The listings

    func test_retainedUnits_areListed_whenTheDownloadsPathRunsThroughASymlink() throws {
        let recovery = CompletedDownloadRecovery(directory: directory)
        let published = try record("published", recovery: recovery)
        _ = try recovery.retainCompletedDownload(temporaryURL: temporaryFile(), record: published)
        // A process that ended after moving the bytes, but before publishing them, leaves a prepared unit.
        let interrupted = CompletedDownloadRecovery(directory: directory, hook: {
            if $0 == .payloadMoved { throw Injected.interruption }
        })
        let prepared = try record("prepared", recovery: interrupted)
        XCTAssertThrowsError(try interrupted.retainCompletedDownload(temporaryURL: temporaryFile(), record: prepared))

        let relaunched = CompletedDownloadRecovery(directory: directory)
        let both: Set<UUID> = [published.transferID, prepared.transferID]
        XCTAssertEqual(Set(try relaunched.allUnits().map(\.transferID)), both)
        XCTAssertEqual(Set(try relaunched.recoverableCompletedDownloads().map(\.transferID)), both)
        XCTAssertEqual(try? Data(contentsOf: relaunched.payloadURL(prepared)), bytes,
                       "listing publishes a prepared unit under its ready name")
    }

    func test_acceptedRequests_areListed_whenTheDownloadsPathRunsThroughASymlink() throws {
        let recovery = CompletedDownloadRecovery(directory: directory)
        _ = try recovery.acceptRequest(try acceptedPayload("automatic"),
                                       expectedOwner: try recovery.acceptanceOwnerSnapshot(guid: "automatic"))
        XCTAssertNotNil(try recovery.requestRecoveryState(guid: "automatic"), "a direct read never lists")
        XCTAssertEqual(try recovery.requestRecoveryStates().map(\.receipt.payload.context.guid), ["automatic"],
                       "the launch scan restores the accepted request")
    }

    /// The listings match an entry to its record by name. That must still refuse a unit or owner whose name is not
    /// its own, and any entry that is itself a symlink.
    func test_EDGE_misnamedAndSymlinkedEntries_stayUnlisted_whenTheDownloadsPathRunsThroughASymlink() throws {
        let files = FileManager.default
        let recovery = CompletedDownloadRecovery(directory: directory)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: true)

        let valid = try record("valid", recovery: recovery)
        _ = try recovery.retainCompletedDownload(temporaryURL: temporaryFile(), record: valid)
        let misnamed = try record("misnamed", recovery: recovery)
        let misnamedUnit = try recovery.retainCompletedDownload(temporaryURL: temporaryFile(), record: misnamed)
            .deletingLastPathComponent()
        try files.moveItem(at: misnamedUnit, to: resumeRoot.appendingPathComponent(
            "ready-\(UUID().uuidString.lowercased())", isDirectory: true))
        let linked = try record("linked", recovery: recovery)
        let linkedUnit = try recovery.retainCompletedDownload(temporaryURL: temporaryFile(), record: linked)
            .deletingLastPathComponent()
        let linkedTarget = outside.appendingPathComponent(linkedUnit.lastPathComponent, isDirectory: true)
        try files.moveItem(at: linkedUnit, to: linkedTarget)
        try files.createSymbolicLink(atPath: linkedUnit.path, withDestinationPath: linkedTarget.path)

        for guid in ["kept", "linked-owner"] {
            _ = try recovery.acceptRequest(try acceptedPayload(guid),
                                           expectedOwner: try recovery.acceptanceOwnerSnapshot(guid: guid))
        }
        let keptOwner = resumeRoot.appendingPathComponent("owner-\(CompletedDownloadRecovery.key("kept")).json")
        try files.copyItem(at: keptOwner,
            to: resumeRoot.appendingPathComponent("owner-\(CompletedDownloadRecovery.key("other")).json"))
        let linkedOwner = resumeRoot.appendingPathComponent("owner-\(CompletedDownloadRecovery.key("linked-owner")).json")
        let linkedOwnerTarget = outside.appendingPathComponent(linkedOwner.lastPathComponent)
        try files.moveItem(at: linkedOwner, to: linkedOwnerTarget)
        try files.createSymbolicLink(atPath: linkedOwner.path, withDestinationPath: linkedOwnerTarget.path)

        XCTAssertEqual(try recovery.allUnits().map(\.transferID), [valid.transferID])
        XCTAssertEqual(try recovery.requestRecoveryStates().map(\.receipt.payload.context.guid), ["kept"])
    }

    // MARK: - Installing

    func test_commitCompletedDownload_installsTheRetainedUnit_whenTheDownloadsPathRunsThroughASymlink() async throws {
        let store = DownloadSourceMetadataStore(directory: directory)
        let unit = try record("episode", recovery: store.completedRecovery)
        _ = try await store.retainCompletedDownload(temporaryURL: temporaryFile(), record: unit)
        var installed: URL?
        do { installed = try await store.commitCompletedDownload(unit) }
        catch { XCTFail("the commit could not find the unit it had just retained: \(error)") }
        XCTAssertEqual(installed.flatMap { try? Data(contentsOf: $0) }, bytes)
    }

    func test_Scenario_aTappedDownloadInstalls_whenTheDownloadsPathRunsThroughASymlink() async throws {
        let transport = FakeDownloadTransport()
        let manager = manager(transport)
        try await settle(manager)
        manager.download(DownloadRequest(queueItem: DownloadRecordFixtures.queueItem("episode", podcastUrl: feed,
                                                                                     audioUrl: audioURL("episode"))))
        await manager.waitForSettledOperations()
        let started = try transport.lastStart(of: "episode")

        manager.handleTaskFinished(taskIdentifier: started.taskIdentifier, context: started.context,
                                   location: try temporaryFile(), responseStatus: 200, requestURL: started.url)
        await manager.waitForSettledOperations()

        XCTAssertTrue(manager.isDownloaded("episode"), "the finished download is installed, not dropped")
        XCTAssertNil(manager.activeDownloads["episode"])
        XCTAssertEqual(try unitNamesOnDisk(), [], "no bytes are left stranded under .download-resume")
    }

    func test_Scenario_anAcceptedAutomaticDownloadReplaysAtLaunchAndInstalls_whenTheDownloadsPathRunsThroughASymlink() async throws {
        let payload = try acceptedPayload("automatic")
        _ = try await DownloadSourceMetadataStore(directory: directory).acceptRequest(payload)
        let transport = FakeDownloadTransport()
        let manager = manager(transport)
        try await settle(manager)
        XCTAssertEqual(transport.started.map(\.context), [payload.context],
                       "the launch scan finds the accepted request and starts it once")
        guard let started = transport.started.first else { return }

        manager.handleTaskFinished(taskIdentifier: started.taskIdentifier, context: started.context,
                                   location: try temporaryFile(), responseStatus: 200, requestURL: started.url)
        await manager.waitForSettledOperations()
        XCTAssertTrue(manager.isDownloaded("automatic"))
        XCTAssertEqual(try unitNamesOnDisk(), [])
    }

    // MARK: - Downloads earlier builds stranded

    /// Every download that builds from 26.10.0 into 26.11.0 dropped on a device left its bytes in a ready unit whose
    /// owner still names it. The first launch of a fixed build installs the newest attempt of each episode without
    /// fetching it again, and sweeps attempts a later Retry superseded.
    func test_Scenario_downloadsStrandedByEarlierBuilds_installAtTheNextLaunch_withoutRefetching() async throws {
        let recovery = CompletedDownloadRecovery(directory: directory)
        // A tapped download whose commit failed: failTransfer ended it with no reason and left the record.
        let tapped = try record("tapped", recovery: recovery)
        _ = try recovery.retainCompletedDownload(temporaryURL: temporaryFile(), record: tapped)
        // Tapped, dropped, retried and dropped again: each attempt took a new generation.
        let firstTry = try record("retried", recovery: recovery)
        _ = try recovery.retainCompletedDownload(temporaryURL: temporaryFile(), record: firstTry)
        let secondTry = try record("retried", recovery: recovery)
        _ = try recovery.retainCompletedDownload(temporaryURL: temporaryFile(), record: secondTry)
        // An automatic download: failTransfer settled its accepted request as Interrupted.
        let store = DownloadSourceMetadataStore(directory: directory)
        let receipt = try await store.acceptRequest(try acceptedPayload("automatic"))
        let automatic = CompletedDownloadRecoveryRecord(transferID: try XCTUnwrap(receipt.payload.context.transferID),
            generation: receipt.generation, context: receipt.payload.context, download: receipt.payload.download,
            responseStatus: 200, requestURL: receipt.payload.requestURL)
        _ = try recovery.retainCompletedDownload(temporaryURL: temporaryFile(), record: automatic)
        var interrupted = receipt.payload.download
        interrupted.failure = .interrupted
        let settled = try await store.settleAcceptedRequest(receipt, record: interrupted)
        XCTAssertNotNil(settled)
        try DownloadRecordFixtures.writeRecordsFile([download("tapped"), download("retried"), interrupted],
                                                    in: directory)

        let transport = FakeDownloadTransport()
        let manager = manager(transport)
        try await settle(manager)

        for guid in ["tapped", "retried", "automatic"] {
            XCTAssertEqual(manager.localUrl(for: guid).flatMap { try? Data(contentsOf: $0) }, bytes, guid)
            XCTAssertNil(manager.activeDownloads[guid], "\(guid): no Downloading or Failed row is left")
        }
        XCTAssertEqual(manager.localUrl(for: "retried")?.lastPathComponent, secondTry.destinationName,
                       "the newest attempt is the one installed")
        XCTAssertEqual(transport.started.count + transport.resumed.count, 0, "nothing is fetched again")
        XCTAssertEqual(try unitNamesOnDisk(), [], "installed units are retired and the superseded attempt is swept")
    }
}
