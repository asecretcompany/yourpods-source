import XCTest
@testable import YourPods

@MainActor
final class DownloadAcceptanceReplayTests: XCTestCase {
    private var fixtures: [DownloadSourceFixture] = []
    private var managers: [DownloadManager] = []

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

    private func seed(_ fixture: DownloadSourceFixture, protected: Bool = false,
                      origin: DownloadDiscoveryOrigin? = nil) async throws -> DownloadRequestReceipt {
        var record = DownloadRecord(queueItem: DownloadRecordFixtures.queueItem(fixture.guid,
            title: "Accepted original title", podcastUrl: fixture.feed, audioUrl: fixture.audioURL),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        record.privacyMode = true
        record.cellularAllowed = !protected
        let payload = DownloadAcceptancePayload(context: DownloadTaskSourceContext(guid: fixture.guid,
            podcastURL: fixture.feed, originalAudioURL: fixture.audioURL, transferID: UUID()),
            download: record, requestURL: try XCTUnwrap(URL(string: fixture.audioURL)),
            requiresCredentials: protected, waiting: protected ? .wifi : .none, origin: origin)
        return try await DownloadSourceMetadataStore(directory: fixture.directory).acceptRequest(payload)
    }

    private func manager(_ fixture: DownloadSourceFixture, store: DownloadSourceMetadataStore? = nil,
                         transport: FakeDownloadTransport = FakeDownloadTransport()) -> DownloadManager {
        let manager = DownloadManager(downloadsDirectory: fixture.directory,
            sourceMetadataStore: store, transport: transport)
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

    func test_dormantAcceptedDiscoveryRequestReplaysOnceWhenOriginalProfileOwnerReturns() async throws {
        let source = try fixture()
        let profiles = try DiscoveryProfileFixture()
        defer { profiles.remove() }
        let ownerA = profiles.owner(profiles.a)
        let ownerB = profiles.owner(profiles.b)
        let eventID = UUID()
        let original = try await seed(source, origin: DownloadDiscoveryOrigin(ownerKey: ownerA, eventID: eventID))

        // Move away before attaching the rehydrating DownloadManager. Its normal launch path must
        // leave A's accepted receipt dormant while B owns the current binding.
        try await profiles.manager.withDiscoveryBindingPublication(profile: profiles.b,
            activeProfileID: profiles.b.id, client: nil) {
            profiles.settings.activeProfileId = profiles.b.id
            profiles.manager.switchActiveProfile(to: profiles.b.id)
            profiles.manager.setSyncClient(nil, deviceId: profiles.b.deviceId)
        }
        XCTAssertEqual(profiles.manager.captureDiscoveryLease()?.ownerKey, ownerB)

        let transport = FakeDownloadTransport()
        let downloads = manager(source, transport: transport)
        profiles.manager.downloadManager = downloads // installs the production owner-authorization closure
        try await settle(downloads)
        XCTAssertTrue(transport.started.isEmpty, "an accepted A receipt remains dormant while B is current")
        let dormant = try await DownloadSourceMetadataStore(directory: source.directory)
            .acceptedRequest(guid: source.guid)
        XCTAssertEqual(dormant, original, "dormancy preserves the accepted original authority")

        // Returning to A runs the same publication wrapper used by profile switching. The additive
        // post-publication hook must replay the persisted receipt once through the existing transport.
        try await profiles.manager.withDiscoveryBindingPublication(profile: profiles.a,
            activeProfileID: profiles.a.id, client: nil) {
            profiles.settings.activeProfileId = profiles.a.id
            profiles.manager.switchActiveProfile(to: profiles.a.id)
            profiles.manager.setSyncClient(nil, deviceId: profiles.a.deviceId)
        }
        await downloads.waitForSettledOperations()
        XCTAssertEqual(profiles.manager.captureDiscoveryLease()?.ownerKey, ownerA)
        XCTAssertEqual(transport.started.count, 1, "returning to the original owner starts one accepted transfer")
        let started = try XCTUnwrap(transport.started.first)
        XCTAssertEqual(started.context, original.payload.context, "replay keeps the accepted transfer UUID and source")
        let replayed = try await DownloadSourceMetadataStore(directory: source.directory)
            .acceptedRequest(guid: source.guid)
        XCTAssertEqual(replayed, original, "starting transport does not rewrite or relabel origin")

        // An ordinary same-owner publication may recheck receipts, but a live transfer token prevents
        // another transport from being created for the same accepted request.
        try await profiles.manager.withDiscoveryBindingPublication(profile: profiles.a,
            activeProfileID: profiles.a.id, client: nil) {
            profiles.manager.setSyncClient(nil, deviceId: profiles.a.deviceId)
        }
        await downloads.waitForSettledOperations()
        XCTAssertEqual(transport.started.count, 1, "a live accepted transfer is never duplicated")
        let final = try await DownloadSourceMetadataStore(directory: source.directory)
            .acceptedRequest(guid: source.guid)
        XCTAssertEqual(final, original)
        XCTAssertEqual(final?.payload.origin?.ownerKey, ownerA)
        XCTAssertEqual(final?.payload.origin?.eventID, eventID)
    }

    func test_restartReconcilesAuthorityAfterTaskEnumeration_withLiveAndCompletedEvidenceTakingPrecedence() async throws {
        for state in ["missing", "live", "completed", "retained"] {
            let fixture = try fixture()
            let receipt = try await seed(fixture)
            let payload = receipt.payload
            if state == "completed" { _ = try fixture.seed() }
            if state == "retained" {
                let unit = CompletedDownloadRecoveryRecord(transferID: try XCTUnwrap(payload.context.transferID),
                    generation: receipt.generation, context: payload.context, download: payload.download,
                    responseStatus: 200, requestURL: payload.requestURL)
                _ = try CompletedDownloadRecovery(directory: fixture.directory)
                    .retainCompletedDownload(temporaryURL: fixture.stage(), record: unit)
            }
            let transport = FakeDownloadTransport()
            if state == "live" {
                transport.tasks = [DownloadTransportTask(taskIdentifier: 41, context: payload.context,
                    session: .anyNetwork, bytesReceived: 2, bytesExpected: 10)]
            }
            let gate = DownloadTestGate()
            let enumerating = expectation(description: "enumerating actual live tasks: \(state)")
            transport.allTasksGate = gate
            transport.willEnumerate = { enumerating.fulfill() }
            let manager = self.manager(fixture, transport: transport)
            transport.willStart = { [weak manager] context in
                XCTAssertEqual(context, payload.context, "replay keeps its accepted UUID and source")
                XCTAssertEqual(manager?.record(for: fixture.guid), payload.download,
                    "accepted metadata is restored before creating a transport")
            }
            let entered = await XCTWaiter.fulfillment(of: [enumerating], timeout: 2)
            XCTAssertEqual(entered, .completed)
            XCTAssertTrue(transport.started.isEmpty, "finish live-task enumeration before deciding missing transport")
            transport.willEnumerate = nil
            await gate.open()
            try await settle(manager)
            XCTAssertEqual(transport.started.count, state == "missing" ? 1 : 0, state)
            XCTAssertTrue(transport.cancelled.isEmpty, "existing matching live work is retained")
            if state == "missing" || state == "live" {
                XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .downloading, state)
                XCTAssertEqual(manager.record(for: fixture.guid), payload.download, state)
                let restored = try await DownloadSourceMetadataStore(directory: fixture.directory)
                    .acceptedRequest(guid: fixture.guid)
                XCTAssertEqual(restored, receipt)
                await manager.rehydrate()
                await manager.waitForSettledOperations()
                XCTAssertEqual(transport.started.count, state == "missing" ? 1 : 0, "repeat reconciliation is idempotent")
            } else {
                let local = try XCTUnwrap(manager.localUrl(for: fixture.guid), state)
                XCTAssertEqual(try Data(contentsOf: local), state == "completed" ? fixture.oldBytes : fixture.newBytes)
                let request = try await DownloadSourceMetadataStore(directory: fixture.directory)
                    .acceptedRequest(guid: fixture.guid)
                XCTAssertNil(request, "completed bytes settle unfinished-request replay without revoking transfer authority")
                XCTAssertEqual(try CompletedDownloadRecovery(directory: fixture.directory).generation(
                    guid: fixture.guid, id: try XCTUnwrap(payload.context.transferID)), receipt.generation)
            }
        }
    }

    func test_downloadNowDurablyOverridesAcceptedProtectedWiFiPolicy_beforeStartAndRestart() async throws {
        for initiallyHasCredentials in [false, true] {
            let fixture = try fixture()
            let store = DownloadSourceMetadataStore(directory: fixture.directory)
            let transport = FakeDownloadTransport()
            let manager = self.manager(fixture, store: store, transport: transport)
            manager.networkMonitor = MockNetworkMonitor(isExpensive: true)
            manager.authHeaderResolver = { _ in initiallyHasCredentials ? "Basic control-secret" : nil }
            let calls = DownloadReplayProtectedCalls()
            let gate = DownloadTestGate()
            let entered = initiallyHasCredentials
                ? expectation(description: "accepted Download Now enters protected transfer") : nil
            manager.protectedDownloader = { request in
                let receipt = try await store.acceptedRequest(guid: fixture.guid)
                await calls.record(request, receipt: receipt)
                entered?.fulfill()
                await gate.wait()
                throw URLError(.cancelled)
            }
            try await settle(manager)
            var record = DownloadRecord(queueItem: DownloadRecordFixtures.queueItem(fixture.guid,
                podcastUrl: fixture.feed, audioUrl: fixture.audioURL), createdAt: Date())
            record.privacyMode = true
            let request = DownloadRequest(guid: fixture.guid, audioUrl: fixture.audioURL,
                authHeaders: ["Authorization": "Basic admission-secret"], privacyMode: true,
                podcastUrl: fixture.feed, record: record)
            let outcome = try await manager.acceptDownload(request, cellularAllowed: false)
            guard case .accepted(let original) = outcome else {
                XCTFail("precondition: accepted protected request")
                await gate.open()
                continue
            }
            XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .waitingForWiFi)
            XCTAssertFalse(original.payload.download.cellularAllowed)
            let initialCalls = await calls.values
            XCTAssertTrue(initialCalls.isEmpty)

            await manager.downloadNow(guid: fixture.guid)
            if let entered {
                let didEnter = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
                XCTAssertEqual(didEnter, .completed, "explicit Download Now must override Wi-Fi waiting")
            }
            let updated = try await store.acceptedRequest(guid: fixture.guid)
            XCTAssertEqual(updated?.payload.download.cellularAllowed, true,
                "the listener override must survive loss of the record/pending mirrors")
            XCTAssertEqual(updated?.payload.context, original.payload.context)
            XCTAssertEqual(updated?.generation, original.generation)
            let started = await calls.values
            XCTAssertEqual(started.count, initiallyHasCredentials ? 1 : 0)
            if let call = started.first {
                XCTAssertEqual(call.receipt?.payload.context, original.payload.context)
                XCTAssertEqual(call.receipt?.generation, original.generation)
                XCTAssertEqual(call.request.value(forHTTPHeaderField: "Authorization"), "Basic control-secret")
            }
            XCTAssertTrue(transport.started.isEmpty)
            await manager.downloadNow(guid: fixture.guid)
            let repeated = await calls.values
            XCTAssertEqual(repeated.count, started.count, "repeated control joins the same owned transfer")
            await manager.waitForRecordWrites()
            for name in ["_download_records.json", "_pending.json"] {
                let mirror = fixture.directory.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: mirror.path) { try FileManager.default.removeItem(at: mirror) }
            }

            // A second isolated manager models process loss, not a second live network process.
            // Both fake transfers stay parked until all restart assertions have been made.
            let restartedCalls = DownloadReplayProtectedCalls()
            let restartedGate = DownloadTestGate()
            let restartedEntered = expectation(description: "fresh manager honors explicit cellular policy")
            let restarted = self.manager(fixture)
            restarted.networkMonitor = MockNetworkMonitor(isExpensive: true)
            restarted.authHeaderResolver = { _ in "Basic restored-secret" }
            restarted.protectedDownloader = { request in
                let receipt = try await store.acceptedRequest(guid: fixture.guid)
                await restartedCalls.record(request, receipt: receipt)
                restartedEntered.fulfill()
                await restartedGate.wait()
                throw URLError(.cancelled)
            }
            try await restarted.waitUntilReady()
            // waitForSettledOperations includes the deliberately parked transfer; use entry as proof instead.
            let didRestart = await XCTWaiter.fulfillment(of: [restartedEntered], timeout: 2)
            XCTAssertEqual(didRestart, .completed)
            let resumed = await restartedCalls.values
            XCTAssertEqual(resumed.count, 1)
            XCTAssertEqual(resumed.first?.receipt?.generation, original.generation)
            XCTAssertEqual(resumed.first?.receipt?.payload.context, original.payload.context)
            XCTAssertEqual(resumed.first?.request.value(forHTTPHeaderField: "Authorization"), "Basic restored-secret")
            await gate.open()
            await restartedGate.open()
            await manager.waitForSettledOperations()
            await restarted.waitForSettledOperations()
        }
    }

    func test_terminalOwnerFailureRetiresDeadRuntime_andKeepsBoundedRetryAndRestartRecovery() async throws {
        for phase in [CompletedDownloadRecovery.Phase.acceptedSettlementRead, .acceptedSettlementWrite] {
            for restart in [false, true] {
                let fixture = try fixture()
                let fault = DownloadTerminalOwnerFault(phase: phase)
                let store = DownloadSourceMetadataStore(directory: fixture.directory,
                    recoveryHook: { try fault.visit($0) })
                let transport = FakeDownloadTransport()
                let manager = self.manager(fixture, store: store, transport: transport)
                try await settle(manager)
                let record = DownloadRecord(queueItem: DownloadRecordFixtures.queueItem(fixture.guid,
                    podcastUrl: fixture.feed, audioUrl: fixture.audioURL), createdAt: Date())
                let outcome = try await manager.acceptDownload(DownloadRequest(guid: fixture.guid,
                    audioUrl: fixture.audioURL, authHeaders: nil, privacyMode: true,
                    podcastUrl: fixture.feed, record: record))
                guard case .accepted(let receipt) = outcome else {
                    XCTFail("precondition: real successful accepted request")
                    continue
                }
                await manager.waitForSettledOperations()
                let started = try XCTUnwrap(transport.started.first)
                let ownerURL = fixture.directory.appendingPathComponent(".download-resume")
                    .appendingPathComponent("owner-\(CompletedDownloadRecovery.key(fixture.guid)).json")
                let originalBytes = try Data(contentsOf: ownerURL)
                let completions = TestBox(0)
                manager.backgroundSessionCompletionHandler = { completions.value += 1 }
                fault.enable()
                manager.handleTaskCompleted(taskIdentifier: started.taskIdentifier, context: started.context,
                    requestURL: receipt.payload.requestURL, error: URLError(.cannotConnectToHost))
                manager.completeBackgroundEvents(forSessionIdentifier: nil)
                XCTAssertEqual(completions.value, 0, "do not release the handler ahead of the terminal decision")
                await manager.waitForSettledOperations()
                await manager.waitForRecordWrites()

                XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .failed,
                    "an ended transfer must offer Retry/Remove even if owner persistence failed")
                XCTAssertNotNil(manager.activeDownloads[fixture.guid]?.failure)
                XCTAssertFalse(manager.canPause(guid: fixture.guid), "the ended task is no longer pausable")
                XCTAssertEqual(completions.value, 1, "bounded failure handling must release the system assertion")
                XCTAssertGreaterThanOrEqual(fault.attempts, 1)
                XCTAssertLessThanOrEqual(fault.attempts, 2, "persistent storage failure must not spin")
                XCTAssertEqual(try Data(contentsOf: ownerURL), originalBytes,
                    "injected owner I/O failure preserves valid authority, never manufactured corruption")
                let stillOwed = try await DownloadSourceMetadataStore(directory: fixture.directory)
                    .acceptedRequest(guid: fixture.guid)
                XCTAssertEqual(stillOwed, receipt, "a failed write is not terminal acknowledgement")
                manager.handleTaskProgress(taskIdentifier: started.taskIdentifier, context: started.context,
                    written: 75, expected: 100)
                XCTAssertEqual(manager.activeDownloads[fixture.guid]?.progress, 0)
                let attempts = fault.attempts
                manager.handleTaskCompleted(taskIdentifier: started.taskIdentifier, context: started.context,
                    requestURL: receipt.payload.requestURL, error: URLError(.cannotConnectToHost))
                await manager.waitForSettledOperations()
                XCTAssertEqual(fault.attempts, attempts, "duplicate callbacks from the dead runtime task are retired")
                XCTAssertEqual(completions.value, 1)
                XCTAssertEqual(transport.started.count, 1, "failure handling cannot invent a fresh transfer")

                fault.disable()
                if restart {
                    let after = FakeDownloadTransport()
                    let fresh = self.manager(fixture, transport: after)
                    try await settle(fresh)
                    XCTAssertEqual(fresh.activeDownloads[fixture.guid]?.status, .failed)
                    XCTAssertTrue(after.started.isEmpty,
                        "fresh recovery persists the retained failure before any transport decision")
                    fresh.retry(guid: fixture.guid)
                    await fresh.waitForSettledOperations()
                    XCTAssertEqual(after.started.count, 1, "explicit Retry remains usable after restart")
                    if let retried = after.started.first {
                        XCTAssertNotEqual(retried.context.transferID, started.context.transferID)
                        XCTAssertEqual(retried.context.originalAudioURL, started.context.originalAudioURL)
                    }
                } else {
                    manager.retry(guid: fixture.guid)
                    await manager.waitForSettledOperations()
                    XCTAssertEqual(transport.started.count, 2,
                        "the ended token cannot permanently block explicit Retry in the current process")
                    if transport.started.count == 2 {
                        XCTAssertNotEqual(transport.started[1].context.transferID, started.context.transferID)
                    }
                }
                XCTAssertEqual(completions.value, 1)
            }
        }
    }

    func test_terminalSettlementCoexistsWithDownloadNowPermission_andRejectsNewerTransfer() async throws {
        for control in ["none", "permit-cellular", "permit-cellular-write-failure", "replace-transfer"] {
            let fixture = try fixture()
            let terminalEntered = expectation(description: "captured old terminal receipt: \(control)")
            let race = DownloadTerminalPolicyRaceGate(onFirstSettlement: { terminalEntered.fulfill() })
            let writeFault = DownloadTerminalOwnerFault(phase: .acceptedSettlementWrite)
            let store = DownloadSourceMetadataStore(directory: fixture.directory,
                recoveryHook: { try writeFault.visit($0) },
                settlementWillCommit: { receipt in await race.beforeSettlement(receipt) })
            let transport = FakeDownloadTransport()
            let manager = self.manager(fixture, store: store, transport: transport)
            manager.networkMonitor = MockNetworkMonitor(isExpensive: false)
            manager.authHeaderResolver = { _ in "Basic control-secret" }
            let firstStarted = expectation(description: "initial protected transfer entered")
            let secondStarted = expectation(description: "explicit replacement or Retry entered")
            let failFirst = DownloadTestGate()
            let finishSecond = DownloadTestGate()
            manager.protectedDownloader = { _ in
                let number = await race.nextTransfer()
                if number == 1 {
                    firstStarted.fulfill()
                    await failFirst.wait()
                } else {
                    if number == 2 { secondStarted.fulfill() }
                    await finishSecond.wait()
                }
                throw URLError(.cannotConnectToHost)
            }
            try await settle(manager)
            var record = DownloadRecord(queueItem: DownloadRecordFixtures.queueItem(fixture.guid,
                podcastUrl: fixture.feed, audioUrl: fixture.audioURL), createdAt: Date())
            record.privacyMode = true
            let request = DownloadRequest(guid: fixture.guid, audioUrl: fixture.audioURL,
                authHeaders: ["Authorization": "Basic initial-secret"], privacyMode: true,
                podcastUrl: fixture.feed, record: record)
            let outcome = try await manager.acceptDownload(request, cellularAllowed: false)
            guard case .accepted(let original) = outcome else {
                XCTFail("precondition: accepted protected request")
                await failFirst.open(); await finishSecond.open(); await race.release()
                continue
            }
            let didStart = await XCTWaiter.fulfillment(of: [firstStarted], timeout: 2)
            XCTAssertEqual(didStart, .completed)
            XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .downloading)
            XCTAssertFalse(original.payload.download.cellularAllowed)
            let completions = TestBox(0)
            let released = expectation(description: "old terminal decision releases its session handler")
            released.assertForOverFulfill = true
            let sessionIdentifier = DownloadManager.sessionIdentifier(for:
                manager.activeDownloads[fixture.guid]?.session ?? .wifiOnly)
            DownloadManager.handleBackgroundSessionEvents(identifier: sessionIdentifier) {
                completions.value += 1
                released.fulfill()
            }
            await failFirst.open()
            let entered = await XCTWaiter.fulfillment(of: [terminalEntered], timeout: 2)
            XCTAssertEqual(entered, .completed)
            let captured = await race.capturedReceipt
            XCTAssertEqual(captured, original, "the real failure decision already holds R")
            manager.completeBackgroundEvents(forSessionIdentifier: sessionIdentifier)
            XCTAssertEqual(completions.value, 0)
            var replacement: DownloadRequestReceipt?
            var permittedBeforeFailure: DownloadRequestReceipt?
            let permitsCellular = control.hasPrefix("permit-cellular")
            if permitsCellular {
                manager.networkMonitor = MockNetworkMonitor(isExpensive: true)
                await manager.downloadNow(guid: fixture.guid)
                let permitted = try? await store.acceptedRequest(guid: fixture.guid)
                XCTAssertEqual(permitted?.payload.download.cellularAllowed, true,
                    "persist R-prime while terminal settlement remains parked")
                XCTAssertEqual(permitted?.payload.context, original.payload.context)
                XCTAssertEqual(permitted?.generation, original.generation)
                XCTAssertNotEqual(permitted, original)
                permittedBeforeFailure = permitted
                if control == "permit-cellular-write-failure" { writeFault.enable() }
                XCTAssertEqual(completions.value, 0, "permission mutation cannot release terminal accounting")
            } else if control == "replace-transfer" {
                // Real explicit retirement/replacement, not a manufactured owner-file edit.
                manager.cancelDownload(guid: fixture.guid)
                do {
                    let newer = try await manager.acceptDownload(request, cellularAllowed: true)
                    if case .accepted(let receipt) = newer { replacement = receipt }
                    else { XCTFail("expected a new accepted transfer") }
                } catch { XCTFail("explicit replacement failed: \(error)") }
                let didReplace = await XCTWaiter.fulfillment(of: [secondStarted], timeout: 2)
                XCTAssertEqual(didReplace, .completed)
                XCTAssertNotEqual(replacement?.payload.context.transferID, original.payload.context.transferID)
                XCTAssertGreaterThan(replacement?.generation ?? 0, original.generation)
            }
            await race.release()
            if control == "replace-transfer" {
                // The newer network operation is deliberately still running. Wait for the old
                // finalization handler, rather than joining unrelated live network work.
                let didRelease = await XCTWaiter.fulfillment(of: [released], timeout: 2)
                XCTAssertEqual(didRelease, .completed)
                XCTAssertEqual(completions.value, 1)
                let retained = try? await store.requestRecoveryState(guid: fixture.guid)
                XCTAssertEqual(retained?.receipt, replacement)
                XCTAssertNil(retained?.settledRecord, "old R cannot terminally settle a newer UUID/generation")
                XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .downloading,
                    "the old failure cannot change the newer live row")
            } else {
                await manager.waitForSettledOperations()
                await manager.waitForRecordWrites()
                let didRelease = await XCTWaiter.fulfillment(of: [released], timeout: 2)
                XCTAssertEqual(didRelease, .completed)
                XCTAssertEqual(completions.value, 1)
                XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .failed,
                    "a valid monotonic permission successor must not strand the dead runtime token")
                let terminal = try? await store.requestRecoveryState(guid: fixture.guid)
                XCTAssertEqual(terminal?.receipt.payload.context, original.payload.context)
                XCTAssertEqual(terminal?.receipt.generation, original.generation)
                XCTAssertEqual(terminal?.receipt.payload.download.cellularAllowed, permitsCellular)
                XCTAssertEqual(manager.record(for: fixture.guid)?.cellularAllowed, permitsCellular,
                    "the failure path cannot put the captured pre-await policy back into the live record")
                if control == "permit-cellular-write-failure" {
                    XCTAssertEqual(writeFault.attempts, 1, "the intended write boundary refused settlement once")
                    XCTAssertEqual(terminal?.receipt, permittedBeforeFailure,
                        "R-prime remains authoritative and unchanged when its terminal write fails")
                    XCTAssertNil(terminal?.settledRecord, "failed persistence cannot acknowledge terminal settlement")
                } else {
                    XCTAssertNotNil(terminal?.settledRecord?.failure)
                    XCTAssertEqual(terminal?.settledRecord?.cellularAllowed, permitsCellular,
                        "settling R must preserve R-prime's authoritative network permission")
                }
                writeFault.disable()
                manager.retry(guid: fixture.guid)
                let didRetry = await XCTWaiter.fulfillment(of: [secondStarted], timeout: 2)
                XCTAssertEqual(didRetry, .completed, "Retry must acquire a new usable runtime transfer")
                let ownerURL = fixture.directory.appendingPathComponent(".download-resume")
                    .appendingPathComponent("owner-\(CompletedDownloadRecovery.key(fixture.guid)).json")
                let ownerData = try? Data(contentsOf: ownerURL)
                let ownerObject = ownerData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                XCTAssertNotEqual(ownerObject?["transferID"] as? String, original.payload.context.transferID?.uuidString)
            }
            await finishSecond.open()
            await manager.waitForSettledOperations()
            await manager.waitForRecordWrites()
            XCTAssertEqual(completions.value, 1, "completion is released once, even after the later explicit control")
            let transfers = await race.transferCount
            XCTAssertEqual(transfers, 2, "one original plus one explicit replacement/Retry, never an automatic duplicate")
        }
    }

    func test_newProtectedAcceptanceAfterRetirement_resumesOnWiFiOrDownloadNow() async throws {
        for action in ["cancel", "delete"] {
            for release in ["wifi", "downloadNow"] {
                let fixture = try fixture()
                let store = DownloadSourceMetadataStore(directory: fixture.directory)
                let manager = self.manager(fixture, store: store)
                manager.networkMonitor = MockNetworkMonitor(isExpensive: true)
                manager.authHeaderResolver = { _ in "Basic current-secret" }
                let calls = DownloadReplayProtectedCalls()
                manager.protectedDownloader = { request in
                    let receipt = try await store.acceptedRequest(guid: fixture.guid)
                    await calls.record(request, receipt: receipt)
                    throw URLError(.notConnectedToInternet)
                }
                try await settle(manager)
                let record = DownloadRecord(queueItem: DownloadRecordFixtures.queueItem(fixture.guid,
                    podcastUrl: fixture.feed, audioUrl: fixture.audioURL), createdAt: Date())
                let request = DownloadRequest(guid: fixture.guid, audioUrl: fixture.audioURL,
                    authHeaders: ["Authorization": "Basic original-secret"], privacyMode: true,
                    podcastUrl: fixture.feed, record: record)
                guard case .accepted(let old) = try await manager.acceptDownload(request, cellularAllowed: false) else {
                    XCTFail("expected original acceptance")
                    continue
                }
                if action == "cancel" { manager.cancelDownload(guid: fixture.guid) }
                else { manager.deleteDownload(guid: fixture.guid) }
                await manager.waitForSettledOperations()
                guard case .accepted(let current) = try await manager.acceptDownload(request, cellularAllowed: false) else {
                    XCTFail("expected new acceptance")
                    continue
                }
                XCTAssertGreaterThan(current.generation, old.generation)
                XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .waitingForWiFi)
                manager.handleTaskProgress(taskIdentifier: 999, context: old.payload.context, written: 9, expected: 10)
                manager.handleTaskCompleted(taskIdentifier: 999, context: old.payload.context,
                    requestURL: old.payload.requestURL, error: URLError(.networkConnectionLost))
                XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .waitingForWiFi,
                    "retired callbacks cannot change the newer waiting request")
                if release == "wifi" {
                    manager.networkMonitor = MockNetworkMonitor(isExpensive: false)
                    manager.resumePendingProtectedDownloads()
                } else {
                    await manager.downloadNow(guid: fixture.guid)
                }
                await manager.waitForSettledOperations()
                let started = await calls.values
                XCTAssertEqual(started.count, 1, "\(action), \(release): new acceptance must resume")
                XCTAssertEqual(started.first?.receipt?.generation, current.generation)
                XCTAssertEqual(started.first?.receipt?.payload.context, current.payload.context)
            }
        }
    }

    func test_retiredCallbacksCannotMutateNewProtectedWaitingRequest() async throws {
        for action in ["cancel", "delete"] {
            for callback in ["finished", "error", "progress"] {
                for legacy in [false, true] {
                    let fixture = try fixture()
                    let store = DownloadSourceMetadataStore(directory: fixture.directory)
                    let manager = self.manager(fixture, store: store)
                    manager.networkMonitor = MockNetworkMonitor(isExpensive: true)
                    manager.authHeaderResolver = { _ in "Basic current-secret" }
                    let calls = DownloadReplayProtectedCalls()
                    manager.protectedDownloader = { request in
                        let receipt = try await store.acceptedRequest(guid: fixture.guid)
                        await calls.record(request, receipt: receipt)
                        throw URLError(.notConnectedToInternet)
                    }
                    try await settle(manager)
                    let record = DownloadRecord(queueItem: DownloadRecordFixtures.queueItem(fixture.guid,
                        podcastUrl: fixture.feed, audioUrl: fixture.audioURL), createdAt: Date())
                    let request = DownloadRequest(guid: fixture.guid, audioUrl: fixture.audioURL,
                        authHeaders: ["Authorization": "Basic original-secret"], privacyMode: true,
                        podcastUrl: fixture.feed, record: record)
                    guard case .accepted(let old) = try await manager.acceptDownload(request, cellularAllowed: false) else {
                        XCTFail("expected original acceptance"); continue
                    }
                    if action == "cancel" { manager.cancelDownload(guid: fixture.guid) }
                    else { manager.deleteDownload(guid: fixture.guid) }
                    await manager.waitForSettledOperations()
                    guard case .accepted(let current) = try await manager.acceptDownload(request, cellularAllowed: false) else {
                        XCTFail("expected new acceptance"); continue
                    }
                    let context = legacy ? DownloadTaskSourceContext(guid: fixture.guid, podcastURL: fixture.feed,
                        originalAudioURL: fixture.audioURL) : old.payload.context
                    let label = "\(action), \(callback), legacy=\(legacy)"
                    if callback == "finished" {
                        manager.handleTaskFinished(taskIdentifier: 999, context: context, location: try fixture.stage(),
                            responseStatus: 200, requestURL: old.payload.requestURL)
                    } else if callback == "error" {
                        manager.handleTaskCompleted(taskIdentifier: 999, context: context,
                            requestURL: old.payload.requestURL, error: URLError(.networkConnectionLost))
                    } else {
                        manager.handleTaskProgress(taskIdentifier: 999, context: context, written: 9, expected: 10)
                    }
                    await manager.waitForSettledOperations()
                    XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .waitingForWiFi, label)
                    XCTAssertEqual(manager.activeDownloads[fixture.guid]?.progress, 0, label)
                    let retained = try await store.acceptedRequest(guid: fixture.guid)
                    XCTAssertEqual(retained, current, label)
                    manager.networkMonitor = MockNetworkMonitor(isExpensive: false)
                    manager.resumePendingProtectedDownloads()
                    await manager.waitForSettledOperations()
                    let started = await calls.values
                    XCTAssertEqual(started.count, 1, "\(label): new request remains resumable")
                    XCTAssertEqual(started.first?.receipt?.payload.context, current.payload.context, label)
                }
            }
        }
    }

    func test_staleCallbacksAfterRestartCannotDisplaceAcceptedProtectedRequest() async throws {
        for phase in ["startup", "waiting"] {
            for callback in ["finished", "error", "progress"] {
                for legacy in [false, true] {
                    let fixture = try fixture()
                    let old = try await seed(fixture, protected: true)
                    let current = try await seed(fixture, protected: true)
                    let entered = expectation(description: "restart records snapshot")
                    let reader = DownloadAcceptedStartupReadGate { entered.fulfill() }
                    let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: reader)
                    let manager = self.manager(fixture, store: store)
                    manager.networkMonitor = MockNetworkMonitor(isExpensive: true)
                    manager.authHeaderResolver = { _ in "Basic current-secret" }
                    let calls = DownloadReplayProtectedCalls()
                    manager.protectedDownloader = { request in
                        let receipt = try await store.acceptedRequest(guid: fixture.guid)
                        await calls.record(request, receipt: receipt)
                        throw URLError(.notConnectedToInternet)
                    }
                    let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
                    XCTAssertEqual(reached, .completed)
                    if phase == "waiting" {
                        await reader.release()
                        try await settle(manager)
                        XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .waitingForWiFi)
                    }
                    let context = legacy ? DownloadTaskSourceContext(guid: fixture.guid, podcastURL: fixture.feed,
                        originalAudioURL: fixture.audioURL) : old.payload.context
                    let label = "\(phase), \(callback), legacy=\(legacy)"
                    if callback == "finished" {
                        manager.handleTaskFinished(taskIdentifier: 999, context: context, location: try fixture.stage(),
                            responseStatus: 200, requestURL: old.payload.requestURL)
                    } else if callback == "error" {
                        manager.handleTaskCompleted(taskIdentifier: 999, context: context,
                            requestURL: old.payload.requestURL, error: URLError(.networkConnectionLost))
                    } else {
                        manager.handleTaskProgress(taskIdentifier: 999, context: context, written: 9, expected: 10)
                    }
                    if phase == "startup" { await reader.release() }
                    try await settle(manager)
                    XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .waitingForWiFi, label)
                    XCTAssertEqual(manager.activeDownloads[fixture.guid]?.progress, 0, label)
                    let retained = try await store.acceptedRequest(guid: fixture.guid)
                    XCTAssertEqual(retained, current, label)
                    manager.networkMonitor = MockNetworkMonitor(isExpensive: false)
                    manager.resumePendingProtectedDownloads()
                    await manager.waitForSettledOperations()
                    let started = await calls.values
                    XCTAssertEqual(started.count, 1, "\(label): current request remains resumable")
                    XCTAssertEqual(started.first?.receipt?.payload.context, current.payload.context, label)
                }
            }
        }
    }

    func test_protectedRestartRequiresBothNetworkPermissionAndCredentials_beforeResumingTheSameReceipt() async throws {
        for withheld in ["network", "credentials"] {
            let fixture = try fixture()
            let receipt = try await seed(fixture, protected: true)
            let transport = FakeDownloadTransport()
            let manager = self.manager(fixture, transport: transport)
            manager.networkMonitor = MockNetworkMonitor(isExpensive: withheld == "network")
            manager.authHeaderResolver = { _ in withheld == "network" ? "Basic replay-secret" : nil }
            let calls = DownloadReplayProtectedCalls()
            let store = DownloadSourceMetadataStore(directory: fixture.directory)
            manager.protectedDownloader = { request in
                let authority = try await store.acceptedRequest(guid: fixture.guid)
                await calls.record(request, receipt: authority)
                throw URLError(.notConnectedToInternet)
            }
            try await settle(manager)
            let before = await calls.values
            XCTAssertTrue(before.isEmpty, withheld)
            XCTAssertTrue(transport.started.isEmpty, "protected work never uses unauthenticated background transport")
            XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .waitingForWiFi, withheld)
            XCTAssertEqual(manager.activeDownloads[fixture.guid]?.isProtected, true)
            XCTAssertEqual(manager.record(for: fixture.guid), receipt.payload.download)
            let waiting = try await store.acceptedRequest(guid: fixture.guid)
            XCTAssertEqual(waiting, receipt)

            manager.networkMonitor = MockNetworkMonitor(isExpensive: false)
            manager.authHeaderResolver = { _ in "Basic replay-secret" }
            manager.resumePendingProtectedDownloads()
            await manager.waitForSettledOperations()
            let after = await calls.values
            XCTAssertEqual(after.count, 1, "a later permitted foreground resumes exactly once")
            XCTAssertEqual(after.first?.request.value(forHTTPHeaderField: "Authorization"), "Basic replay-secret")
            XCTAssertEqual(after.first?.request.url, receipt.payload.requestURL)
            XCTAssertEqual(after.first?.receipt?.payload.context, receipt.payload.context,
                "resuming waiting work must not lose its accepted source or transfer UUID")
            XCTAssertEqual(after.first?.receipt?.generation, receipt.generation)
            XCTAssertTrue(transport.started.isEmpty)
        }
    }

    func test_automaticOriginStaysDormantUntilAuthorized_andRechecksAfterTaskEnumeration() async throws {
        for binding in ["unknown", "B", "A", "A-to-B"] {
            let fixture = try fixture()
            let origin = DownloadDiscoveryOrigin(ownerKey: "A", eventID: UUID())
            let receipt = try await seed(fixture, origin: origin)
            let gate = DownloadTestGate()
            let entered = expectation(description: "owner fence enumeration \(binding)")
            let transport = FakeDownloadTransport()
            transport.allTasksGate = gate
            transport.willEnumerate = { entered.fulfill() }
            let manager = self.manager(fixture, transport: transport)
            let authorizedOwner = TestBox(binding == "A-to-B" ? "A" : binding)
            if binding != "unknown" {
                manager.acceptedDownloadOriginIsAuthorized = { $0.ownerKey == authorizedOwner.value }
            }
            let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
            XCTAssertEqual(reached, .completed)
            if binding == "A-to-B" { authorizedOwner.value = "B" }
            transport.willEnumerate = nil
            await gate.open()
            try await settle(manager)
            XCTAssertEqual(transport.started.count, binding == "A" ? 1 : 0, binding)
            let stillOwned = try await DownloadSourceMetadataStore(directory: fixture.directory)
                .acceptedRequest(guid: fixture.guid)
            XCTAssertEqual(stillOwned, receipt, "denial retains dormant work for the captured owner")
            authorizedOwner.value = "A"
            manager.acceptedDownloadOriginIsAuthorized = { $0.ownerKey == authorizedOwner.value }
            await manager.rehydrate()
            await manager.waitForSettledOperations()
            XCTAssertEqual(transport.started.count, 1, "correct binding may recover the original request once")
            XCTAssertEqual(transport.started.first?.context, receipt.payload.context)
        }
    }

    func test_cancelOrDeleteDuringStartupReadCannotRestoreAcceptedWork_andNoRetirementStillReplays() async throws {
        for action in ["none", "cancel", "delete"] {
            let fixture = try fixture()
            let receipt = try await seed(fixture)
            let seedStore = DownloadSourceMetadataStore(directory: fixture.directory)
            try await seedStore.upsertRecords([receipt.payload.download])
            let entered = expectation(description: "startup records snapshot \(action)")
            let reader = DownloadAcceptedStartupReadGate { entered.fulfill() }
            let store = DownloadSourceMetadataStore(directory: fixture.directory, fileAccess: reader)
            let transport = FakeDownloadTransport()
            let manager = self.manager(fixture, store: store, transport: transport)
            let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
            XCTAssertEqual(reached, .completed)
            XCTAssertFalse(manager.isReady)
            if action == "cancel" { manager.cancelDownload(guid: fixture.guid) }
            if action == "delete" { manager.deleteDownload(guid: fixture.guid) }
            await reader.release()
            try await settle(manager)
            XCTAssertEqual(transport.started.count, action == "none" ? 1 : 0, action)
            if action == "none" {
                XCTAssertEqual(transport.started.first?.context, receipt.payload.context)
                continue
            }
            XCTAssertNil(manager.activeDownloads[fixture.guid])
            let expectedRecord = action == "delete" ? receipt.payload.download : nil
            XCTAssertEqual(manager.record(for: fixture.guid), expectedRecord,
                "no-file delete retains history; cancel forgets unfinished metadata")
            let accepted = try await seedStore.acceptedRequest(guid: fixture.guid)
            XCTAssertNil(accepted)
            let nextTransport = FakeDownloadTransport()
            let restarted = self.manager(fixture, transport: nextTransport)
            try await settle(restarted)
            XCTAssertTrue(nextTransport.started.isEmpty)
            XCTAssertNil(restarted.activeDownloads[fixture.guid])
            XCTAssertEqual(restarted.record(for: fixture.guid), expectedRecord)
        }
    }

    func test_coldErrorBeforeEnumerationFinishesWinsOverAcceptedRequestReplay() async throws {
        for reportedSameTask in [false, true] {
            let fixture = try fixture()
            let receipt = try await seed(fixture)
            let gate = DownloadTestGate()
            let entered = expectation(description: "cold error arrives during task enumeration")
            let transport = FakeDownloadTransport()
            if reportedSameTask {
                // The task list is fixed before entering enumeration; terminal failure lands while its return is parked.
                transport.tasks = [DownloadTransportTask(taskIdentifier: 77, context: receipt.payload.context,
                    session: .anyNetwork, bytesReceived: 2, bytesExpected: 10)]
            }
            transport.allTasksGate = gate
            transport.willEnumerate = { entered.fulfill() }
            let manager = self.manager(fixture, transport: transport)
            let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
            XCTAssertEqual(reached, .completed)
            transport.willEnumerate = nil
            let partial = Data("cold-transfer-partial-bytes".utf8)
            let failure = NSError(domain: NSURLErrorDomain, code: URLError.cannotConnectToHost.rawValue,
                userInfo: [NSURLSessionDownloadTaskResumeData: partial])
            manager.handleTaskCompleted(taskIdentifier: 77, context: receipt.payload.context,
                requestURL: receipt.payload.requestURL, error: failure)
            // This observes the callback's actual terminal entry, not an assumed number of executor turns.
            let deadline = Date().addingTimeInterval(2)
            while manager.activeDownloads[fixture.guid]?.status != .failed && Date() < deadline {
                await Task.yield()
            }
            XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .failed,
                "precondition: the exact cold transfer callback was processed")
            await gate.open()
            try await settle(manager)
            XCTAssertTrue(transport.started.isEmpty, "startup must not restart a request whose cold error already settled")
            XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .failed)
            XCTAssertEqual(transport.cancelled, reportedSameTask ? [77] : [],
                "a captured terminal task is cancelled instead of being registered as live")
            if reportedSameTask {
                manager.handleTaskProgress(taskIdentifier: 77, context: receipt.payload.context, written: 75, expected: 100)
                XCTAssertEqual(manager.activeDownloads[fixture.guid]?.progress, 0,
                    "late progress from the rejected terminal task cannot mutate the failed row")
            }
            XCTAssertTrue(manager.hasResumeData(for: fixture.guid),
                "cold accepted failures must preserve the same partial bytes as ordinary failures")
            XCTAssertNotNil(manager.record(for: fixture.guid)?.failure,
                "cold failure must preserve original request metadata and its terminal state")
            let remaining = try await DownloadSourceMetadataStore(directory: fixture.directory)
                .acceptedRequest(guid: fixture.guid)
            XCTAssertNil(remaining)
            XCTAssertEqual(try CompletedDownloadRecovery(directory: fixture.directory).generation(
                guid: fixture.guid, id: try XCTUnwrap(receipt.payload.context.transferID)), receipt.generation)
            let after = FakeDownloadTransport()
            let restarted = self.manager(fixture, transport: after)
            try await settle(restarted)
            XCTAssertTrue(after.started.isEmpty)
            XCTAssertEqual(restarted.activeDownloads[fixture.guid]?.status, .failed)
            XCTAssertTrue(restarted.hasResumeData(for: fixture.guid))
            restarted.retry(guid: fixture.guid)
            await restarted.waitForSettledOperations()
            XCTAssertEqual(after.resumed.map(\.data), [partial], "explicit Retry resumes the preserved bytes")
            XCTAssertTrue(after.started.isEmpty, "Retry must not discard valid partial data and restart from zero")
        }
    }

    func test_terminalMetadataSurvivesRecordMirrorLoss_forPauseFailureAndCompletion() async throws {
        for terminal in ["pause", "failure", "completion"] {
            let fixture = try fixture()
            let transport = FakeDownloadTransport()
            let first = self.manager(fixture, transport: transport)
            try await settle(first)
            let request = DownloadRequest(queueItem: DownloadRecordFixtures.queueItem(fixture.guid,
                title: "Durable terminal title", podcastUrl: fixture.feed, audioUrl: fixture.audioURL))
            let outcome = try await first.acceptDownload(request)
            guard case .accepted = outcome else { XCTFail("precondition: a persisted accepted request"); continue }
            await first.waitForSettledOperations()
            let started = try transport.lastStart(of: fixture.guid)
            if terminal == "pause" { await first.pause(guid: fixture.guid) }
            else if terminal == "failure" {
                first.handleTaskCompleted(taskIdentifier: started.taskIdentifier, context: started.context,
                    requestURL: started.url, error: URLError(.cannotConnectToHost))
            } else {
                first.handleTaskFinished(taskIdentifier: started.taskIdentifier, context: started.context,
                    location: try fixture.stage(), responseStatus: 200, requestURL: started.url)
            }
            await first.waitForSettledOperations()
            await first.waitForRecordWrites()
            let expected = try XCTUnwrap(first.record(for: fixture.guid))
            XCTAssertEqual(expected.isPaused, terminal == "pause")
            XCTAssertEqual(expected.failure != nil, terminal == "failure")
            // Model a process loss after authority commits but before its derived record mirror reaches disk.
            // No authoritative owner file or completed audio is removed or rewritten.
            let mirror = fixture.directory.appendingPathComponent("_download_records.json")
            try FileManager.default.removeItem(at: mirror)
            let nextTransport = FakeDownloadTransport()
            let restarted = self.manager(fixture, transport: nextTransport)
            try await settle(restarted)
            XCTAssertEqual(restarted.record(for: fixture.guid), expected,
                "\(terminal): the owner decision must include durable metadata, not rely on swallowed mirror writes")
            XCTAssertTrue(nextTransport.started.isEmpty)
            if terminal == "pause" { XCTAssertEqual(restarted.activeDownloads[fixture.guid]?.status, .paused) }
            if terminal == "failure" { XCTAssertEqual(restarted.activeDownloads[fixture.guid]?.status, .failed) }
            if terminal == "completion" {
                let local = try XCTUnwrap(restarted.localUrl(for: fixture.guid))
                XCTAssertEqual(try Data(contentsOf: local), fixture.newBytes)
            }
        }
    }

    func test_pauseTerminalFailureAndCompletionRetireReplayWithoutRevokingCompletedTransferAuthority() async throws {
        for terminal in ["pause", "failure", "completion"] {
            let fixture = try fixture()
            let transport = FakeDownloadTransport()
            let manager = self.manager(fixture, transport: transport)
            try await settle(manager)
            let request = DownloadRequest(queueItem: DownloadRecordFixtures.queueItem(fixture.guid,
                title: "Terminal context", podcastUrl: fixture.feed, audioUrl: fixture.audioURL))
            let outcome = try await manager.acceptDownload(request)
            guard case .accepted(let receipt) = outcome else { XCTFail("precondition: accepted live request"); continue }
            await manager.waitForSettledOperations()
            let started = try transport.lastStart(of: fixture.guid)
            if terminal == "pause" {
                XCTAssertTrue(manager.canPause(guid: fixture.guid))
                await manager.pause(guid: fixture.guid)
                XCTAssertEqual(manager.activeDownloads[fixture.guid]?.status, .paused)
            } else if terminal == "failure" {
                manager.handleTaskCompleted(taskIdentifier: started.taskIdentifier, context: started.context,
                    requestURL: started.url, error: URLError(.cannotConnectToHost))
            } else {
                manager.handleTaskFinished(taskIdentifier: started.taskIdentifier, context: started.context,
                    location: try fixture.stage(), responseStatus: 200, requestURL: started.url)
            }
            await manager.waitForSettledOperations()
            await manager.waitForRecordWrites()
            let replay = try await DownloadSourceMetadataStore(directory: fixture.directory)
                .acceptedRequest(guid: fixture.guid)
            XCTAssertNil(replay, "\(terminal) cannot leave a replayable request behind")
            XCTAssertEqual(try CompletedDownloadRecovery(directory: fixture.directory).generation(
                guid: fixture.guid, id: try XCTUnwrap(receipt.payload.context.transferID)), receipt.generation,
                "settling request replay must not invalidate completed-byte ownership")
            let nextTransport = FakeDownloadTransport()
            if terminal != "completion" {
                // A crash can occur after durable settlement but before transport cancellation is observed.
                nextTransport.tasks = [DownloadTransportTask(taskIdentifier: started.taskIdentifier,
                    context: started.context, session: started.session, bytesReceived: 2, bytesExpected: 10)]
            }
            let restarted = self.manager(fixture, transport: nextTransport)
            try await settle(restarted)
            XCTAssertTrue(nextTransport.started.isEmpty, "\(terminal) must not start an automatic restart loop")
            if terminal == "pause" { XCTAssertEqual(restarted.activeDownloads[fixture.guid]?.status, .paused) }
            if terminal == "failure" { XCTAssertEqual(restarted.activeDownloads[fixture.guid]?.status, .failed) }
            if terminal != "completion" {
                XCTAssertEqual(nextTransport.cancelled, [started.taskIdentifier],
                    "a settled same-token task cannot override durable pause/failure")
                restarted.handleTaskProgress(taskIdentifier: started.taskIdentifier, context: started.context,
                    written: 75, expected: 100)
                XCTAssertEqual(restarted.activeDownloads[fixture.guid]?.progress, 0)
                XCTAssertEqual(try CompletedDownloadRecovery(directory: fixture.directory).generation(
                    guid: fixture.guid, id: try XCTUnwrap(receipt.payload.context.transferID)), receipt.generation,
                    "reject transport registration without revoking completed-byte authority")
            }
            if terminal == "completion" {
                let local = try XCTUnwrap(restarted.localUrl(for: fixture.guid))
                XCTAssertEqual(try Data(contentsOf: local), fixture.newBytes)
                XCTAssertNil(restarted.activeDownloads[fixture.guid])
            }
        }
    }
}

private actor DownloadReplayProtectedCalls {
    struct Call: Sendable {
        let request: URLRequest
        let receipt: DownloadRequestReceipt?
    }
    private(set) var values: [Call] = []
    func record(_ request: URLRequest, receipt: DownloadRequestReceipt?) {
        values.append(Call(request: request, receipt: receipt))
    }
}

private actor DownloadAcceptedStartupReadGate: TranscriptFileAccess {
    private let backing = SystemTranscriptFileAccess()
    private let gate = DownloadTestGate()
    private let onRead: @Sendable () -> Void
    private var held = false
    init(onRead: @escaping @Sendable () -> Void) { self.onRead = onRead }
    func read(_ url: URL) async throws -> Data? {
        let snapshot = try await backing.read(url)
        if url.lastPathComponent == "_download_records.json", !held {
            held = true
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

// Concurrency-safety: every mutable field is guarded by `lock`; `phase` is immutable.
private final class DownloadTerminalOwnerFault: @unchecked Sendable {
    private let lock = NSLock()
    private let phase: CompletedDownloadRecovery.Phase
    private var enabled = false
    private var count = 0
    init(phase: CompletedDownloadRecovery.Phase) { self.phase = phase }
    var attempts: Int { lock.withLock { count } }
    func enable() { lock.withLock { enabled = true } }
    func disable() { lock.withLock { enabled = false } }
    func visit(_ phase: CompletedDownloadRecovery.Phase) throws {
        let refuse = lock.withLock {
            guard enabled, phase == self.phase else { return false }
            count += 1
            return true
        }
        if refuse { throw CocoaError(.fileWriteNoPermission) }
    }
}

private actor DownloadTerminalPolicyRaceGate {
    private let gate = DownloadTestGate()
    private let onFirstSettlement: @Sendable () -> Void
    private var settlementCount = 0
    private(set) var transferCount = 0
    private(set) var capturedReceipt: DownloadRequestReceipt?
    init(onFirstSettlement: @escaping @Sendable () -> Void) { self.onFirstSettlement = onFirstSettlement }
    func beforeSettlement(_ receipt: DownloadRequestReceipt) async {
        settlementCount += 1
        guard settlementCount == 1 else { return }
        capturedReceipt = receipt
        onFirstSettlement()
        await gate.wait()
    }
    func nextTransfer() -> Int { transferCount += 1; return transferCount }
    func release() async { await gate.open() }
}
