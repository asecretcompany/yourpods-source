import XCTest
@testable import YourPods

/// Keeps Trim Silence and Volume Boost from quietly becoming placebos again.
///
/// History this exists because of: `AudioManager.skipSilenceEnabled` shipped for
/// multiple releases with a body that set `audioTimePitchAlgorithm` and nothing
/// else. That selects a pitch-correction algorithm for playback at rates ≠ 1.0.
/// It removes no silence at all. The code *read* as though the feature existed —
/// a toggle, a state variable, an AVFoundation call, and a doc comment claiming
/// it "applies a minor speed boost during low-volume segments", which nothing in
/// the codebase ever did. Two users found it in production, switched it on,
/// nothing happened, and they switched it back off.
///
/// A behavioural test cannot catch this class of bug: real-time audio does not
/// reproduce on the Simulator, so "is silence actually being trimmed" is a
/// device-only question. What *is* checkable cheaply is that the wiring still
/// goes to the real mechanism, which is what this scans for.
///
/// Scope limit, stated rather than implied: this proves the toggle is connected
/// to the tap and not to the pitch algorithm. It proves nothing about whether the
/// DSP sounds right — that is `AudioDSPTests` for the maths, and device listening
/// for the result.
final class AudioPlaceboGuardTests: XCTestCase {

    private func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return root
    }

    private func source(_ relativePath: String) throws -> String {
        try String(contentsOf: repoRoot().appendingPathComponent(relativePath), encoding: .utf8)
    }

    /// The `didSet` body of a named stored property, so assertions can be about
    /// that block rather than the whole 3,000-line file.
    private func didSetBody(of property: String, in source: String) throws -> String {
        let declaration = try XCTUnwrap(
            source.range(of: "var \(property): Bool = false {"),
            "\(property) is no longer a Bool stored property with an observer — re-point this guard")
        let after = source[declaration.upperBound...]
        let end = try XCTUnwrap(after.range(of: "\n    }"), "could not find the end of \(property)'s observer")
        return String(after[..<end.lowerBound])
    }

    // MARK: - Trim silence

    func test_trimSilence_isNotImplementedByThePitchAlgorithm() throws {
        let body = try didSetBody(of: "skipSilenceEnabled", in: try source("YourPods/YourPods/Audio/AudioManager.swift"))
        XCTAssertFalse(body.contains("audioTimePitchAlgorithm"), """
        `skipSilenceEnabled` is setting `audioTimePitchAlgorithm` again. That is a
        pitch-correction algorithm; it trims no silence. This is exactly the
        placebo that shipped before — the toggle looks wired and does nothing a
        listener can hear.

        Trim silence must go through `AudioEffectsTap`. The pitch algorithm is a
        separate, deliberate choice made where the AVPlayerItem is built.
        """)
    }

    func test_trimSilence_reachesTheProcessingTap() throws {
        let body = try didSetBody(of: "skipSilenceEnabled", in: try source("YourPods/YourPods/Audio/AudioManager.swift"))
        XCTAssertTrue(body.contains("audioEffects.parameters.trimSilenceEnabled"),
                      "the toggle must write the tap's parameter block, or nothing downstream ever learns about it")
    }

    func test_volumeBoost_reachesTheProcessingTap() throws {
        let body = try didSetBody(of: "volumeBoostEnabled", in: try source("YourPods/YourPods/Audio/AudioManager.swift"))
        XCTAssertTrue(body.contains("audioEffects.parameters.volumeBoostEnabled"))
    }

    // MARK: - Voice Boost and Normalize Loudness

    func test_voiceBoost_reachesTheProcessingTap() throws {
        let body = try didSetBody(of: "voiceBoostEnabled", in: try source("YourPods/YourPods/Audio/AudioManager.swift"))
        XCTAssertTrue(body.contains("audioEffects.parameters.voiceBoostEnabled"))
    }

    func test_normalizeLoudness_reachesTheProcessingTap() throws {
        let body = try didSetBody(of: "normalizeLoudnessEnabled", in: try source("YourPods/YourPods/Audio/AudioManager.swift"))
        XCTAssertTrue(body.contains("audioEffects.parameters.normalizeLoudnessEnabled"))
    }

    /// The resolver is unit-tested (`VoiceBoostNormalizeSettingsTests`), which
    /// proves the precedence rule and nothing about whether anything calls it.
    /// This pins the call: the episode being prepared resolves every effect.
    func test_everyEffect_isResolvedForTheEpisodeBeingPrepared() throws {
        let manager = try source("YourPods/YourPods/State/PlayerManager.swift")
        func methodBody(_ declaration: String) throws -> String {
            XCTAssertEqual(manager.components(separatedBy: declaration).count - 1, 1,
                           "the guarded overload must have exactly one explicit source boundary")
            let start = try XCTUnwrap(manager.range(of: declaration),
                                      "\(declaration) was renamed — re-point this guard")
            let after = manager[start.upperBound...]
            let end = try XCTUnwrap(after.range(of: "\n    }"))
            return String(after[..<end.lowerBound])
        }
        let body = try methodBody("private func applyPlaybackPreparation(_ baseItem: QueueItem, podcast: Podcast?, localFileURL: URL?,")
        XCTAssertTrue(body.contains("AudioEffectSelection.resolve("),
                      "the incoming episode's effects are no longer resolved per-podcast-over-global")
        XCTAssertTrue(body.contains("audioManager.applyAudioEffects("),
                      "the resolved effects never reach the audio manager")
        XCTAssertTrue(body.contains("settingsOverride ?? podcast?.effectiveSettings"),
                      "effect settings must still belong to the podcast being prepared")
        XCTAssertTrue(body.contains("podcast: settings, global: settingsManager?.globalAudioEffects ?? AudioEffectSelection()"),
                      "the shared overload must preserve per-podcast-over-global resolution")

        let episodeWrapper = try methodBody("private func applyPlaybackPreparation(_ baseItem: QueueItem, episode: Episode, settingsOverride: PodcastSettings? = nil)")
        XCTAssertTrue(episodeWrapper.contains("applyPlaybackPreparation(baseItem, podcast: episode.podcast,"),
                      "the Episode overload must delegate to the guarded shared overload")
        XCTAssertTrue(episodeWrapper.contains("localFileURL: downloadManager?.localUrl(for: episode.guid), settingsOverride: settingsOverride)"),
                      "the Episode overload must forward the incoming episode's local file and settings")
        let queuePreparation = try methodBody("private func preparedQueueItem(for episode: Episode, settingsOverride: PodcastSettings? = nil)")
        XCTAssertTrue(queuePreparation.contains("return applyPlaybackPreparation(item, episode: episode, settingsOverride: settingsOverride)"),
                      "Episode queue preparation must still reach the delegating wrapper")

        let explicitPreparation = try methodBody("private func prepareExplicitPlayback(_ baseItem: QueueItem, podcast: Podcast?, wasPlayed: Bool,")
        XCTAssertTrue(explicitPreparation.contains("return applyPlaybackPreparation(item, podcast: podcast, localFileURL: localFile,\n            settingsOverride: settingsOverride, requiringCurrentRequest: requiringCurrentRequest)"),
                      "canonical explicit preparation must reach the same effect resolver with its current-request check")
        let episodeEntry = try methodBody("func playEpisode(_ episode: Episode, position: TimeInterval? = nil, settingsOverride: PodcastSettings? = nil)")
        XCTAssertTrue(episodeEntry.contains("let prepared = self.prepareExplicitPlayback(item, podcast: episode.podcast,"),
                      "canonical explicit Episode playback must use the shared preparation route")
        XCTAssertTrue(episodeEntry.contains("await manager.suppressDiscoveryForListener("),
                      "canonical preparation must follow awaited durable listener suppression")
        XCTAssertTrue(episodeEntry.contains("requiringCurrentRequest: ownsSelection"),
                      "the shared preparation must keep its listener request ownership check")
        let transcriptEntry = try methodBody("func playTranscriptResult(_ snapshot: PlaybackEpisodeSnapshot, at position: TimeInterval,")
        XCTAssertTrue(transcriptEntry.contains("startResolvedSnapshot(item, wasPlayed: snapshot.queueItem.isPlayed,"),
                      "checked transcript playback must delegate to canonical snapshot activation")
        XCTAssertTrue(transcriptEntry.contains("requiringCurrentRequest: ownsRequest)"),
                      "checked transcript playback must retain its ownership check through activation")
        let wholeEpisodeEntry = try methodBody("func playResolvedEpisode(_ snapshot: PlaybackEpisodeSnapshot,")
        XCTAssertTrue(wholeEpisodeEntry.contains("startResolvedSnapshot(item, wasPlayed: sourceItem.isPlayed,"),
                      "whole-episode Siri playback must delegate to canonical snapshot activation")
        XCTAssertTrue(wholeEpisodeEntry.contains("requiringCurrentRequest: ownsRequest, authorization: authorization)"),
                      "whole-episode Siri playback must retain its ownership check through activation")
        let ownedSnapshot = try methodBody("private func startResolvedSnapshot(_ item: QueueItem, wasPlayed: Bool,")
        let authorization = try XCTUnwrap(ownedSnapshot.range(of: "await manager.suppressDiscoveryForListener("))
        let activation = try XCTUnwrap(ownedSnapshot.range(of: "await activateResolvedSnapshot("))
        XCTAssertLessThan(authorization.lowerBound, activation.lowerBound,
                          "resolved playback must settle the exact discovery before preparation")
        XCTAssertTrue(ownedSnapshot.contains("installListenerEpisodeSelection(task, generation: selection)"))
        let snapshotActivation = try methodBody("private func activateResolvedSnapshot(_ item: QueueItem, wasPlayed: Bool,")
        XCTAssertTrue(snapshotActivation.contains("let prepared = prepareExplicitPlayback(item, podcast: podcast,"),
                      "shared snapshot activation must reach canonical explicit preparation")
        XCTAssertTrue(snapshotActivation.contains("requiringCurrentRequest: requiringCurrentRequest)"),
                      "shared snapshot activation must carry the ownership check into effect preparation")
        XCTAssertTrue(snapshotActivation.contains("await audioManager.playEpisode(prepared,"),
                      "shared snapshot activation must send the prepared item to the audio engine")
    }

    /// A tap that is never attached is the same defect one level down: the class
    /// exists, the DSP is tested, and no audio ever reaches it. This repo has
    /// shipped a loader with no caller before, which is why the convention is to
    /// scan for the call site.
    func test_theEffectsTap_isAttachedWherePlayerItemsAreBuilt() throws {
        let manager = try source("YourPods/YourPods/Audio/AudioManager.swift")
        XCTAssertTrue(manager.contains("audioEffects.attach("),
                      "AudioEffectsTap is never attached — the DSP would be dead code")
        let itemCreation = try XCTUnwrap(manager.range(of: "let playerItem = AVPlayerItem(asset: asset)"))
        let attach = try XCTUnwrap(manager.range(of: "audioEffects.attach("))
        XCTAssertTrue(attach.lowerBound > itemCreation.lowerBound, """
        The tap must be attached where each AVPlayerItem is constructed, so it
        survives auto-advance. Attaching to `player.currentItem` once was the
        placebo's other bug: it silently stopped applying at the next episode.
        """)
    }

    // MARK: - The user's rate must stay the user's

    /// The feature's critical constraint. The gap boost goes to `player.rate` only.
    /// Writing it into `playbackRate` would make the speed grids, CarPlay's ±
    /// buttons and Now Playing all report a rate the user never chose, and the
    /// speed control would appear to drift on its own.
    func test_theGapActuator_neverWritesTheUsersRate() throws {
        let manager = try source("YourPods/YourPods/Audio/AudioManager.swift")
        let start = try XCTUnwrap(manager.range(of: "private func applyTrimSilenceRate()"),
                                 "the gap actuator has been renamed — re-point this guard")
        let after = manager[start.upperBound...]
        let end = try XCTUnwrap(after.range(of: "\n    }"))
        let body = String(after[..<end.lowerBound])

        XCTAssertTrue(body.contains("player.rate"), "the actuator has to move the player's rate")
        XCTAssertFalse(body.contains("playbackRate ="), """
        The gap actuator is assigning `playbackRate`, which is the USER's rate and
        user-visible state. The boost must only ever reach `player.rate`.
        """)
        XCTAssertTrue(body.contains("userRate: playbackRate"),
                      "the effective rate must be derived FROM the user's rate, not replace it")
    }
}
