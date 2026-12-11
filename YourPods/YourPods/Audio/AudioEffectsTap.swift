import AVFoundation
import MediaToolbox
import os

/// Parameters shared between the main actor and the audio render thread.
///
/// ⚠️ Read on a **real-time thread**. Every stored property here is a single
/// machine word on purpose: the render callback reads them without a lock, and a
/// torn read can therefore only ever yield the *previous* value for one buffer —
/// inaudible, and far preferable to blocking an audio thread on a lock, which
/// causes a dropout. That is also why this is not a `struct` of several fields
/// that could be observed half-updated.
final class AudioEffectsParameters {
    /// Set from the main actor when the effective settings for the playing
    /// episode change.
    var volumeBoostEnabled: Int32 = 0
    var trimSilenceEnabled: Int32 = 0
    var voiceBoostEnabled: Int32 = 0
    var normalizeLoudnessEnabled: Int32 = 0

    /// Set by the render thread, read by the main actor. The tap is only ever a
    /// *detector* for trim silence — a tap is handed a fixed frame count to fill
    /// and can change sample values but not the timeline, so it cannot remove
    /// anything. The actuator is the player rate, applied on the main actor.
    var inSilenceGap: Int32 = 0
}

/// Attaches a `MTAudioProcessingTap` to an `AVPlayerItem` to provide Trim Silence
/// (gap detection), Normalize Loudness and Voice Boost, and
/// Volume Boost — in that order, see `process`.
///
/// All arithmetic lives in `AudioDSP.swift` / `SpeechEffectsDSP.swift` and is
/// unit-tested there against synthetic buffers. This type is only plumbing:
/// buffer walking, channel layout, and the real-time constraints. Splitting it
/// that way is deliberate — the maths is the part that can be tested without an
/// audio device, and the plumbing is the part that cannot
/// (`AudioEffectsTapChainTests` drives it with real buffer lists).
///
/// **This class cannot be meaningfully verified on the Simulator.** Real-time
/// audio behaviour, dropouts and thread-priority violations do not reproduce
/// there. Treat device testing as mandatory before shipping.
final class AudioEffectsTap {

    private static let logger = Logger(subsystem: "com.yourpods", category: "audio")

    let parameters = AudioEffectsParameters()

    /// Per-channel state, allocated in `prepare` (which is *not* real-time) and
    /// only mutated in `process`. Preallocated so the render thread never
    /// touches the allocator.
    fileprivate var processors: [DynamicsProcessor] = []
    fileprivate var gapFollower = EnvelopeFollower(attackSeconds: 0.005, releaseSeconds: 0.050,
                                                   sampleRate: 48_000)
    fileprivate var gapDetector = SilenceGapDetector(thresholdDBFS: -50, holdSeconds: 0.35,
                                                     sampleRate: 48_000)

    /// Normalize Loudness + Voice Boost. Rebuilt in `prepare` for the stream's
    /// channel count and sample rate — every coefficient is designed there, off
    /// the render thread; `process` only reads them.
    fileprivate var speechChain = SpeechEffectsChain(channelCount: 1, sampleRate: 48_000)
    /// Where each channel of the current render call starts, and the distance
    /// between its frames (1 planar, N interleaved). Sized in `prepare`, only
    /// overwritten in place on the render thread.
    fileprivate var channelBases: [UnsafeMutablePointer<Float>?] = [nil]
    fileprivate var channelStrides: [Int] = [1]
    /// One frame across every channel, handed to the chain.
    fileprivate var frameScratch: [Float] = [0]

    /// Builds an `AVAudioMix` carrying the tap for `track`, or `nil` if the tap
    /// could not be created.
    private func makeAudioMix(for track: AVAssetTrack) -> AVAudioMix? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: UnsafeMutableRawPointer(Unmanaged.passRetained(self).toOpaque()),
            init: tapInit,
            finalize: tapFinalize,
            prepare: tapPrepare,
            unprepare: tapUnprepare,
            process: tapProcess)

        var tap: MTAudioProcessingTap?
        // PostEffects: we want the audio after AVFoundation's own rate/pitch
        // handling, so the dynamics processing sees what the listener will hear.
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                                kMTAudioProcessingTapCreationFlag_PostEffects,
                                                &tap)
        guard status == noErr, let tap else {
            // Balance the +1 taken for `clientInfo` above — `tapFinalize`, which
            // would normally release it, never runs if creation failed.
            Unmanaged.passUnretained(self).release()
            Self.logger.error("Audio effects tap could not be created (status \(status)); playing unprocessed")
            return nil
        }

        let inputParameters = AVMutableAudioMixInputParameters(track: track)
        inputParameters.audioTapProcessor = tap

        let mix = AVMutableAudioMix()
        mix.inputParameters = [inputParameters]
        return mix
    }

    /// Attaches the tap to `playerItem`, or leaves it untouched and returns
    /// `false` if that is not possible.
    ///
    /// Degrading silently is required behaviour, not a convenience: `audioMix`
    /// does not apply to streamed HLS, and while podcast enclosures are
    /// overwhelmingly progressive MP3/M4A, some feeds do serve HLS. Per the
    /// repo's error rule the app must log and continue — it is invisible during
    /// background playback, and a failed play means the user discovers silence.
    // `@MainActor` on the whole function, not a hop around the `audioMix` write:
    // `AVPlayerItem`'s primary interface is `NS_SWIFT_UI_ACTOR`, and `audioMix`
    // (unlike its siblings `audioTimePitchAlgorithm` / `audioSpatializationAllowed`)
    // carries no `NS_SWIFT_NONISOLATED` override, so it is main-actor isolated.
    // The sole caller — `AudioManager.playEpisode`, itself `@MainActor` — is
    // already on the actor when it awaits this, so annotating the function
    // removes a hop rather than adding one. `AVAsset` carries no such
    // annotation, so `loadTracks` still does its work off the main thread and
    // only *resumes* on it; the hard rule against sync AVAsset getters is
    // untouched, and the real-time `prepare`/`process` path is not involved.
    @discardableResult
    @MainActor
    func attach(to playerItem: AVPlayerItem, asset: AVAsset) async -> Bool {
        // Hard rule: all AVAsset property access goes through async
        // `load(...)`. The synchronous getters are a ~20s main-thread hang on
        // iOS 26 and an 0x8BADF00D kill if backgrounded, and the Simulator
        // cannot reproduce it — `AVAssetSyncAccessGuardTests` is the only thing
        // that catches a regression here, so do not give it something to catch.
        do {
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard let track = tracks.first else {
                Self.logger.info("No audio track for the effects tap (HLS or video-only); playing unprocessed")
                return false
            }
            guard let mix = makeAudioMix(for: track) else { return false }
            playerItem.audioMix = mix
            return true
        } catch {
            Self.logger.error("Audio effects tap attach failed: \(error.localizedDescription); playing unprocessed")
            return false
        }
    }

    // MARK: - Render-thread work
    //
    // Called from `tapProcess` only. No allocation, no locks, no logging, no
    // Swift runtime metadata work past this point.
    //
    // `prepare` and `process` are internal rather than fileprivate so the tap
    // tests can drive the real render path with real buffer lists
    // (`TapRenderHarness`). Production calls them from the C callbacks below and
    // nowhere else.

    func prepare(channelCount: Int, sampleRate: Float) {
        let channels = max(1, channelCount)
        processors = (0..<channels).map { _ in DynamicsProcessor(sampleRate: sampleRate) }
        gapFollower = EnvelopeFollower(attackSeconds: 0.005, releaseSeconds: 0.050, sampleRate: sampleRate)
        gapDetector = SilenceGapDetector(thresholdDBFS: -50, holdSeconds: 0.35, sampleRate: sampleRate)
        // Also the sample-rate-change path: AVFoundation re-runs `prepare` with
        // the new format, so the chain is redesigned here and starts clean.
        speechChain = SpeechEffectsChain(channelCount: channels, sampleRate: sampleRate)
        channelBases = Array(repeating: nil, count: channels)
        channelStrides = Array(repeating: 1, count: channels)
        frameScratch = Array(repeating: 0, count: channels)
        // A new item or format starts outside any gap; the previous item's last buffer says nothing about this one.
        parameters.inSilenceGap = 0
    }

    /// The chain, in order:
    /// 1. **Trim Silence detection**, on the audio as it arrived. Its −50 dBFS
    ///    threshold is absolute; letting a later stage lift a quiet stretch
    ///    first would hide the gap.
    /// 2. **Normalize Loudness → Voice Boost** (`SpeechEffectsChain`, which says
    ///    why in that order), frame-linked across channels.
    /// 3. **Volume Boost**, last: the user's explicit "louder", whose −1 dBFS
    ///    limiter is the final ceiling.
    ///
    /// With Voice Boost and Normalize off (and their 30 ms fades finished) step 2
    /// is skipped outright, and steps 1 and 3 are the same arithmetic on the same
    /// samples as before those two effects existed — `AudioEffectsTapChainTests` pins the
    /// output bit for bit.
    func process(_ bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        let boostOn = parameters.volumeBoostEnabled != 0
        let trimOn = parameters.trimSilenceEnabled != 0
        let voiceBoostOn = parameters.voiceBoostEnabled != 0
        let normalizeOn = parameters.normalizeLoudnessEnabled != 0

        // 1. Gap detection reads the FIRST channel only. Using a mono sum would
        // need a scratch buffer, and gaps in podcast speech are not
        // channel-specific.
        //
        // ⚠️ The detector advances once per SAMPLE, here, inside the loop. Its
        // hold (0.35 s) is a count of samples; an earlier build advanced it once per
        // render call with the buffer's last envelope, which made the hold
        // 16,800 CALLS — about six minutes of silence at 1,024 frames — so no
        // gap ever opened and Trim Silence changed nothing. The unit tests
        // were green throughout because they feed the detector per sample;
        // `TrimSilenceEndToEndTests` drives this loop with real block sizes.
        if trimOn, buffers.count > 0, let raw = buffers[0].mData {
            let samples = raw.assumingMemoryBound(to: Float.self)
            let channelsInBuffer = Int(buffers[0].mNumberChannels)
            let sampleCount = Self.sampleCount(of: buffers[0], frameCount: frameCount)
            for i in stride(from: 0, to: sampleCount, by: max(1, channelsInBuffer)) {
                _ = gapDetector.process(envelope: gapFollower.process(abs(samples[i])))
            }
        }

        // 2. Speech effects.
        if speechChain.isActive(voiceBoost: voiceBoostOn, normalize: normalizeOn) {
            runSpeechChain(buffers, frameCount: frameCount, voiceBoost: voiceBoostOn, normalize: normalizeOn)
        }

        // 3. Volume Boost, per buffer, exactly as before.
        if boostOn {
            for (index, buffer) in buffers.enumerated() where index < processors.count {
                guard let raw = buffer.mData else { continue }
                processors[index].process(raw.assumingMemoryBound(to: Float.self),
                                          frameCount: Self.sampleCount(of: buffer, frameCount: frameCount))
            }
        }

        // Published once per buffer: the detector's state at the buffer's last
        // sample, which is what the 50 ms actuator poll should act on.
        if trimOn {
            parameters.inSilenceGap = gapDetector.isInGap ? 1 : 0
        } else if parameters.inSilenceGap != 0 {
            parameters.inSilenceGap = 0
        }
    }

    /// Samples (not frames) the buffer holds for this call, bounded by its size.
    @inline(__always)
    private static func sampleCount(of buffer: AudioBuffer, frameCount: Int) -> Int {
        min(frameCount * Int(buffer.mNumberChannels), Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
    }

    /// Walks the buffer list as channels — planar or interleaved alike — and
    /// hands the chain one frame at a time. The filters are per channel and
    /// must never see L,R,L,R as one signal; the gain is linked, so every
    /// channel of a frame is processed together. Channels beyond what `prepare`
    /// was told about are left untouched.
    private func runSpeechChain(_ buffers: UnsafeMutableAudioBufferListPointer, frameCount: Int,
                                voiceBoost: Bool, normalize: Bool) {
        let capacity = channelBases.count
        var channels = 0
        var frames = frameCount
        for buffer in buffers {
            let inBuffer = Int(buffer.mNumberChannels)
            guard let raw = buffer.mData, inBuffer > 0 else { continue }
            let samples = raw.assumingMemoryBound(to: Float.self)
            frames = min(frames, Int(buffer.mDataByteSize) / MemoryLayout<Float>.size / inBuffer)
            for c in 0..<inBuffer where channels < capacity {
                channelBases[channels] = samples + c
                channelStrides[channels] = inBuffer
                channels += 1
            }
        }
        guard channels > 0, frames > 0 else { return }

        frameScratch.withUnsafeMutableBufferPointer { scratch in
            guard let frame = scratch.baseAddress else { return }
            for f in 0..<frames {
                for c in 0..<channels { frame[c] = channelBases[c]![f * channelStrides[c]] }
                speechChain.process(frame: frame, channelCount: channels, voiceBoost: voiceBoost, normalize: normalize)
                for c in 0..<channels { channelBases[c]![f * channelStrides[c]] = frame[c] }
            }
        }
    }
}

// MARK: - C callbacks
//
// These must be `@convention(c)`-compatible, so they are free functions that
// recover the owning object from `clientInfo` rather than capturing anything.

private let tapInit: MTAudioProcessingTapInitCallback = { tap, clientInfo, tapStorageOut in
    // Hand the retained reference from `makeAudioMix` straight to tap storage.
    tapStorageOut.pointee = clientInfo
}

private let tapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
    guard let storage = MTAudioProcessingTapGetStorage(tap) as UnsafeMutableRawPointer? else { return }
    Unmanaged<AudioEffectsTap>.fromOpaque(storage).release()
}

private let tapPrepare: MTAudioProcessingTapPrepareCallback = { tap, maxFrames, processingFormat in
    let effects = Unmanaged<AudioEffectsTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    // Not real-time: this is where every buffer the render callback needs gets
    // allocated.
    effects.prepare(channelCount: Int(processingFormat.pointee.mChannelsPerFrame),
                    sampleRate: Float(processingFormat.pointee.mSampleRate))
}

private let tapUnprepare: MTAudioProcessingTapUnprepareCallback = { _ in }

private let tapProcess: MTAudioProcessingTapProcessCallback = {
    tap, numberFrames, flags, bufferListInOut, numberFramesOut, flagsOut in

    let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut,
                                                    flagsOut, nil, numberFramesOut)
    guard status == noErr else {
        // Nothing to process and nothing safe to do about it here — no logging on
        // the render thread. Leaving the buffer as-is plays unprocessed audio.
        return
    }

    let effects = Unmanaged<AudioEffectsTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    effects.process(bufferListInOut, frameCount: numberFramesOut.pointee)
}
