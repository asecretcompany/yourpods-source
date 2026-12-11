import AVFoundation
import XCTest
@testable import YourPods

/// The playback-command revision fence on iOS: a passage play from a transcript yields to a newer listener command, and an
/// ordinary load is never dropped by the counter. On iOS only the passage request (`PlayerManager.playTranscriptResult`'s
/// `ownsRequest`) is fenced by the counter; `AudioManager.playEpisode`'s `.verifiedSource` load check is macOS-only,
/// so a `.verifiedSource` load is not dropped here either.
@MainActor final class PlaybackCommandFenceIOSTests: XCTestCase {
    /// A passage play is dropped when the listener gives a newer command before its deferred handoff runs.
    func test_passagePlay_isDropped_whenTheListenerGivesANewerCommand() async throws {
        try await withCanonicalPlaybackFixture(played: true) { f in
            await f.armExistingClipAndQueue()
            let snapshot = try await f.snapshot()
            XCTAssertTrue(f.player.playTranscriptResult(snapshot, at: 42.75, localAudio: .missing))
            // Same actor turn: the handoff has not run. A seek to the playhead, not Pause: `pause()` already cancels the
            // pending selection on its own (`invalidatePendingEpisodeWork`), so only the command fence can stop this one.
            f.audio.seek(to: f.audio.currentPosition)
            let afterCommand = f.captureObservableState()
            await f.drainHandoff()
            XCTAssertEqual(f.captureObservableState(), afterCommand)
            XCTAssertTrue(f.actualAssetURLs.isEmpty)
        }
    }
    /// An ordinary load belongs to the decision that started it: the counter never drops it.
    func test_ordinaryLegacyGUIDLoad_isNeverDroppedByTheCounter() async throws {
        let (audio, resolver) = try await makeAudio()
        var loaded: [String] = []
        audio.assetFactory = { url, _ in loaded.append(url.absoluteString); return AVURLAsset(url: url) }
        let item = plainItem()
        XCTAssertEqual(item.localAudioResolutionPolicy, .legacyGUID)
        await resolver.hold(item.audioUrl)
        let load = Task { await audio.playEpisode(item, autoPlay: false) }
        await resolver.waitUntilHolding(item.audioUrl)
        let before = audio.macPlaybackCommandRevision
        audio.recordMacPlaybackCommand()                      // a newer command that is not a load, mid-flight
        XCTAssertEqual(audio.macPlaybackCommandRevision, before + 1)
        await resolver.release(item.audioUrl)
        await load.value
        XCTAssertEqual(audio.currentItem?.id, item.id)
        XCTAssertEqual(loaded, [item.audioUrl])
    }
    /// The verified-source load fence stays Mac-only (it affects passage playback only). The policy is persisted on
    /// the queue item, so on iOS a later ordinary load of the same episode (cold start, auto-advance, a recovery retry, a
    /// CarPlay tap) is also `.verifiedSource`: a Play given while it loads must not drop it into silence.
    func test_verifiedSourceLoad_isNotDroppedByANewerListenerCommand_onIOS() async throws {
        let (audio, _) = try await makeAudio()
        var loaded: [String] = []
        audio.assetFactory = { url, _ in loaded.append(url.absoluteString); return AVURLAsset(url: url) }
        let gate = TranscriptTestGate()
        audio.refreshLocalAudioSources = { await gate.hold() }
        var item = plainItem(); item.localAudioResolutionPolicy = .verifiedSource
        let load = Task { await audio.playEpisode(item, autoPlay: false) }
        await transcriptPoll("source refresh") { gate.arrived }
        let before = audio.macPlaybackCommandRevision
        audio.play()                                          // a real listener command, mid-load
        XCTAssertEqual(audio.macPlaybackCommandRevision, before + 1)
        gate.open()
        await load.value
        XCTAssertEqual(audio.currentItem?.id, item.id)
        XCTAssertEqual(loaded, [item.audioUrl])
    }
    func test_thePassageCheckIsOnForIOS_andTheWholeEpisodeAndSiriChecksStayMacOnly() throws {
        let player = try read("YourPods/YourPods/State/PlayerManager.swift")
        let passage = try body(of: "func playTranscriptResult(", in: player)
        XCTAssertFalse(passage.contains("#if os(macOS)")); XCTAssertTrue(passage.contains("macPlaybackCommandRevision == commandRevision"))
        XCTAssertEqual(try body(of: "func playResolvedEpisode(", in: player).components(separatedBy: "#if os(macOS)").count - 1, 2)
        let siri = try read("YourPods/YourPods/Services/Intents/SiriIntentHandler.swift")
        XCTAssertTrue(siri.contains("#if os(macOS)\n            let oldCommandRevision = audio.macPlaybackCommandRevision"))
        XCTAssertTrue(siri.contains("#if os(macOS)\n                guard audio.macPlaybackCommandRevision == oldCommandRevision else { return false }"))
    }

    // MARK: - Helpers

    /// A bare engine on an isolated defaults suite, kept off the Keychain the way `AudioManagerLocalAudioResolutionPolicyTests`
    /// keeps it. No network monitor, so a stream resolves through the gated resolver.
    private func makeAudio() async throws -> (AudioManager, GatedURLResolver) {
        let suite = "PlaybackCommandFenceIOS.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let resolver = GatedURLResolver()
        let audio = AudioManager(urlResolver: resolver, sessionActivator: TranscriptNoopSession(), queueDefaults: defaults)
        try await audio.awaitQueueRestoration()
        audio.feedCredentialPresenceResolver = { _ in .unknown }
        audio.authHeaderResolver = { _ in nil }
        addTeardownBlock { @MainActor in
            audio.stop()
            defaults.removePersistentDomain(forName: suite)
        }
        return (audio, resolver)
    }

    private func plainItem() -> QueueItem {
        var item = transcriptItem()
        item.privacyMode = false
        item.skipIntroSeconds = 0
        item.positionSeconds = 0
        return item
    }

    private func read(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// The brace-matched body of the declaration, as `TranscriptSearchSceneWiringTests.bracedBody` matches it. A default
    /// argument's closure (`= { true }`) is skipped: the body is the first brace not written after an `=`.
    private func body(of signature: String, in source: String) throws -> String {
        let declaration = try XCTUnwrap(source.range(of: signature), signature)
        var cursor = declaration.upperBound
        while let open = source[cursor...].firstIndex(of: "{") {
            let close = try matchingBrace(from: open, in: source)
            let before = source[..<open].last(where: { !$0.isWhitespace })
            if before != "=" { return String(source[open...close]) }
            cursor = source.index(after: close)
        }
        XCTFail("No body for \(signature)")
        return ""
    }

    private func matchingBrace(from start: String.Index, in source: String) throws -> String.Index {
        var depth = 0
        for index in source[start...].indices {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" {
                depth -= 1
                if depth == 0 { return index }
            }
        }
        throw UnbalancedBraces()
    }

    private struct UnbalancedBraces: Error {}
}
