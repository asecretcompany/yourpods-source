import AVFoundation
import XCTest
@testable import YourPods

/// The effects tap's plumbing, driven through its real `process` with real
/// `AudioBufferList`s (`TapRenderHarness`): channel layouts, the order of the
/// chain, and — the part that must never regress — that with Voice Boost and
/// Normalize Loudness off the tap produces exactly the audio it produced before
/// they existed.
///
/// The DSP maths is `SpeechEffectsDSPTests`'s job. What is here is what the maths
/// tests cannot see: a filter run across an interleaved buffer as though it were
/// one channel, a new stage that nudges one sample when it is switched off, a
/// re-prepare at a new sample rate that keeps the old coefficients.
///
/// Scope limit, stated plainly: this runs `process` on the test thread, not on a
/// real-time render thread. Dropouts, priority inversion and allocation on the
/// audio thread need Instruments on a device.
final class AudioEffectsTapChainTests: XCTestCase {

    private static let sampleRate: Float = 48_000
    private static let blockSize = 1_024

    private struct Effects {
        var trimSilence = false, volumeBoost = false, voiceBoost = false, normalize = false
    }

    private static func renderThroughTap(_ planar: [[Float]], interleaved: Bool, effects: Effects,
                                         sampleRate: Float = sampleRate,
                                         tap: AudioEffectsTap = AudioEffectsTap(),
                                         prepare: Bool = true) -> (output: [[Float]], gapFlags: [Int32]) {
        TapRenderHarness.renderThroughTap(planar, interleaved: interleaved, blockSize: blockSize,
                                          sampleRate: sampleRate, trimSilence: effects.trimSilence,
                                          volumeBoost: effects.volumeBoost, tap: tap, prepare: prepare) {
            $0.voiceBoostEnabled = effects.voiceBoost ? 1 : 0
            $0.normalizeLoudnessEnabled = effects.normalize ? 1 : 0
        }
    }

    // MARK: - The tap before Voice Boost and Normalize Loudness, frozen

    /// `AudioEffectsTap.process` as it stood immediately before Voice Boost and
    /// Normalize Loudness: the earlier 26.9 tap plus the Trim Silence per-sample
    /// detector fix, which landed first, on purpose, so this reference could be
    /// born describing working gap detection.
    ///
    /// ⚠️ Frozen on purpose — NOT a mirror to keep in step with production. Its only
    /// job is to say what the audio was before those effects, so the identity test
    /// can prove the new effects cost nothing when they are off. If Volume Boost or
    /// gap detection is deliberately changed one day, this reference and the identity
    /// test change with it, in the same commit, as a decision. Before the new
    /// stages existed it was run green against the unmodified tap at both points:
    /// the earlier tap itself (with its once-per-buffer detector line), and the
    /// detector fix (with this per-sample one) — the detector line is the only
    /// difference between the two.
    private final class PreSpeechEffectsReference {
        private var processors: [DynamicsProcessor]
        private var gapFollower: EnvelopeFollower
        private var gapDetector: SilenceGapDetector
        private let boostOn: Bool
        private let trimOn: Bool
        private(set) var inSilenceGap: Int32 = 0

        init(channelCount: Int, sampleRate: Float, volumeBoost: Bool, trimSilence: Bool) {
            processors = (0..<max(1, channelCount)).map { _ in DynamicsProcessor(sampleRate: sampleRate) }
            gapFollower = EnvelopeFollower(attackSeconds: 0.005, releaseSeconds: 0.050, sampleRate: sampleRate)
            gapDetector = SilenceGapDetector(thresholdDBFS: -50, holdSeconds: 0.35, sampleRate: sampleRate)
            boostOn = volumeBoost
            trimOn = trimSilence
        }

        func process(_ bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            for (index, buffer) in buffers.enumerated() {
                guard let raw = buffer.mData else { continue }
                let samples = raw.assumingMemoryBound(to: Float.self)
                let channelsInBuffer = Int(buffer.mNumberChannels)
                let sampleCount = min(frameCount * channelsInBuffer,
                                      Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
                if trimOn && index == 0 {
                    for i in stride(from: 0, to: sampleCount, by: max(1, channelsInBuffer)) {
                        _ = gapDetector.process(envelope: gapFollower.process(abs(samples[i])))
                    }
                }
                if boostOn, index < processors.count {
                    processors[index].process(samples, frameCount: sampleCount)
                }
            }
            if trimOn {
                inSilenceGap = gapDetector.isInGap ? 1 : 0
            } else if inSilenceGap != 0 {
                inSilenceGap = 0
            }
        }
    }

    // MARK: - Test material

    /// Deterministic, so a failure reproduces bit for bit.
    private struct LCG {
        var state: UInt64
        mutating func next() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int64(bitPattern: state) >> 40) / Float(1 << 23)   // −1…1
        }
    }

    /// Speech-shaped enough to exercise every branch: several levels from barely
    /// there to near full scale, noise, a gap long enough to trip Trim Silence's
    /// hold, and hard transients. The second channel is related to the first but
    /// not equal to it, so a layout bug that swaps or mixes channels shows up.
    private static func speechLikeSignal(channels: Int, seconds: Float = 3) -> [[Float]] {
        let count = Int(seconds * sampleRate)
        var rng = LCG(state: 0x5EED)
        let left: [Float] = (0..<count).map { n in
            let t = Float(n) / sampleRate
            let segment = Int(t / 0.3) % 8
            let tone = sinf(2 * .pi * 220 * t) + 0.5 * sinf(2 * .pi * 2_700 * t)
            switch segment {
            case 0: return 0.02 * tone                              // quiet voice
            case 1: return 0                                        // gap: segments 1–2 are 0.6 s under −50 dBFS
            case 2: return 0.000_1 * rng.next()                     // room tone
            case 3: return 0.6 * tone                               // loud voice, peaks near full scale
            case 4: return 0.25 * rng.next()                        // noise
            case 5: return n % 4_000 == 0 ? 1.0 : 0.1 * tone        // transients
            case 6: return 0.005 * tone                             // very quiet
            default: return 0.3 * tone * (1 + sinf(2 * .pi * 4 * t)) / 2   // syllabic swell
            }
        }
        guard channels > 1 else { return [left] }
        let right = left.enumerated().map { n, x in 0.7 * x + 0.1 * (n >= 7 ? left[n - 7] : 0) }
        return [left, right]
    }

    /// A quiet stretch that sits just under Trim Silence's −50 dBFS threshold as it
    /// arrives, and just OVER it once Voice Boost's makeup gain is applied — so a
    /// detector reading processed audio would miss the gap.
    private static func gapJustUnderTheThreshold(channels: Int) -> [[Float]] {
        let speech = (0..<Int(0.2 * sampleRate)).map { 0.1 * sinf(2 * .pi * 220 * Float($0) / sampleRate) }
        let quiet = (0..<Int(0.8 * sampleRate)).map { 0.0025 * sinf(2 * .pi * 220 * Float($0) / sampleRate) }   // −52 dBFS
        return Array(repeating: speech + quiet, count: channels)
    }

    private static func bits(_ planar: [[Float]]) -> [[UInt32]] { planar.map { $0.map(\.bitPattern) } }

    private enum Layout: CaseIterable { case mono, stereoPlanar, stereoInterleaved
        var channels: Int { self == .mono ? 1 : 2 }
        var interleaved: Bool { self == .stereoInterleaved }
    }

    // MARK: - Identity: off means the pre-#6 audio, bit for bit

    /// **The guarantee users rely on without knowing it:** with Voice Boost and
    /// Normalize Loudness off, every sample the tap emits — and every Trim Silence
    /// gap decision — is identical to the tap before they existed, in every layout,
    /// with Volume Boost and Trim Silence in every combination.
    func test_withVoiceBoostAndNormalizeOff_theTapIsSampleIdenticalToBeforeThem() {
        for layout in Layout.allCases {
            let input = Self.speechLikeSignal(channels: layout.channels)
            for volumeBoost in [false, true] {
                for trimSilence in [false, true] {
                    let label = "\(layout), volumeBoost \(volumeBoost), trimSilence \(trimSilence)"
                    let actual = Self.renderThroughTap(input, interleaved: layout.interleaved,
                                                       effects: Effects(trimSilence: trimSilence, volumeBoost: volumeBoost))
                    let reference = PreSpeechEffectsReference(channelCount: layout.channels, sampleRate: Self.sampleRate,
                                                              volumeBoost: volumeBoost, trimSilence: trimSilence)
                    let expected = TapRenderHarness.render(input, interleaved: layout.interleaved,
                                                           blockSize: Self.blockSize) { list, frames in
                        reference.process(list, frameCount: frames)
                        return reference.inSilenceGap
                    }
                    if trimSilence {
                        XCTAssertTrue(expected.gapFlags.contains(1), "precondition: the material must contain a gap — \(label)")
                    }
                    XCTAssertEqual(Self.bits(actual.output), Self.bits(expected.output), "audio differs from before #6 — \(label)")
                    XCTAssertEqual(actual.gapFlags, expected.gapFlags, "gap detection differs from before #6 — \(label)")
                    if !volumeBoost {
                        XCTAssertEqual(Self.bits(actual.output), Self.bits(input),
                                       "with nothing that modifies audio on, the tap modified audio — \(label)")
                    }
                }
            }
        }
    }

    // MARK: - The new effects reach the audio

    func test_voiceBoost_reachesTheAudio_throughTheTap() {
        let input = Self.speechLikeSignal(channels: 2)
        let out = Self.renderThroughTap(input, interleaved: false, effects: Effects(voiceBoost: true)).output
        XCTAssertNotEqual(Self.bits(out), Self.bits(input), "Voice Boost is on and the audio is untouched — a placebo")
        let settled = Int(0.05 * Self.sampleRate)   // past the 30 ms fade-in
        for channel in out {
            XCTAssertLessThanOrEqual(channel[settled...].map(abs).max() ?? 0, VoiceBoostProcessor.ceilingLinear + 1e-6)
        }
    }

    func test_normalize_reachesTheAudio_throughTheTap() {
        let tone = (0..<Int(8 * Self.sampleRate)).map { 0.05 * sinf(2 * .pi * 997 * Float($0) / Self.sampleRate) }   // −26 dBFS
        let out = Self.renderThroughTap([tone, tone], interleaved: false, effects: Effects(normalize: true)).output[0]
        let lastSecond = out.suffix(Int(Self.sampleRate))
        let level = 20 * log10f(sqrtf(lastSecond.reduce(0) { $0 + $1 * $1 } / Float(lastSecond.count)) * sqrtf(2))
        XCTAssertEqual(level, LoudnessNormalizer.targetLUFS, accuracy: 1, "Normalize is on and a −26 LUFS episode stayed quiet")
    }

    // MARK: - Layouts

    /// The same stereo audio, planar or interleaved, must come out identical.
    /// A per-channel filter run across an interleaved buffer as though it were one
    /// stream would treat L,R,L,R as consecutive samples of one signal.
    func test_interleavedAndPlanarStereo_comeOutIdentical() {
        let input = Self.speechLikeSignal(channels: 2)
        let effects = Effects(voiceBoost: true, normalize: true)
        let planar = Self.renderThroughTap(input, interleaved: false, effects: effects).output
        let interleaved = Self.renderThroughTap(input, interleaved: true, effects: effects).output
        XCTAssertEqual(Self.bits(planar), Self.bits(interleaved))
    }

    /// A silent channel beside a loud one stays silent, in the layout where
    /// bleeding is easiest to cause.
    func test_aSilentChannel_staysSilent_inAnInterleavedBuffer() {
        let tone = (0..<Int(Self.sampleRate)).map { 0.3 * sinf(2 * .pi * 440 * Float($0) / Self.sampleRate) }
        let out = Self.renderThroughTap([tone, Array(repeating: 0, count: tone.count)], interleaved: true,
                                        effects: Effects(voiceBoost: true, normalize: true)).output
        XCTAssertTrue(out[1].allSatisfy { $0 == 0 }, "the silent right channel picked up the left channel")
    }

    func test_mono_isProcessed() {
        let input = Self.speechLikeSignal(channels: 1)
        let out = Self.renderThroughTap(input, interleaved: false, effects: Effects(voiceBoost: true, normalize: true)).output
        XCTAssertNotEqual(Self.bits(out), Self.bits(input))
        XCTAssertFalse(out[0].contains { $0.isNaN || $0.isInfinite })
    }

    // MARK: - Sample-rate changes

    /// `prepare` runs again when the processing format changes. Afterwards the tap
    /// must behave exactly like a fresh tap at the new rate: new coefficients, and
    /// no state carried over from the old stream.
    func test_rePreparingAtANewSampleRate_behavesLikeAFreshTap() {
        let effects = Effects(voiceBoost: true, normalize: true)
        let reused = AudioEffectsTap()
        _ = Self.renderThroughTap(Self.speechLikeSignal(channels: 2, seconds: 1), interleaved: false,
                                  effects: effects, sampleRate: 44_100, tap: reused)
        let input = Self.speechLikeSignal(channels: 2, seconds: 1)
        let afterChange = Self.renderThroughTap(input, interleaved: false, effects: effects, sampleRate: 48_000, tap: reused).output
        let fresh = Self.renderThroughTap(input, interleaved: false, effects: effects, sampleRate: 48_000).output
        XCTAssertEqual(Self.bits(afterChange), Self.bits(fresh), "re-preparing at 48 kHz kept something from the 44.1 kHz stream")
    }

    // MARK: - Chain order

    /// Trim Silence decides gaps on the audio as it ARRIVED. Its −50 dBFS threshold
    /// is absolute, so letting Voice Boost or Normalize lift a quiet stretch first
    /// would hide the gap. The input sits at −52 dBFS, which Voice Boost's makeup
    /// alone would carry over the threshold.
    func test_trimSilenceDetection_seesTheUnprocessedAudio() {
        let input = Self.gapJustUnderTheThreshold(channels: 2)
        let plain = Self.renderThroughTap(input, interleaved: false, effects: Effects(trimSilence: true))
        let withSpeech = Self.renderThroughTap(input, interleaved: false,
                                               effects: Effects(trimSilence: true, voiceBoost: true, normalize: true))
        XCTAssertTrue(plain.gapFlags.contains(1), "precondition: the test signal must contain a detectable gap")
        XCTAssertEqual(withSpeech.gapFlags, plain.gapFlags)
    }

    /// Volume Boost stays LAST, so its −1 dBFS limiter is the final ceiling and its
    /// makeup gain — the user's explicit "louder" — is not undone by a rider
    /// running after it.
    func test_withEveryEffectOn_nothingLeavesTheTapAboveTheCeiling() {
        let input = Self.speechLikeSignal(channels: 2)
        let out = Self.renderThroughTap(input, interleaved: false,
                                        effects: Effects(trimSilence: true, volumeBoost: true, voiceBoost: true, normalize: true)).output
        for channel in out {
            XCTAssertLessThanOrEqual(channel.map(abs).max() ?? 0, DynamicsProcessor.ceilingLinear + 1e-6)
            XCTAssertFalse(channel.contains { $0.isNaN })
        }
    }

    // MARK: - EDGE

    /// EDGE: a buffer list with more channels than `prepare` was told about must
    /// not crash, and the channel the chain has no state for is left alone.
    func test_EDGE_moreChannelsThanPrepared_doesNotCrash_andLeavesTheExtraChannelAlone() {
        let tap = AudioEffectsTap()
        tap.prepare(channelCount: 1, sampleRate: Self.sampleRate)
        let input = Self.speechLikeSignal(channels: 2, seconds: 0.5)
        let out = Self.renderThroughTap(input, interleaved: false, effects: Effects(voiceBoost: true), tap: tap, prepare: false).output
        XCTAssertEqual(out[1].map(\.bitPattern), input[1].map(\.bitPattern))
        XCTAssertNotEqual(out[0].map(\.bitPattern), input[0].map(\.bitPattern))
    }

    /// EDGE: a buffer with no data pointer is skipped, not dereferenced.
    func test_EDGE_aBufferWithNoData_isSkipped() {
        let tap = AudioEffectsTap()
        tap.prepare(channelCount: 2, sampleRate: Self.sampleRate)
        tap.parameters.voiceBoostEnabled = 1
        tap.parameters.normalizeLoudnessEnabled = 1
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 4_096, mData: nil)
        list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 4_096, mData: nil)
        tap.process(list.unsafeMutablePointer, frameCount: 1_024)   // must simply return
    }

    // MARK: - Cost

    /// What the new stages cost per render buffer. Reported, and bounded by the
    /// real-time budget of a 1,024-frame buffer at 48 kHz (21.3 ms) — which even
    /// this unoptimised Debug build must beat by a wide margin. Device numbers
    /// (optimised, on the real render thread) are the ones that matter and need
    /// Instruments.
    func test_cost_ofTheSpeechEffects_perBuffer() {
        let input = Self.speechLikeSignal(channels: 2, seconds: 10)
        let buffers = Double(input[0].count) / Double(Self.blockSize)
        func microsecondsPerBuffer(_ effects: Effects) -> Double {
            let elapsed = ContinuousClock().measure { _ = Self.renderThroughTap(input, interleaved: false, effects: effects) }
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            return seconds * 1e6 / buffers
        }
        let off = microsecondsPerBuffer(Effects())
        let speech = microsecondsPerBuffer(Effects(voiceBoost: true, normalize: true))
        let all = microsecondsPerBuffer(Effects(trimSilence: true, volumeBoost: true, voiceBoost: true, normalize: true))
        let budget = Double(Self.blockSize) / Double(Self.sampleRate) * 1e6
        print("⟦speech-effects-cost⟧ µs per 1024-frame stereo buffer (Debug, includes harness copy): "
              + "off \(Int(off)), voiceBoost+normalize \(Int(speech)), all four \(Int(all)); budget \(Int(budget))")
        XCTAssertLessThan(speech, budget, "the speech effects cannot keep up with real time even in a test build")
    }
}
