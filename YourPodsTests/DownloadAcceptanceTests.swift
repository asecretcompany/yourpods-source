import XCTest
@testable import YourPods

@MainActor
final class DownloadAcceptanceTests: XCTestCase {
    private var fixtures: [DownloadSourceFixture] = []
    private var managers: [DownloadManager] = []
    private let origin = DownloadDiscoveryOrigin(ownerKey: "profile-A:binding-A", eventID: UUID())
    private let secret = "Basic acceptance-test-secret"

    override func tearDown() async throws {
        for manager in managers {
            await manager.waitForSettledOperations()
            await manager.waitForRecordWrites()
        }
        managers.removeAll()
        fixtures.forEach { $0.remove() }
        fixtures.removeAll()
        try await super.tearDown()
    }

    private func fixture() throws -> DownloadSourceFixture {
        let value = try DownloadSourceFixture()
        fixtures.append(value)
        return value
    }

    private func ownerURL(_ fixture: DownloadSourceFixture) -> URL {
        fixture.directory.appendingPathComponent(".download-resume")
            .appendingPathComponent("owner-\(CompletedDownloadRecovery.key(fixture.guid)).json")
    }

    private func request(_ fixture: DownloadSourceFixture, protected: Bool = false) -> DownloadRequest {
        var record = DownloadRecord(queueItem: DownloadRecordFixtures.queueItem(fixture.guid,
            title: "Original title", podcastUrl: fixture.feed, audioUrl: fixture.audioURL),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        record.durationSeconds = 900
        record.episodeDescription = "Preserve the original display context"
        return DownloadRequest(guid: fixture.guid, audioUrl: fixture.audioURL,
            authHeaders: protected ? ["Authorization": secret] : nil, privacyMode: true,
            podcastUrl: fixture.feed, record: record)
    }

    private func payload(_ fixture: DownloadSourceFixture, id: UUID = UUID(), waiting: Bool = false,
                         replacement: Bool = false) throws -> DownloadAcceptancePayload {
        let request = request(fixture, protected: waiting)
        var record = request.record
        record.cellularAllowed = !waiting
        return DownloadAcceptancePayload(context: DownloadTaskSourceContext(guid: fixture.guid,
            podcastURL: fixture.feed, originalAudioURL: fixture.audioURL,
            isUserRequestedReplacement: replacement, transferID: id), download: record,
            requestURL: try XCTUnwrap(URL(string: fixture.audioURL)), requiresCredentials: waiting,
            waiting: waiting ? .wifi : .none, origin: origin)
    }

    private func manager(_ fixture: DownloadSourceFixture, store: DownloadSourceMetadataStore? = nil,
                         transport: FakeDownloadTransport = FakeDownloadTransport()) async throws -> DownloadManager {
        let manager = DownloadManager(downloadsDirectory: fixture.directory,
            sourceMetadataStore: store, transport: transport)
        // Missing network information conservatively holds protected, Wi-Fi-only work on iOS.
        manager.platform = .iOS
        manager.authHeaderResolver = { _ in nil }
        manager.acceptedDownloadOriginIsAuthorized = { $0.ownerKey == "profile-A:binding-A" }
        managers.append(manager)
        try await manager.waitUntilReady()
        await manager.waitForSettledOperations()
        return manager
    }

    private func accepted(_ outcome: DownloadAcceptance?, file: StaticString = #filePath,
                          line: UInt = #line) -> DownloadRequestReceipt? {
        guard case .some(.accepted(let receipt)) = outcome else {
            XCTFail("expected an accepted-request receipt", file: file, line: line)
            return nil
        }
        return receipt
    }

    /// DirectoryEnumerator's iterator is synchronous-only in Swift 6. Keep the actual file scan here.
    private func assertNoPersistedCredentials(in directory: URL, file: StaticString = #filePath,
                                              line: UInt = #line) throws {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey]), file: file, line: line)
        for case let url as URL in files {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { continue }
            XCTAssertFalse(text.contains(secret), "no authoritative or mirror file may contain the credential",
                           file: file, line: line)
            XCTAssertFalse(text.contains("Authorization"), "persist protection policy, never request headers",
                           file: file, line: line)
        }
    }

    func test_receiptReloadsExactVersionedPayloadFromFreshStore_forNormalAndProtectedWaiting() async throws {
        for waiting in [false, true] {
            let fixture = try fixture()
            let expected = try payload(fixture, waiting: waiting, replacement: waiting)
            let store = DownloadSourceMetadataStore(directory: fixture.directory)
            let result = try? await store.acceptRequest(expected)
            let receipt = try XCTUnwrap(result, "token allocation alone cannot substitute for a durable payload")
            XCTAssertGreaterThan(receipt.generation, 0)
            XCTAssertEqual(receipt.payload, expected)
            let reopened = try await DownloadSourceMetadataStore(directory: fixture.directory)
                .acceptedRequest(guid: fixture.guid)
            XCTAssertEqual(reopened, receipt, "a fresh actor must read the same exact source, UUID, policy and origin")
            let data = try Data(contentsOf: ownerURL(fixture))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNotNil(object["acceptedRequest"], "the request shares the owner atomic write, not a later mirror")
            XCTAssertEqual(object["transferID"] as? String, expected.context.transferID?.uuidString)
            XCTAssertEqual((object["generation"] as? NSNumber)?.uint64Value, receipt.generation)
        }
    }

    func test_legacySameTokenMustUpgradeDurably_andCannotRelabelDifferentSourceOrOrigin() async throws {
        let fixture = try fixture()
        let expected = try payload(fixture)
        let id = try XCTUnwrap(expected.context.transferID)
        let recovery = CompletedDownloadRecovery(directory: fixture.directory)
        let oldGeneration = try recovery.accept(guid: fixture.guid, id: id)
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let legacy = try await store.acceptedRequest(guid: fixture.guid)
        XCTAssertNil(legacy, "a legacy token-only owner has no accepted-request receipt")
        let result = try? await store.acceptRequest(expected)
        let upgraded = try XCTUnwrap(result, "same-token fast path must persist the missing payload")
        XCTAssertEqual(upgraded.generation, oldGeneration, "upgrading payload must not invalidate a live transfer UUID")
        let duplicate = try await store.acceptRequest(expected)
        XCTAssertEqual(duplicate, upgraded)
        for alteredSource in [false, true] {
            let other = DownloadAcceptancePayload(context: DownloadTaskSourceContext(guid: fixture.guid,
                podcastURL: alteredSource ? "https://other.example/feed" : fixture.feed,
                originalAudioURL: fixture.audioURL, transferID: id), download: expected.download,
                requestURL: expected.requestURL, requiresCredentials: false, waiting: .none,
                origin: alteredSource ? origin : DownloadDiscoveryOrigin(ownerKey: "profile-B", eventID: UUID()))
            do { _ = try await store.acceptRequest(other); XCTFail("a token cannot be relabelled for another source/event") }
            catch { }
            let retained = try await DownloadSourceMetadataStore(directory: fixture.directory)
                .acceptedRequest(guid: fixture.guid)
            XCTAssertEqual(retained, upgraded)
        }
    }

    func test_ownerReplacementFailureCannotProduceReceipt_orStartNormalOrProtectedWork() async throws {
        for protected in [false, true] {
            let fixture = try fixture()
            let transport = FakeDownloadTransport()
            let store = DownloadSourceMetadataStore(directory: fixture.directory)
            let manager = try await manager(fixture, store: store, transport: transport)
            // A nonempty directory at the exact owner filename forces a real atomic replacement failure.
            let obstruction = ownerURL(fixture)
            try FileManager.default.createDirectory(at: obstruction, withIntermediateDirectories: true)
            try Data("preserve".utf8).write(to: obstruction.appendingPathComponent("sentinel"))
            let result = try? await manager.acceptDownload(request(fixture, protected: protected),
                cellularAllowed: !protected, origin: origin)
            XCTAssertNil(result, "unwritable authority is retryable failure, never waiting/accepted success")
            await manager.waitForSettledOperations()
            XCTAssertTrue(transport.started.isEmpty)
            XCTAssertNil(manager.activeDownloads[fixture.guid], "a failed authority write cannot announce accepted waiting")
            XCTAssertEqual(try Data(contentsOf: obstruction.appendingPathComponent("sentinel")), Data("preserve".utf8))
            let receipt = try? await DownloadSourceMetadataStore(directory: fixture.directory)
                .acceptedRequest(guid: fixture.guid)
            XCTAssertNil(receipt)
        }
    }

    func test_unsupportedVersionAndInconsistentIdentityNeverReplaceCommittedRequest() async throws {
        let fixture = try fixture()
        let original = try payload(fixture)
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let result = try? await store.acceptRequest(original)
        let receipt = try XCTUnwrap(result, "precondition: a valid request was committed")
        let bytes = try Data(contentsOf: ownerURL(fixture))
        var future = original
        future.version = 2
        let inconsistent = DownloadAcceptancePayload(context: DownloadTaskSourceContext(guid: "other-guid",
            podcastURL: fixture.feed, originalAudioURL: fixture.audioURL, transferID: UUID()),
            download: original.download, requestURL: original.requestURL, requiresCredentials: false,
            waiting: .none, origin: origin)
        for rejected in [future, inconsistent] {
            do { _ = try await store.acceptRequest(rejected); XCTFail("unsupported or inconsistent request must fail closed") }
            catch { }
            XCTAssertEqual(try Data(contentsOf: ownerURL(fixture)), bytes)
            let retained = try await store.acceptedRequest(guid: fixture.guid)
            XCTAssertEqual(retained, receipt)
        }
    }

    func test_managerReceiptPrecedesTransport_andCarriesCredentialFreeOriginalRequestAndPolicy() async throws {
        for protected in [false, true] {
            let fixture = try fixture()
            let transport = FakeDownloadTransport()
            let ownerFile = ownerURL(fixture)
            transport.willStart = { context in
                let bytes = try? Data(contentsOf: ownerFile)
                let object = bytes.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                XCTAssertNotNil(object?["acceptedRequest"], "transport must see an already committed full request")
                XCTAssertEqual(object?["transferID"] as? String, context.transferID?.uuidString)
            }
            let manager = try await manager(fixture, transport: transport)
            let requested = request(fixture, protected: protected)
            let outcome = try? await manager.acceptDownload(requested, cellularAllowed: !protected,
                origin: origin, isUserRequestedReplacement: protected)
            let receipt = try XCTUnwrap(accepted(outcome))
            XCTAssertEqual(receipt.payload.context.guid, fixture.guid)
            XCTAssertEqual(receipt.payload.context.podcastURL, fixture.feed)
            XCTAssertEqual(receipt.payload.context.originalAudioURL, fixture.audioURL)
            XCTAssertNotNil(receipt.payload.context.transferID)
            XCTAssertEqual(receipt.payload.context.isUserRequestedReplacement, protected)
            XCTAssertEqual(receipt.payload.origin, origin)
            XCTAssertEqual(receipt.payload.download.title, requested.record.title)
            XCTAssertEqual(receipt.payload.download.createdAt, requested.record.createdAt)
            XCTAssertEqual(receipt.payload.download.privacyMode, true)
            XCTAssertEqual(receipt.payload.download.cellularAllowed, !protected)
            XCTAssertEqual(receipt.payload.requiresCredentials, protected)
            XCTAssertEqual(receipt.payload.waiting, protected ? .wifi : .none)
            let reopened = try await DownloadSourceMetadataStore(directory: fixture.directory)
                .acceptedRequest(guid: fixture.guid)
            XCTAssertEqual(reopened, receipt)
            await manager.waitForSettledOperations()
            await manager.waitForRecordWrites()
            XCTAssertEqual(transport.started.count, protected ? 0 : 1)
            if protected {
                XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .waitingForWiFi)
            } else {
                XCTAssertEqual(transport.started.first?.context, receipt.payload.context)
            }
            try assertNoPersistedCredentials(in: fixture.directory)
        }
    }

    func test_parkedOwnerCommitCannotAnnounceReceiptOrStartTransport_forNormalAndWaitingRequests() async throws {
        for protected in [false, true] {
            let fixture = try fixture()
            let gate = DownloadTestGate()
            let entered = expectation(description: "accepted-owner commit entered \(protected)")
            let store = DownloadSourceMetadataStore(directory: fixture.directory, acceptanceWillCommit: { _ in
                entered.fulfill()
                await gate.wait()
            })
            let transport = FakeDownloadTransport()
            let manager = try await manager(fixture, store: store, transport: transport)
            var finished = false
            let task = Task {
                defer { finished = true }
                return try? await manager.acceptDownload(request(fixture, protected: protected),
                    cellularAllowed: !protected, origin: origin)
            }
            let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 1)
            XCTAssertEqual(reached, .completed, "exercise the actual acceptance boundary")
            if reached == .completed {
                XCTAssertFalse(finished, "an enqueued persistence task is not an acceptance receipt")
                XCTAssertTrue(transport.started.isEmpty)
                XCTAssertNil(manager.activeDownloads[fixture.guid], "waiting success also follows the durable boundary")
                let before = try await DownloadSourceMetadataStore(directory: fixture.directory)
                    .acceptedRequest(guid: fixture.guid)
                XCTAssertNil(before)
            }
            await gate.open()
            let result = await task.value
            XCTAssertNotNil(accepted(result))
        }
    }

    func test_cancellationWhileOwnerCommitIsParkedLeavesNoAcceptedPayloadOrTransport() async throws {
        let fixture = try fixture()
        let gate = DownloadTestGate()
        let entered = expectation(description: "cancellable acceptance entered")
        let store = DownloadSourceMetadataStore(directory: fixture.directory, acceptanceWillCommit: { _ in
            entered.fulfill()
            await gate.wait()
        })
        let transport = FakeDownloadTransport()
        let manager = try await manager(fixture, store: store, transport: transport)
        let task = Task { try? await manager.acceptDownload(request(fixture), origin: origin) }
        let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 1)
        XCTAssertEqual(reached, .completed)
        task.cancel()
        await gate.open()
        let outcome = await task.value
        XCTAssertNil(outcome)
        await manager.waitForSettledOperations()
        XCTAssertTrue(transport.started.isEmpty)
        let receipt = try await DownloadSourceMetadataStore(directory: fixture.directory)
            .acceptedRequest(guid: fixture.guid)
        XCTAssertNil(receipt, "recheck cancellation after the commit hook, before writing authority")
    }

    func test_freshManagerPreservesRestartReadableWaitingAuthorityWithoutRecordOrPendingMirrors() async throws {
        let fixture = try fixture()
        let expected = try payload(fixture, waiting: true, replacement: true)
        let store = DownloadSourceMetadataStore(directory: fixture.directory)
        let result = try? await store.acceptRequest(expected)
        let receipt = try XCTUnwrap(result)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("_pending.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("_download_records.json").path))
        let transport = FakeDownloadTransport()
        _ = try await manager(fixture, transport: transport)
        // Slice 1 proves restart-readable authority survives initialization. Reconstructing rows
        // and replaying accepted work, including terminal-state precedence, are slice 2.
        XCTAssertTrue(transport.started.isEmpty, "a restart cannot send protected work unauthenticated")
        let reopened = try await DownloadSourceMetadataStore(directory: fixture.directory)
            .acceptedRequest(guid: fixture.guid)
        XCTAssertEqual(reopened, receipt, "startup cannot replace the accepted transfer UUID/generation")
    }

    func test_unreadableOptionalPayloadPreservesCompletedAuthority_butCannotBecomeALegacyUpgrade() async throws {
        for damage in ["null", "malformed", "future", "settled"] {
            let fixture = try fixture()
            let request = try payload(fixture)
            let id = try XCTUnwrap(request.context.transferID)
            let recovery = CompletedDownloadRecovery(directory: fixture.directory)
            let generation = try recovery.accept(guid: fixture.guid, id: id)
            let unit = CompletedDownloadRecoveryRecord(transferID: id, generation: generation,
                context: request.context, download: request.download, responseStatus: 200,
                requestURL: request.requestURL)
            _ = try recovery.retainCompletedDownload(temporaryURL: fixture.stage(), record: unit)
            let ownerFile = ownerURL(fixture)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: ownerFile)) as? [String: Any])
            if damage == "null" { object["acceptedRequest"] = NSNull() }
            else if damage == "malformed" { object["acceptedRequest"] = "truncated request" }
            else if damage == "settled" {
                object["acceptedRequest"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request))
                object["settledRequestRecord"] = "unreadable terminal metadata"
            } else {
                var future = request
                future.version = 2
                object["acceptedRequest"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(future))
            }
            let evidence = try JSONSerialization.data(withJSONObject: object)
            try evidence.write(to: ownerFile, options: .atomic)
            let restarted = CompletedDownloadRecovery(directory: fixture.directory)
            XCTAssertEqual(try restarted.generation(guid: fixture.guid, id: id), generation)
            XCTAssertEqual(try restarted.recoverableCompletedDownloads().map(\.transferID), [id],
                "optional request damage cannot revoke valid completed-byte ownership")
            let store = DownloadSourceMetadataStore(directory: fixture.directory)
            let accepted = try? await store.acceptedRequest(guid: fixture.guid)
            XCTAssertNil(accepted)
            do { _ = try await store.acceptRequest(request); XCTFail("present-but-unreadable is not absent legacy payload") }
            catch { }
            XCTAssertEqual(try Data(contentsOf: ownerFile), evidence, "preserve unsupported/corrupt authority for recovery")
        }
    }

    func test_alreadyCompletedRequiresVerifiedMatchingSource_notOnlyGUID() async throws {
        let fixture = try fixture()
        let identity = try fixture.seed()
        let transport = FakeDownloadTransport()
        let manager = try await manager(fixture, transport: transport)
        let matching = try? await manager.acceptDownload(request(fixture), origin: origin)
        XCTAssertEqual(matching, .alreadyCompleted(identity))
        let otherURL = "https://different.example/episode.mp3"
        var otherRecord = request(fixture).record
        otherRecord.audioUrl = otherURL
        let wrong = DownloadRequest(guid: fixture.guid, audioUrl: otherURL,
            authHeaders: nil, privacyMode: false, podcastUrl: fixture.feed, record: otherRecord)
        do {
            let outcome = try await manager.acceptDownload(wrong, origin: origin)
            XCTFail("a file for another source must not settle this discovery: \(outcome)")
        } catch DownloadAcceptanceError.conflictingRequest {
            // Request and record agree; the existing file's verified source conflicts.
        } catch {
            XCTFail("expected source conflict, not an earlier validation failure: \(error)")
        }
        XCTAssertTrue(transport.started.isEmpty)
        XCTAssertEqual(manager.localUrl(for: fixture.guid), fixture.audio)
        XCTAssertEqual(try Data(contentsOf: fixture.audio), fixture.oldBytes)
    }

    func test_guidOnlyCompletedFileWithoutSourceProofCannotSettleDiscovery() async throws {
        let fixture = try fixture()
        try fixture.oldBytes.write(to: fixture.audio)
        try fixture.write([fixture.guid: fixture.audio.lastPathComponent], to: fixture.manifestURL)
        let transport = FakeDownloadTransport()
        let manager = try await manager(fixture, transport: transport)
        XCTAssertEqual(manager.localUrl(for: fixture.guid), fixture.audio, "the legacy file is playable")
        let proof = try await DownloadSourceMetadataStore(directory: fixture.directory)
            .verifiedIdentity(guid: fixture.guid, fileURL: fixture.audio)
        XCTAssertNil(proof, "the GUID-only file has no verified source identity")

        do {
            let outcome = try await manager.acceptDownload(request(fixture), origin: origin)
            XCTFail("a GUID-only file must not settle this discovery: \(outcome)")
        } catch DownloadAcceptanceError.conflictingRequest {
            // Missing source proof cannot establish the requested identity.
        } catch {
            XCTFail("expected missing-proof conflict, not an earlier failure: \(error)")
        }
        XCTAssertTrue(transport.started.isEmpty)
        XCTAssertEqual(manager.localUrl(for: fixture.guid), fixture.audio)
        XCTAssertEqual(try Data(contentsOf: fixture.audio), fixture.oldBytes)
    }
}
