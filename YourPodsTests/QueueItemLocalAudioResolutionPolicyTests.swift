import XCTest
@testable import YourPods

final class QueueItemLocalAudioResolutionPolicyTests: XCTestCase {
    func test_oldLiteralQueueJSONDefaultsToLegacyGUID() throws {
        let bytes = Data(#"{"id":"shared","title":"Episode","podcastTitle":"Show","audioUrl":"https://one.example/original.mp3","podcastUrl":"https://one.example/feed"}"#.utf8)
        let item = try JSONDecoder().decode(QueueItem.self, from: bytes)
        XCTAssertEqual(item.localAudioResolutionPolicy, .legacyGUID)
    }

    func test_localQueuePersistsPolicyButNeverPathsOrCredentials() throws {
        for policy in [LocalAudioResolutionPolicy.legacyGUID, .verifiedSource] {
            var item = transcriptItem()
            item.localAudioResolutionPolicy = policy
            item.localFileUrl = URL(fileURLWithPath: "/fixture/audio.mp3")
            item.authHeaders = ["Authorization": "fixture-only"]
            let bytes = try JSONEncoder().encode(item)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(object["localAudioResolutionPolicy"] as? String, policy.rawValue)
            XCTAssertNil(object["localFileUrl"])
            XCTAssertNil(object["authHeaders"])
            let restored = try JSONDecoder().decode(QueueItem.self, from: bytes)
            XCTAssertEqual(restored.localAudioResolutionPolicy, policy)
            XCTAssertNil(restored.localFileUrl)
            XCTAssertNil(restored.authHeaders)
        }
    }

    /// `knownDownloaded` is the one download fact that IS persisted (a hint for the cold-start wait),
    /// defaults to false for a queue written before it existed, and is set by attaching a path.
    func test_knownDownloadedPersistsAsAHint_defaultsToFalse_andIsSetByAttachingAPath() throws {
        var item = transcriptItem()
        XCTAssertFalse(item.knownDownloaded)
        item.localFileUrl = URL(fileURLWithPath: "/fixture/audio.mp3")
        XCTAssertTrue(item.knownDownloaded, "a path was attached: the file existed")
        item.localFileUrl = nil
        XCTAssertTrue(item.knownDownloaded, "withdrawing a path (authorization) does not say the file is gone")

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: try JSONEncoder().encode(item)) as? [String: Any])
        XCTAssertEqual(object["knownDownloaded"] as? Bool, true)
        XCTAssertNil(object["localFileUrl"], "the path itself is still never persisted")
        XCTAssertEqual(try JSONDecoder().decode(QueueItem.self, from: try JSONEncoder().encode(item)).knownDownloaded, true)

        let old = Data(#"{"id":"shared","title":"Episode","podcastTitle":"Show","audioUrl":"https://one.example/original.mp3","podcastUrl":"https://one.example/feed"}"#.utf8)
        XCTAssertFalse(try JSONDecoder().decode(QueueItem.self, from: old).knownDownloaded)
    }

    @MainActor
    func test_watchActualAdapterEmitsIdenticalWirePayloadForBothPolicies() throws {
        var item = transcriptItem()
        item.knownDownloaded = true   // the persisted cold-start hint is local too: never on the Watch wire
        let legacy = WatchService.queueItemPayload(item, autoDownload: true)
        item.localAudioResolutionPolicy = .verifiedSource
        let verified = WatchService.queueItemPayload(item, autoDownload: true)
        XCTAssertNil(verified["localAudioResolutionPolicy"])
        XCTAssertNil(verified["local_audio_resolution_policy"])
        for payload in [legacy, verified] {
            XCTAssertNil(payload["knownDownloaded"])
            XCTAssertNil(payload["known_downloaded"])
        }
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: verified, options: .sortedKeys),
                       try JSONSerialization.data(withJSONObject: legacy, options: .sortedKeys))
        XCTAssertEqual(WatchWireFormat.decodeQueueItem(verified)?.id, item.id)
    }
    @MainActor
    func test_actualProQueuePushOmitsLocalPolicyAndPreservesExistingBody() async throws {
        var bodies: [Data] = []
        for policy in [LocalAudioResolutionPolicy.legacyGUID, .verifiedSource] {
            try await withCanonicalPlaybackFixture(played: false) { f in
                let host = UUID().uuidString.lowercased() + ".example.invalid"
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [TranscriptWireProtocol.self]
                let session = URLSession(configuration: config)
                defer { session.invalidateAndCancel() }
                let client = YourPodsProClient(baseUrl: "https://" + host,
                    authProvider: TranscriptFixtureAuth(), session: session)
                await f.connect(client)
                UserDefaults.standard.set(1, forKey: "proQueueVersion")
                UserDefaults.standard.set(true, forKey: "hasCompletedInitialQueuePull")
                var item = transcriptItem()
                item.localAudioResolutionPolicy = policy
                item.knownDownloaded = true   // local persistence only: it must not reach the Pro queue body
                f.audio.replaceQueue([item])
                await f.player.pushQueueToProServer()
                let captured = TranscriptWireProtocol.records.take(host: host, path: "/api/yourpods/queue/sync")
                XCTAssertEqual(captured.count, 1, "Must capture the real client method's request")
                let data = try XCTUnwrap(captured.first)
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let items = try XCTUnwrap(body["items"] as? [[String: Any]])
                XCTAssertEqual(items.count, 1)
                let row = try XCTUnwrap(items.first)
                XCTAssertEqual(row["episode_guid"] as? String, item.id)
                XCTAssertEqual(row["podcast_url"] as? String, item.podcastUrl)
                XCTAssertEqual(row["episode_url"] as? String, item.audioUrl)
                XCTAssertNil(row["localAudioResolutionPolicy"])
                XCTAssertNil(row["local_audio_resolution_policy"])
                XCTAssertNil(row["local_file_url"])
                XCTAssertNil(row["knownDownloaded"])
                XCTAssertNil(row["known_downloaded"])
                bodies.append(try JSONSerialization.data(withJSONObject: body, options: .sortedKeys))
            }
        }
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(bodies.first, bodies.last, "Local safety policy has no wire representation")
    }

    @MainActor
    func test_realQueuePullKeepsVerifiedPolicyOnlyForExactSourceLocalTwin() async throws {
        for (feed, audio, expected) in [
            ("https://one.example/feed", "https://one.example/source.mp3", LocalAudioResolutionPolicy.verifiedSource),
            ("https://other.example/feed", "https://one.example/source.mp3", .legacyGUID),
            ("https://one.example/feed", "https://one.example/replaced.mp3", .legacyGUID),
            ("", "https://one.example/source.mp3", .legacyGUID)
        ] {
            try await withCanonicalPlaybackFixture(played: false) { f in
                var local = transcriptItem(id: "remote-only", audio: "https://one.example/source.mp3")
                local.localAudioResolutionPolicy = .verifiedSource
                f.audio.replaceQueue([local])
                await f.spy.setRows([QueueSyncItem(podcastUrl: feed, episodeUrl: audio,
                    episodeGuid: local.id, sortOrder: 1, positionSec: 15, title: "Remote title")])
                await f.player.pullQueueFromProServer()
                let merged = try XCTUnwrap(f.audio.queue.first)
                XCTAssertEqual(f.audio.queue.count, 1)
                XCTAssertEqual(merged.audioUrl, audio)
                XCTAssertEqual(merged.podcastUrl, feed)
                XCTAssertEqual(merged.localAudioResolutionPolicy, expected)
            }
        }
    }

    /// gap4-1 follow-up. `knownDownloaded` is local persistence only (the Pro queue body never carries it), so a
    /// pull that rebuilds each Up Next row from the server must carry it over from the local twin, or the next cold
    /// start forgets which episodes were on disk and streams them instead of waiting for the download store.
    @MainActor
    func test_realQueuePullKeepsTheKnownDownloadedHintOnAnUpNextItem() async throws {
        for (twinHint, expected) in [(true, true), (false, false)] {
            try await withCanonicalPlaybackFixture(played: false) { f in
                var local = transcriptItem(id: "hinted", audio: "https://one.example/source.mp3")
                local.knownDownloaded = twinHint
                f.audio.replaceQueue([local])
                await f.spy.setRows([QueueSyncItem(podcastUrl: "https://one.example/feed",
                    episodeUrl: "https://one.example/source.mp3",
                    episodeGuid: local.id, sortOrder: 1, positionSec: 15, title: "Remote title")])
                await f.player.pullQueueFromProServer()
                let merged = try XCTUnwrap(f.audio.queue.first)
                XCTAssertEqual(f.audio.queue.count, 1)
                XCTAssertEqual(merged.knownDownloaded, expected, "twin hint \(twinHint)")
            }
        }
        // A row only the server has (no twin) starts without a hint.
        try await withCanonicalPlaybackFixture(played: false) { f in
            await f.spy.setRows([QueueSyncItem(podcastUrl: "https://one.example/feed",
                episodeUrl: "https://one.example/new.mp3", episodeGuid: "server-only", sortOrder: 1,
                positionSec: 0, title: "Server only")])
            await f.player.pullQueueFromProServer()
            XCTAssertEqual(try XCTUnwrap(f.audio.queue.first).knownDownloaded, false)
        }
    }
}
