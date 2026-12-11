import XCTest
import AVFoundation
@testable import YourPods

@MainActor
final class AudioManagerLocalAudioResolutionPolicyTests: XCTestCase {
    func test_verifiedAttachedFileNeverBypassesRevalidationAtActualEngineLoad() async throws {
        let suite = "TranscriptLocalResolution.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
        try Data([0]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let audio = AudioManager(urlResolver: GatedURLResolver(), sessionActivator: TranscriptNoopSession(), queueDefaults: defaults)
        try await audio.awaitQueueRestoration()
        defer { audio.stop() }
        audio.networkMonitor = MockNetworkMonitor(isConnected: false)
        audio.feedCredentialPresenceResolver = { _ in .unknown }
        audio.authHeaderResolver = { _ in nil }
        var observed: [QueueItem] = []
        audio.rehydrateLocalFileUrls { item in observed.append(item); return nil }
        var item = transcriptItem()
        item.privacyMode = false
        item.skipIntroSeconds = 0
        item.positionSeconds = 0 // no real seek wait is needed to prove source selection
        item.localAudioResolutionPolicy = .verifiedSource
        item.localFileUrl = file // real existing but now unverified path, e.g. replacement
        var loaded: URL?
        audio.assetFactory = { url, _ in loaded = url; return AVURLAsset(url: url) }
        await audio.playEpisode(item, autoPlay: false)
        XCTAssertEqual(observed.map(\.id), [item.id])
        XCTAssertEqual(observed.first?.localAudioResolutionPolicy, .verifiedSource)
        XCTAssertEqual(loaded, URL(string: item.audioUrl), "The actual engine must stream, not use attached stale bytes")
        XCTAssertEqual(audio.testablePlayerItemUrl, URL(string: item.audioUrl))
        XCTAssertNil(audio.currentItem?.localFileUrl, "A failed proof must clear stale attached path")
    }

    func test_legacyExplicitFileKeepsItsExistingFastPath() async throws {
        let suite = "TranscriptLegacyResolution.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
        try Data([0]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let audio = AudioManager(urlResolver: GatedURLResolver(), sessionActivator: TranscriptNoopSession(), queueDefaults: defaults)
        try await audio.awaitQueueRestoration()
        defer { audio.stop() }
        audio.feedCredentialPresenceResolver = { _ in .unknown }
        var calls = 0
        audio.rehydrateLocalFileUrls { _ in calls += 1; return nil }
        var item = transcriptItem()
        item.positionSeconds = 0
        item.skipIntroSeconds = 0
        item.localFileUrl = file
        await audio.playEpisode(item, autoPlay: false)
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(audio.testablePlayerItemUrl, file)
    }

    func test_rehydrationClearsStaleVerifiedPathsAndKeepsLocalPolicyAcrossColdRestore() async throws {
        let suite = "TranscriptRestoreResolution.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("QueueResolution-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let audio = AudioManager(sessionActivator: TranscriptNoopSession(), queueDefaults: defaults,
                                 queueSnapshotStore: QueueSnapshotStore(fileURL: file))
        try await audio.awaitQueueRestoration()
        defer { audio.stop() }
        var item = transcriptItem()
        item.localAudioResolutionPolicy = .verifiedSource
        item.localFileUrl = URL(fileURLWithPath: "/fixture/stale.mp3")
        // A different episode in Up Next: restore drops a queue entry that is also the current item.
        var upcoming = transcriptItem(id: "upcoming")
        upcoming.localAudioResolutionPolicy = .verifiedSource
        upcoming.localFileUrl = URL(fileURLWithPath: "/fixture/stale-upcoming.mp3")
        audio.currentItem = item
        audio.replaceQueue([upcoming])
        audio.rehydrateLocalFileUrls { candidate in
            XCTAssertEqual(candidate.localAudioResolutionPolicy, .verifiedSource)
            return nil
        }
        XCTAssertNil(audio.currentItem?.localFileUrl)
        XCTAssertNil(audio.queue.first?.localFileUrl)
        _ = try await audio.flushQueuePersistence()
        let restored = AudioManager(sessionActivator: TranscriptNoopSession(), queueDefaults: defaults,
                                    queueSnapshotStore: QueueSnapshotStore(fileURL: file))
        defer { restored.stop() }
        try await restored.restoreQueue()
        XCTAssertEqual(restored.currentItem?.localAudioResolutionPolicy, .verifiedSource)
        XCTAssertEqual(restored.queue.first?.localAudioResolutionPolicy, .verifiedSource)
    }
    func test_checkedSnapshotMatchesFeedGUIDOriginalURLAndCurrentFingerprint() async {
        let path = URL(fileURLWithPath: "/fixture/checked.mp3")
        let expected = DownloadSourceIdentity(podcastURL: "https://one.example/feed",
            originalAudioURL: "https://one.example/original.mp3", fileSizeBytes: 20, fileModificationTimeMilliseconds: 30)
        let proof = TranscriptProofSource(identity: expected)
        let snapshot = VerifiedLocalAudioSnapshot(sourceRevision: { 1 }, verify: { guid, url in
            XCTAssertEqual(guid, "shared")
            XCTAssertEqual(url, path)
            return await proof.verify()
        })
        await snapshot.refresh(files: ["shared": path])
        for (candidate, permitted) in [
            (transcriptItem(), true), (transcriptItem(id: "different"), false),
            (transcriptItem(feed: "https://other.example/feed"), false),
            (transcriptItem(audio: "https://one.example/replaced.mp3"), false)
        ] {
            var item = candidate
            item.localAudioResolutionPolicy = .verifiedSource
            XCTAssertEqual(snapshot.resolve(item), permitted ? path : nil)
        }
        // A changed fingerprint is represented by the metadata owner's failed proof.
        await proof.setIdentity(nil)
        await snapshot.refresh(files: ["shared": path])
        var item = transcriptItem()
        item.localAudioResolutionPolicy = .verifiedSource
        XCTAssertNil(snapshot.resolve(item))
    }

    func test_invalidationDuringSuspendedVerificationCannotRepublishOldPath() async {
        for mutationSettled in [false, true] {
            let path = URL(fileURLWithPath: "/fixture/checked.mp3")
            let proof = TranscriptProofSource(identity: .init(podcastURL: "https://one.example/feed",
                originalAudioURL: "https://one.example/original.mp3", fileSizeBytes: 20, fileModificationTimeMilliseconds: 30))
            var revision: UInt64 = 4
            let snapshot = VerifiedLocalAudioSnapshot(sourceRevision: { revision }, verify: { _, _ in await proof.verify() })
            var item = transcriptItem()
            item.localAudioResolutionPolicy = .verifiedSource
            await snapshot.refresh(files: ["shared": path])
            XCTAssertEqual(snapshot.resolve(item), path)
            await proof.holdNextVerification()
            var finished = false
            let refresh = Task { await snapshot.refresh(files: ["shared": path]); finished = true }
            _ = await transcriptPoll("source verification suspended") { await proof.arrived || finished }
            let arrived = await proof.arrived
            XCTAssertTrue(arrived, "Refresh must reach its injected source verifier")
            snapshot.invalidate() // existing owner announces mutation BEFORE touching its bytes
            XCTAssertNil(snapshot.resolve(item))
            if mutationSettled { revision += 1 }
            await proof.release()
            await refresh.value
            XCTAssertNil(snapshot.resolve(item), "A late proof from before mutation cannot restore authorization")
        }
    }

    func test_actualRecoveryRefreshesAttachedVerifiedPathBeforeSelectingAsset() async throws {
        let suite = "TranscriptRecovery.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
        try Data([0]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let audio = AudioManager(urlResolver: GatedURLResolver(), sessionActivator: TranscriptNoopSession(), queueDefaults: defaults)
        defer { audio.stop() }
        audio.feedCredentialPresenceResolver = { _ in .unknown }
        audio.authHeaderResolver = { _ in nil }
        audio.recoveryBackoff = { _ in }
        var permitLocal = true
        var resolvedPolicies: [LocalAudioResolutionPolicy] = []
        audio.rehydrateLocalFileUrls { item in
            resolvedPolicies.append(item.localAudioResolutionPolicy)
            return permitLocal ? file : nil
        }
        var item = transcriptItem()
        item.localAudioResolutionPolicy = .verifiedSource
        item.positionSeconds = 0
        item.skipIntroSeconds = 0
        item.localFileUrl = file
        audio.currentItem = item
        audio.currentPosition = 0
        audio.setWantsPlaybackForTest(false)
        let gate = TranscriptTestGate()
        audio.refreshLocalAudioSources = { await gate.hold() }
        audio.testableAttemptStreamRecovery()
        _ = await transcriptPoll("recovery proof refresh") { gate.arrived }
        let pending = audio.pendingRecoveryTaskForTest
        XCTAssertNotNil(pending)
        permitLocal = false // invalidated before replacement; attached URL remains on item
        gate.open()
        await pending?.value
        XCTAssertTrue(resolvedPolicies.contains(.verifiedSource))
        XCTAssertEqual(audio.testablePlayerItemUrl, URL(string: item.audioUrl))
        XCTAssertNil(audio.currentItem?.localFileUrl)
    }

    func test_pauseDuringRecoveryRefreshCannotLoadOrRestartOldEpisode() async throws {
        let suite = "TranscriptRecoveryPause.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(urlResolver: GatedURLResolver(), sessionActivator: TranscriptNoopSession(), queueDefaults: defaults)
        defer { audio.stop() }
        audio.feedCredentialPresenceResolver = { _ in .unknown }
        audio.recoveryBackoff = { _ in }
        var item = transcriptItem()
        item.positionSeconds = 0
        item.skipIntroSeconds = 0
        item.localAudioResolutionPolicy = .verifiedSource
        audio.currentItem = item
        audio.setWantsPlaybackForTest(true)
        audio.rehydrateLocalFileUrls { _ in nil }
        let gate = TranscriptTestGate()
        audio.refreshLocalAudioSources = { await gate.hold() }
        var assets = 0
        audio.assetFactory = { url, _ in assets += 1; return AVURLAsset(url: url) }
        audio.testableAttemptStreamRecovery()
        _ = await transcriptPoll("owned recovery refresh") { gate.arrived }
        let pending = audio.pendingRecoveryTaskForTest
        audio.pause()
        gate.open()
        await pending?.value
        XCTAssertEqual(assets, 0)
        XCTAssertFalse(audio.isPlaying)
        XCTAssertNil(audio.testablePlayerItemUrl)
    }

    func test_coldRestoreFirstActualPlayRetainsVerifiedPolicyAndStreamsAfterMismatch() async throws {
        let suite = "TranscriptColdFirstPlay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var item = transcriptItem()
        item.positionSeconds = 0
        item.skipIntroSeconds = 0
        item.localAudioResolutionPolicy = .verifiedSource
        defaults.set(try JSONEncoder().encode(item), forKey: "savedCurrentItem")
        defaults.set(0, forKey: "savedCurrentPosition")
        let audio = AudioManager(urlResolver: GatedURLResolver(), sessionActivator: TranscriptNoopSession(), queueDefaults: defaults)
        defer { audio.stop() }
        audio.feedCredentialPresenceResolver = { _ in .unknown }
        audio.authHeaderResolver = { _ in nil }
        audio.networkMonitor = MockNetworkMonitor(isConnected: false)
        try await audio.restoreQueue()
        var policies: [LocalAudioResolutionPolicy] = []
        audio.rehydrateLocalFileUrls { item in policies.append(item.localAudioResolutionPolicy); return nil }
        audio.refreshLocalAudioSources = {}
        await audio.resumePlayback()
        XCTAssertFalse(policies.isEmpty)
        XCTAssertTrue(policies.allSatisfy { $0 == .verifiedSource })
        XCTAssertEqual(audio.currentItem?.localAudioResolutionPolicy, .verifiedSource)
        XCTAssertEqual(audio.testablePlayerItemUrl, URL(string: item.audioUrl))
    }
    /// hotpath-9. `DownloadManager.onSourceMutationWillBegin` fires for every download start, cancel,
    /// delete and commit of ANY episode, and the hook cleared the playing item's path every time.
    /// Nothing re-attaches it, and the Mac's checked input source requires a non-nil path equal to the
    /// snapshot's proof, so one background auto-download silently ended Mac-generated live captions for
    /// the rest of the episode. Only a mutation that concerns an item can change its bytes: with the
    /// mutated GUID known, only that item is withdrawn; with the scope unknown (nil) only verified-source
    /// paths are, because a legacy item's path is never authority (the live proof equality guards the
    /// captions) and withdrawing it is what broke them.
    func test_downloadMutation_withdrawsOnlyThePathsItCanChange() async throws {
        enum Where { case current, queued }
        struct Row { let label: String; let policy: LocalAudioResolutionPolicy; let at: Where; let guid: String?; let withdrawn: Bool }
        let rows = [
            Row(label: "legacy current, another episode", policy: .legacyGUID, at: .current, guid: "other", withdrawn: false),
            Row(label: "legacy current, scope unknown", policy: .legacyGUID, at: .current, guid: nil, withdrawn: false),
            Row(label: "legacy current, its own episode", policy: .legacyGUID, at: .current, guid: "shared", withdrawn: true),
            Row(label: "verified current, another episode", policy: .verifiedSource, at: .current, guid: "other", withdrawn: false),
            Row(label: "verified current, scope unknown", policy: .verifiedSource, at: .current, guid: nil, withdrawn: true),
            Row(label: "verified current, its own episode", policy: .verifiedSource, at: .current, guid: "shared", withdrawn: true),
            Row(label: "verified queued, another episode", policy: .verifiedSource, at: .queued, guid: "other", withdrawn: false),
            Row(label: "verified queued, scope unknown", policy: .verifiedSource, at: .queued, guid: nil, withdrawn: true),
            Row(label: "verified queued, its own episode", policy: .verifiedSource, at: .queued, guid: "shared", withdrawn: true),
            Row(label: "legacy queued, scope unknown", policy: .legacyGUID, at: .queued, guid: nil, withdrawn: false),
            Row(label: "legacy queued, its own episode", policy: .legacyGUID, at: .queued, guid: "shared", withdrawn: false),
        ]
        let path = URL(fileURLWithPath: "/fixture/audio.mp3")
        for row in rows {
            let suite = "TranscriptWithdraw.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let audio = AudioManager(sessionActivator: TranscriptNoopSession(), queueDefaults: defaults)
            try await audio.awaitQueueRestoration()
            defer { audio.stop() }
            var item = transcriptItem()
            item.localAudioResolutionPolicy = row.policy
            item.localFileUrl = path
            switch row.at {
            case .current: audio.currentItem = item
            case .queued: audio.replaceQueue([item])
            }

            audio.invalidateLocalAudioAuthorization(forGuid: row.guid)

            let held = row.at == .current ? audio.currentItem : audio.queue.first
            XCTAssertEqual(held?.localFileUrl, row.withdrawn ? nil : path, row.label)
        }
    }

    /// extra-4 (the gap4-6 pattern). Withdrawing k verified-source paths one element at a time was k
    /// queue writes (persist, Watch and CarPlay refresh, Pro push). It is one silent write, and none when
    /// nothing carries a path.
    func test_invalidateLocalAudioAuthorization_withdrawsQueuedPathsInOneWrite_withNoProPush() async throws {
        let suite = "TranscriptWithdrawOneWrite.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(sessionActivator: TranscriptNoopSession(), queueDefaults: defaults)
        try await audio.awaitQueueRestoration()
        defer { audio.stop() }
        func queued(_ id: String, _ policy: LocalAudioResolutionPolicy) -> QueueItem {
            var item = transcriptItem(id: id)
            item.localAudioResolutionPolicy = policy
            item.localFileUrl = URL(fileURLWithPath: "/fixture/\(id).mp3")
            return item
        }
        audio.replaceQueue([queued("a", .verifiedSource), queued("b", .verifiedSource), queued("c", .legacyGUID), queued("d", .verifiedSource)])
        var queueChanges = 0
        var membershipChanges = 0
        audio.onQueueChanged = { queueChanges += 1 }
        audio.onQueueMembershipChanged = { membershipChanges += 1 }

        audio.invalidateLocalAudioAuthorization()

        XCTAssertEqual(audio.queue.map(\.localFileUrl?.lastPathComponent), [nil, nil, "c.mp3", nil])
        XCTAssertEqual(queueChanges, 1, "one persist and one Watch/CarPlay refresh for the whole withdrawal")
        XCTAssertEqual(membershipChanges, 0, "a local path is not a membership change: no Pro queue push")

        queueChanges = 0
        audio.invalidateLocalAudioAuthorization()
        XCTAssertEqual(queueChanges, 0, "nothing left to withdraw is no write at all")
    }

    func test_downloadReplacementAndDeletionInvalidateProofBeforeSourceMutation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let seed = DownloadSourceMetadataStore(directory: directory)
        let original = directory.appendingPathComponent("shared.mp3")
        let staged = directory.appendingPathComponent(".seed")
        try Data(repeating: 1, count: 9_000).write(to: staged)
        let context = DownloadTaskSourceContext(guid: "shared", podcastURL: "https://one.example/feed",
                                              originalAudioURL: "https://one.example/original.mp3")
        _ = try await seed.commitStagedDownload(context: context, stagedURL: staged, destination: original)
        let mutation = TranscriptTestGate()
        let sources = DownloadSourceMetadataStore(directory: directory, mutationHook: { phase in
            if phase == .validated { await mutation.hold() }
        })
        let downloads = DownloadManager(downloadsDirectory: directory, sourceMetadataStore: sources)
        try await downloads.waitUntilReady()
        let checked = VerifiedLocalAudioSnapshot(sourceRevision: { downloads.settledSourceRevision },
            verify: { guid, url in try? await sources.verifiedIdentity(guid: guid, fileURL: url) })
        downloads.onSourceMutationWillBegin = { _ in checked.invalidate() }
        await checked.refresh(files: downloads.downloadedFiles)
        var item = transcriptItem()
        item.localAudioResolutionPolicy = .verifiedSource
        XCTAssertEqual(checked.resolve(item), original)
        downloads.protectedDownloader = { request in
            let temporary = directory.appendingPathComponent(".replacement")
            try Data(repeating: 2, count: 10_000).write(to: temporary)
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url),
                statusCode: 200, httpVersion: nil, headerFields: nil))
            return (temporary, response)
        }
        downloads.redownloadEpisode(guid: item.id, audioUrl: item.audioUrl,
            authHeaders: ["Authorization": "fixture"], podcastUrl: item.podcastUrl)
        _ = await transcriptPoll("replacement before byte mutation") { mutation.arrived }
        XCTAssertNil(checked.resolve(item), "Pre-mutation notification must invalidate checked authorization")
        XCTAssertEqual(try Data(contentsOf: original).first, 1)
        mutation.open()
        await downloads.waitForSettledOperations()
        XCTAssertNil(checked.resolve(item), "Settlement alone cannot authorize without new verification")
        await checked.refresh(files: downloads.downloadedFiles)
        let replacement = try XCTUnwrap(downloads.localUrl(for: item.id))
        XCTAssertEqual(checked.resolve(item), replacement)
        downloads.deleteDownload(guid: item.id)
        XCTAssertNil(checked.resolve(item), "Deletion invalidates immediately, before its asynchronous write")
        await downloads.waitForSettledOperations()
        XCTAssertNil(downloads.localUrl(for: item.id))
        XCTAssertNil(checked.resolve(item))
    }

}

private actor TranscriptProofSource {
    private var identity: DownloadSourceIdentity?
    private var hold = false
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var arrived = false
    init(identity: DownloadSourceIdentity?) { self.identity = identity }
    func setIdentity(_ value: DownloadSourceIdentity?) { identity = value }
    func holdNextVerification() { hold = true; arrived = false }
    func verify() async -> DownloadSourceIdentity? {
        let captured = identity
        if hold {
            hold = false
            arrived = true
            await withCheckedContinuation { waiter = $0 }
        }
        return captured
    }
    func release() { waiter?.resume(); waiter = nil }
}
