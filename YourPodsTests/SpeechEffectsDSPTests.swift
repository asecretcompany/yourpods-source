import XCTest
@testable import YourPods

/// The DSP behind Voice Boost and Normalize Loudness, as pure
/// functions over synthetic buffers.
///
/// Same split as `AudioDSPTests`: everything here runs inside the
/// `MTAudioProcessingTap` process callback on a real-time thread, so it is plain
/// structs of `Float`s over caller-owned memory, and that is also what makes it
/// testable with no audio device. `AudioEffectsTapChainTests` covers the plumbing
/// (buffer lists, channel layouts, identity with the build-43 tap).
///
/// What these CANNOT tell you: whether it sounds good. "Subtle", "no pumping" and
/// "no distortion" are pinned here as measurable proxies — bounded gain, bounded
/// gain ripple, a bounded residual after removing the fundamental — and a human
/// ear on a device is still the verdict.
final class SpeechEffectsDSPTests: XCTestCase {

    private static let sampleRate: Float = 48_000

    // MARK: - Signal helpers

    private static func sine(hz: Float, peakDBFS: Float, seconds: Float,
                             sampleRate: Float = SpeechEffectsDSPTests.sampleRate) -> [Float] {
        let amplitude = powf(10, peakDBFS / 20)
        let count = Int(seconds * sampleRate)
        return (0..<count).map { amplitude * sinf(2 * .pi * hz * Float($0) / sampleRate) }
    }

    private static func rms<C: Collection>(_ samples: C) -> Float where C.Element == Float {
        guard !samples.isEmpty else { return 0 }
        return sqrtf(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
    }

    private static func dB(_ linear: Float) -> Float { 20 * log10f(max(linear, 1e-12)) }

    /// Peak level of a sine from its RMS — robust against where the window cuts the cycle.
    private static func sinePeakDBFS<C: Collection>(_ samples: C) -> Float where C.Element == Float {
        dB(rms(samples) * sqrtf(2))
    }

    private static func tail(_ x: [Float], seconds: Float, sampleRate: Float = SpeechEffectsDSPTests.sampleRate) -> ArraySlice<Float> {
        x.suffix(Int(seconds * sampleRate))
    }

    /// Runs equal-length channels through `body` one frame at a time, the way the tap does.
    private static func runFrames(_ planar: [[Float]],
                                  _ body: (UnsafeMutablePointer<Float>, Int) -> Void) -> [[Float]] {
        let channels = planar.count
        let frames = planar.first?.count ?? 0
        var out = planar
        var frame = [Float](repeating: 0, count: channels)
        frame.withUnsafeMutableBufferPointer { scratch in
            for f in 0..<frames {
                for c in 0..<channels { scratch[c] = planar[c][f] }
                body(scratch.baseAddress!, channels)
                for c in 0..<channels { out[c][f] = scratch[c] }
            }
        }
        return out
    }

    private static func voiceBoosted(_ planar: [[Float]], sampleRate: Float = SpeechEffectsDSPTests.sampleRate) -> [[Float]] {
        var processor = VoiceBoostProcessor(sampleRate: sampleRate, channelCount: planar.count)
        return runFrames(planar) { processor.process(frame: $0, channelCount: $1) }
    }

    private static func normalized(_ planar: [[Float]], sampleRate: Float = SpeechEffectsDSPTests.sampleRate) -> [[Float]] {
        var normalizer = LoudnessNormalizer(sampleRate: sampleRate, channelCount: planar.count)
        return runFrames(planar) { normalizer.process(frame: $0, channelCount: $1) }
    }

    /// Hostile material every stage must survive without clipping or producing NaN.
    private static var adversarialInputs: [(String, [Float])] {
        let n = 9_600
        return [
            ("silence",                Array(repeating: 0.0, count: n)),
            ("full-scale DC",          Array(repeating: 1.0, count: n)),
            ("negative full-scale DC", Array(repeating: -1.0, count: n)),
            ("already clipped",        (0..<n).map { _ in Float.random(in: -1...1) > 0 ? 1.0 : -1.0 }),
            ("full-scale square",      (0..<n).map { ($0 / 24) % 2 == 0 ? 1.0 : -1.0 }),
            ("alternating nyquist",    (0..<n).map { $0 % 2 == 0 ? Float(1.0) : Float(-1.0) }),
            ("full-scale 60 Hz hum",   sine(hz: 60, peakDBFS: 0, seconds: Float(n) / sampleRate)),
            ("full-scale 3 kHz",       sine(hz: 3_000, peakDBFS: 0, seconds: Float(n) / sampleRate)),
            ("isolated impulses",      (0..<n).map { $0 % 2_000 == 0 ? Float(1.0) : 0 }),
            ("denormals",              Array(repeating: 1e-40, count: n)),
            ("over unity",             Array(repeating: 4.0, count: n)),
            ("quiet then full-scale",  Array(repeating: Float(0.001), count: n / 2) + Array(repeating: Float(1.0), count: n / 2)),
        ]
    }

    // MARK: - Biquads

    /// ITU-R BS.1770-4, Table 1 and Table 2 — the K-weighting coefficients at 48 kHz.
    /// Deriving them for any rate (so 44.1 kHz material is weighted correctly) must
    /// still reproduce the published table at the rate the table was written for.
    func test_kWeighting_at48kHz_reproducesTheITUTable() {
        let shelf = BiquadCoefficients.kWeightingShelf(sampleRate: 48_000)
        XCTAssertEqual(shelf.b0, 1.53512485958697, accuracy: 1e-5)
        XCTAssertEqual(shelf.b1, -2.69169618940638, accuracy: 1e-5)
        XCTAssertEqual(shelf.b2, 1.19839281085285, accuracy: 1e-5)
        XCTAssertEqual(shelf.a1, -1.69065929318241, accuracy: 1e-5)
        XCTAssertEqual(shelf.a2, 0.73248077421585, accuracy: 1e-5)

        let highPass = BiquadCoefficients.kWeightingHighPass(sampleRate: 48_000)
        XCTAssertEqual(highPass.b0, 1, accuracy: 1e-6)
        XCTAssertEqual(highPass.b1, -2, accuracy: 1e-6)
        XCTAssertEqual(highPass.b2, 1, accuracy: 1e-6)
        XCTAssertEqual(highPass.a1, -1.99004745483398, accuracy: 1e-5)
        XCTAssertEqual(highPass.a2, 0.99007225036621, accuracy: 1e-5)
    }

    /// The −0.691 in the LUFS formula exists to cancel K-weighting's gain at 997 Hz.
    /// If the per-rate derivation drifted, every normalized episode would be off by
    /// that drift at that sample rate.
    func test_kWeighting_gainAt997Hz_isTheSameAtEveryCommonSampleRate() {
        for rate in [22_050.0, 44_100.0, 48_000.0, 96_000.0] {
            let total = BiquadCoefficients.kWeightingShelf(sampleRate: rate).magnitudeDB(atHz: 997, sampleRate: rate)
                + BiquadCoefficients.kWeightingHighPass(sampleRate: rate).magnitudeDB(atHz: 997, sampleRate: rate)
            // ±0.05 dB: the bilinear transform warps 997 Hz slightly differently at
            // each rate (0.720 at 22.05 kHz, 0.674 at 96 kHz) — far below audibility.
            XCTAssertEqual(total, 0.691, accuracy: 0.05, "K-weighting at 997 Hz, \(rate) Hz")
        }
    }

    func test_voiceBoostHighPass_isMinus3dBAtItsCorner_atEveryCommonSampleRate() {
        for rate in [16_000.0, 22_050.0, 44_100.0, 48_000.0, 96_000.0] {
            let hp = VoiceBoostProcessor(sampleRate: Float(rate), channelCount: 1).highPass
            XCTAssertEqual(hp.magnitudeDB(atHz: VoiceBoostProcessor.highPassHz, sampleRate: rate), -3.01, accuracy: 0.1,
                           "the rumble filter's corner moved at \(rate) Hz")
            XCTAssertEqual(hp.magnitudeDB(atHz: 1_000, sampleRate: rate), 0, accuracy: 0.1,
                           "speech must pass the rumble filter untouched at \(rate) Hz")
            XCTAssertLessThan(hp.magnitudeDB(atHz: 30, sampleRate: rate), -14,
                              "30 Hz rumble must actually be cut at \(rate) Hz")
        }
    }

    func test_presence_liftsAround3kHz_andLeavesLowFrequenciesAlone() {
        for rate in [22_050.0, 44_100.0, 48_000.0] {
            let presence = VoiceBoostProcessor(sampleRate: Float(rate), channelCount: 1).presence
            XCTAssertEqual(presence.magnitudeDB(atHz: VoiceBoostProcessor.presenceHz, sampleRate: rate),
                           VoiceBoostProcessor.presenceGainDB, accuracy: 0.1, "\(rate) Hz")
            XCTAssertLessThan(abs(presence.magnitudeDB(atHz: 200, sampleRate: rate)), 0.5,
                              "a presence lift must not turn into a bass boost (\(rate) Hz)")
        }
    }

    /// EDGE: a bogus processing format must degrade to a pass-through, never to
    /// NaN coefficients — NaN in a recursive filter is permanent silence.
    func test_EDGE_filtersAtADegenerateSampleRate_passThrough() {
        for rate in [0.0, -48_000.0, .nan, .infinity] {
            XCTAssertEqual(BiquadCoefficients.highPass(cutoffHz: 80, q: 0.7071, sampleRate: rate), .passthrough, "\(rate)")
            XCTAssertEqual(BiquadCoefficients.peaking(centerHz: 3_000, q: 0.8, gainDB: 3, sampleRate: rate), .passthrough, "\(rate)")
            XCTAssertEqual(BiquadCoefficients.kWeightingShelf(sampleRate: rate), .passthrough, "\(rate)")
            XCTAssertEqual(BiquadCoefficients.kWeightingHighPass(sampleRate: rate), .passthrough, "\(rate)")
        }
    }

    /// EDGE: at 4 kHz the presence band (3 kHz) is above Nyquist. The design must
    /// clamp rather than hand the render thread an unstable filter.
    func test_EDGE_aBandAboveNyquist_isClampedAndStable() {
        let peak = BiquadCoefficients.peaking(centerHz: 3_000, q: 0.8, gainDB: 3, sampleRate: 4_000)
        var state = BiquadState()
        var last: Float = 0
        for n in 0..<20_000 { last = state.process(n == 0 ? 1 : 0, peak) }
        XCTAssertFalse(last.isNaN)
        XCTAssertLessThan(abs(last), 1e-6, "the impulse response must decay — the filter is stable")
    }

    /// The transposed direct-form II state update must compute the same difference
    /// equation as the textbook direct form I.
    func test_biquadState_computesTheDifferenceEquation() {
        let c = BiquadCoefficients.peaking(centerHz: 1_000, q: 0.7, gainDB: 6, sampleRate: 48_000)
        var state = BiquadState()
        var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
        for _ in 0..<4_800 {
            let x = Float.random(in: -1...1)
            let reference = c.b0 * x + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2
            let y = state.process(x, c)
            XCTAssertEqual(y, reference, accuracy: 1e-4)
            x2 = x1; x1 = x; y2 = y1; y1 = reference
        }
    }

    // MARK: - Peak limiter

    func test_peakLimiter_neverLetsAPeakThroughTheCeiling() {
        var limiter = PeakLimiter(ceilingDBFS: -1, releaseSeconds: 0.08, sampleRate: Self.sampleRate)
        for _ in 0..<48_000 {
            let peak = Float.random(in: 0...8)
            XCTAssertLessThanOrEqual(peak * limiter.gain(forPeak: peak), limiter.ceiling * (1 + 1e-6))
        }
    }

    func test_peakLimiter_isExactlyUnity_belowTheCeiling() {
        var limiter = PeakLimiter(ceilingDBFS: -1, releaseSeconds: 0.08, sampleRate: Self.sampleRate)
        for _ in 0..<4_800 {
            XCTAssertEqual(limiter.gain(forPeak: Float.random(in: 0...0.8)), 1,
                           "a limiter that touches material under its ceiling is a compressor")
        }
    }

    // MARK: - Voice Boost

    /// Rumble goes, speech stays. Compared as a RATIO against a 1 kHz tone at the
    /// same level, so the compressor's makeup gain cancels out and only the tone
    /// shaping is measured.
    func test_voiceBoost_cutsRumble_relativeToSpeech() {
        let rumble = Self.voiceBoosted([Self.sine(hz: 40, peakDBFS: -20, seconds: 1)])[0]
        let speech = Self.voiceBoosted([Self.sine(hz: 1_000, peakDBFS: -20, seconds: 1)])[0]
        let relative = Self.sinePeakDBFS(Self.tail(speech, seconds: 0.5)) - Self.sinePeakDBFS(Self.tail(rumble, seconds: 0.5))
        XCTAssertGreaterThan(relative, 9, "40 Hz rumble must end up well below speech-band material of the same level")
    }

    func test_voiceBoost_liftsPresence_relativeToLowMids() {
        let presence = Self.voiceBoosted([Self.sine(hz: 3_000, peakDBFS: -36, seconds: 1)])[0]
        let lowMid = Self.voiceBoosted([Self.sine(hz: 300, peakDBFS: -36, seconds: 1)])[0]
        let relative = Self.sinePeakDBFS(Self.tail(presence, seconds: 0.5)) - Self.sinePeakDBFS(Self.tail(lowMid, seconds: 0.5))
        XCTAssertEqual(relative, Float(VoiceBoostProcessor.presenceGainDB), accuracy: 1,
                       "the presence band must come up by about the designed lift, and no more")
    }

    /// The perceptual goal: a quiet voice comes forward relative to a loud one.
    func test_voiceBoost_bringsQuietSpeechForward() {
        let quietIn: Float = -40, loudIn: Float = -12
        let quiet = Self.sinePeakDBFS(Self.tail(Self.voiceBoosted([Self.sine(hz: 1_000, peakDBFS: quietIn, seconds: 1)])[0], seconds: 0.5))
        let loud = Self.sinePeakDBFS(Self.tail(Self.voiceBoosted([Self.sine(hz: 1_000, peakDBFS: loudIn, seconds: 1)])[0], seconds: 0.5))
        XCTAssertGreaterThan(quiet, quietIn, "quiet speech must get louder")
        XCTAssertLessThan(loud - quiet, (loudIn - quietIn) - 3,
                          "the gap between loud and quiet speech must shrink by at least 3 dB")
        XCTAssertGreaterThan(loud, quiet, "compression narrows the gap; it must never reverse it")
    }

    /// Subtle means bounded. Whatever the level, speech-band material moves by a
    /// few dB, not by the +9 dB makeup Volume Boost applies.
    func test_voiceBoost_isSubtle_atEveryLevel() {
        for level: Float in [-50, -40, -30, -20, -12, -6] {
            let out = Self.sinePeakDBFS(Self.tail(Self.voiceBoosted([Self.sine(hz: 1_000, peakDBFS: level, seconds: 1)])[0], seconds: 0.5))
            XCTAssertLessThan(abs(out - level), 5, "Voice Boost moved a \(level) dBFS voice by \(out - level) dB")
        }
    }

    /// A stand-in for "never distorts": after the fundamental is removed, what is
    /// left of a steady mid-level tone must be at least 40 dB down (THD+N < 1%).
    func test_voiceBoost_doesNotDistortASteadyVoice() {
        let hz: Float = 1_000
        let out = Array(Self.tail(Self.voiceBoosted([Self.sine(hz: hz, peakDBFS: -20, seconds: 1)])[0], seconds: 0.5))
        // Least-squares fit of a sin + cos at the fundamental, then measure the residual.
        var ss: Float = 0, sc: Float = 0, cc: Float = 0, ys: Float = 0, yc: Float = 0
        for (n, y) in out.enumerated() {
            let w = 2 * Float.pi * hz * Float(n) / Self.sampleRate
            let s = sinf(w), c = cosf(w)
            ss += s * s; sc += s * c; cc += c * c; ys += y * s; yc += y * c
        }
        let det = ss * cc - sc * sc
        let a = (ys * cc - yc * sc) / det, b = (yc * ss - ys * sc) / det
        let residual = out.enumerated().map { n, y -> Float in
            let w = 2 * Float.pi * hz * Float(n) / Self.sampleRate
            return y - (a * sinf(w) + b * cosf(w))
        }
        let ratio = Self.dB(Self.rms(residual)) - Self.dB(Self.rms(out))
        XCTAssertLessThan(ratio, -40, "residual after removing the fundamental is \(ratio) dB — that is audible distortion")
    }

    /// **The property that matters**, same as Volume Boost's: whatever goes in,
    /// nothing comes out above the ceiling, and nothing comes out NaN.
    func test_voiceBoost_noOutputSampleExceedsTheCeiling_forAdversarialInput() {
        let ceiling = VoiceBoostProcessor.ceilingLinear
        for (name, input) in Self.adversarialInputs {
            for channel in Self.voiceBoosted([input, input.map { -$0 }]) {
                for (index, sample) in channel.enumerated() {
                    XCTAssertFalse(sample.isNaN || sample.isInfinite, "\(name): sample \(index) is \(sample)")
                    XCTAssertLessThanOrEqual(abs(sample), ceiling + 1e-6, "\(name): sample \(index) = \(sample) breached the ceiling")
                }
            }
        }
    }

    func test_voiceBoost_silenceStaysSilent() {
        for sample in Self.voiceBoosted([Array(repeating: 0, count: 4_800)])[0] {
            XCTAssertEqual(sample, 0, "makeup gain must not manufacture noise from digital black")
        }
    }

    /// Filters are per channel: a silent channel next to a loud one stays silent.
    /// A filter state shared across channels would bleed one into the other.
    func test_voiceBoost_keepsChannelsSeparate() {
        let out = Self.voiceBoosted([Self.sine(hz: 1_000, peakDBFS: -12, seconds: 0.5), Array(repeating: 0, count: 24_000)])
        XCTAssertTrue(out[1].allSatisfy { $0 == 0 }, "the silent channel picked up signal from its neighbour")
    }

    // MARK: - Normalize Loudness

    private static let targetPeakDBFS: Float = LoudnessNormalizer.targetLUFS   // a 997 Hz stereo sine at P dBFS reads P LUFS

    func test_loudnessUnits_roundTrip() {
        for lufs: Float in [-40, -23, -16, -9] {
            XCTAssertEqual(LoudnessNormalizer.lufs(forMeanSquare: LoudnessNormalizer.meanSquare(forLUFS: lufs)), lufs, accuracy: 1e-3)
        }
    }

    /// Between episodes: a quiet one and a loud one both land on the target, and
    /// so within a dB or two of each other.
    func test_normalize_bringsQuietAndLoudEpisodes_toTheSameLevel() {
        var landed: [Float] = []
        for input: Float in [-26, -6] {
            let tone = Self.sine(hz: 997, peakDBFS: input, seconds: 12)
            let out = Self.normalized([tone, tone])
            let level = Self.sinePeakDBFS(Self.tail(out[0], seconds: 2))
            XCTAssertEqual(level, Self.targetPeakDBFS, accuracy: 1, "a \(input) LUFS episode settled at \(level)")
            landed.append(level)
        }
        XCTAssertLessThan(abs(landed[0] - landed[1]), 1.5, "episodes 20 dB apart must end up at the same loudness")
    }

    /// Same target at other sample rates — the K-weighting is derived per rate.
    func test_normalize_hitsTheSameTarget_atOtherSampleRates() {
        for rate: Float in [44_100, 96_000] {
            let tone = Self.sine(hz: 997, peakDBFS: -24, seconds: 10, sampleRate: rate)
            let out = Self.normalized([tone, tone], sampleRate: rate)
            XCTAssertEqual(Self.sinePeakDBFS(Self.tail(out[0], seconds: 2, sampleRate: rate)), Self.targetPeakDBFS, accuracy: 1,
                           "\(rate) Hz")
        }
    }

    /// Mono counts as if played on two speakers (Apple's −16 stereo / −19 mono
    /// podcast guidance), so a mono and a stereo master of the same programme land
    /// at the same perceived level.
    func test_normalize_treatsMonoAsPlayedOnTwoSpeakers() {
        let tone = Self.sine(hz: 997, peakDBFS: -24, seconds: 10)
        let mono = Self.sinePeakDBFS(Self.tail(Self.normalized([tone])[0], seconds: 2))
        let stereo = Self.sinePeakDBFS(Self.tail(Self.normalized([tone, tone])[0], seconds: 2))
        XCTAssertEqual(mono, stereo, accuracy: 0.5)
    }

    /// No jump at the start of an episode: the rider starts at unity and moves.
    func test_normalize_startsAtUnityGain() {
        let tone = Self.sine(hz: 997, peakDBFS: -30, seconds: 0.02)
        let out = Self.normalized([tone, tone])[0]
        XCTAssertEqual(Self.sinePeakDBFS(out), -30, accuracy: 0.5, "the first 20 ms must play at the level it arrived at")
    }

    /// Slow is the point — but not so slow a quiet episode spends half a minute
    /// fading in. The warm-up gets it to within 2 dB in a few seconds.
    func test_normalize_convergesWithinAFewSeconds_atTheStartOfAnEpisode() {
        let tone = Self.sine(hz: 997, peakDBFS: -26, seconds: 4)
        let out = Self.normalized([tone, tone])[0]
        let atFourSeconds = Self.sinePeakDBFS(Self.tail(out, seconds: 0.25))
        XCTAssertEqual(atFourSeconds, Self.targetPeakDBFS, accuracy: 2)
    }

    /// Within an episode: a step of +20 dB is ridden back down to the target —
    /// slowly (no instant snap) and without a sample over the ceiling.
    func test_normalize_ridesALevelChangeWithinAnEpisode_slowlyAndSafely() {
        let quiet = Self.sine(hz: 997, peakDBFS: -26, seconds: 12)
        let loud = Self.sine(hz: 997, peakDBFS: -6, seconds: 12)
        let tone = quiet + loud
        let out = Self.normalized([tone, tone])[0]

        let stepIndex = quiet.count
        let justAfter = out[(stepIndex + Int(0.15 * Self.sampleRate))..<(stepIndex + Int(0.25 * Self.sampleRate))]
        XCTAssertGreaterThan(Self.sinePeakDBFS(justAfter), Self.targetPeakDBFS + 5,
                             "the rider snapped to the new level in 150 ms — that is pumping, not riding")
        XCTAssertEqual(Self.sinePeakDBFS(Self.tail(out, seconds: 2)), Self.targetPeakDBFS, accuracy: 1,
                       "…but it must get there")
        XCTAssertLessThanOrEqual(out.map(abs).max() ?? 0, LoudnessNormalizer.ceilingLinear + 1e-6)
    }

    /// No pumping on speech rhythm: syllable-rate amplitude modulation must not
    /// modulate the gain. Measured directly as output/input, which for this stage
    /// is exactly the applied gain.
    func test_normalize_doesNotPumpOnSyllableRhythm() {
        let count = Int(12 * Self.sampleRate)
        let carrier = Self.sine(hz: 997, peakDBFS: -22, seconds: 12)
        let input = (0..<count).map { n -> Float in
            carrier[n] * (1 + 0.8 * sinf(2 * .pi * 4 * Float(n) / Self.sampleRate)) / 1.8   // 4 Hz, 80% deep
        }
        let out = Self.normalized([input, input])[0]
        var gains: [Float] = []
        for n in (count - Int(3 * Self.sampleRate))..<count where abs(input[n]) > 0.01 {
            gains.append(Self.dB(out[n] / input[n]))
        }
        let swing = (gains.max() ?? 0) - (gains.min() ?? 0)
        XCTAssertLessThan(swing, 0.5, "the gain swung \(swing) dB with the syllables — that is audible pumping")
    }

    /// Pauses must not pull the gain up: otherwise every silence ends with a
    /// louder first word, and room tone swells in the gaps.
    func test_normalize_doesNotCreepUpDuringAPause() {
        let before = Self.sine(hz: 997, peakDBFS: -26, seconds: 10)
        let pause = (0..<Int(6 * Self.sampleRate)).map { _ in Float.random(in: -1...1) * 0.0003 }   // ≈ −70 dBFS room tone
        let after = Self.sine(hz: 997, peakDBFS: -26, seconds: 0.2)
        let tone = before + pause + after
        let out = Self.normalized([tone, tone])[0]

        let gainBefore = Self.sinePeakDBFS(out[(before.count - 4_800)..<before.count]) - (-26)
        let gainAfter = Self.sinePeakDBFS(Self.tail(out, seconds: 0.1)) - (-26)
        XCTAssertEqual(gainAfter, gainBefore, accuracy: 1, "the gain crept by \(gainAfter - gainBefore) dB across a pause")
    }

    /// The boost is bounded: near-silent programme is not dragged up to −16.
    func test_normalize_neverBoostsBeyondItsMaximum() {
        let tone = Self.sine(hz: 997, peakDBFS: -40, seconds: 12)
        let out = Self.normalized([tone, tone])[0]
        XCTAssertEqual(Self.sinePeakDBFS(Self.tail(out, seconds: 2)), -40 + LoudnessNormalizer.maxBoostDB, accuracy: 1)
    }

    func test_normalize_noOutputSampleExceedsTheCeiling_forAdversarialInput() {
        let ceiling = LoudnessNormalizer.ceilingLinear
        // Converge on quiet material first so the gain is well above unity when the
        // hostile input arrives — the worst case for a limiter.
        let primer = Self.sine(hz: 997, peakDBFS: -30, seconds: 6)
        for (name, input) in Self.adversarialInputs {
            let signal = primer + input
            for channel in Self.normalized([signal, signal.map { -$0 }]) {
                for (index, sample) in channel.enumerated() {
                    XCTAssertFalse(sample.isNaN || sample.isInfinite, "\(name): sample \(index) is \(sample)")
                    XCTAssertLessThanOrEqual(abs(sample), ceiling + 1e-6, "\(name): sample \(index) = \(sample) breached the ceiling")
                }
            }
        }
    }

    func test_normalize_silenceStaysSilent_andPolarityIsKept() {
        for sample in Self.normalized([Array(repeating: 0, count: 4_800)])[0] {
            XCTAssertEqual(sample, 0)
        }
        let input = (0..<9_600).map { Float($0) < 4_800 ? Float(0.05) : Float(-0.05) }
        for (n, sample) in Self.normalized([input])[0].enumerated() where abs(sample) > 1e-6 {
            XCTAssertEqual(sample.sign, input[n].sign, "sample \(n) changed sign")
        }
    }

    // MARK: - Denormals

    /// Every filter the effects design must come to rest at exactly zero once its
    /// input goes silent. Flushing each state word separately near the denormal
    /// floor zeroes one half of the state while the other is still live — an
    /// energy injection that, in a filter with poles near the unit circle (the
    /// 38 Hz K-weighting high-pass, the 80 Hz rumble filter), restarts the decay
    /// every time: a limit cycle around 1e-18 that never ends. Inaudible, but it
    /// means digital silence never returns to digital silence, and it feeds a
    /// subnormal `power` into the loudness rider on every sample.
    func test_everyDesignedFilter_settlesToExactZero_inDigitalSilence() {
        for rate in [44_100.0, 48_000.0] {
            let filters: [(String, BiquadCoefficients)] = [
                ("rumble high-pass", .highPass(cutoffHz: VoiceBoostProcessor.highPassHz, q: VoiceBoostProcessor.highPassQ, sampleRate: rate)),
                ("presence", .peaking(centerHz: VoiceBoostProcessor.presenceHz, q: VoiceBoostProcessor.presenceQ,
                                      gainDB: VoiceBoostProcessor.presenceGainDB, sampleRate: rate)),
                ("K-weighting shelf", .kWeightingShelf(sampleRate: rate)),
                ("K-weighting high-pass", .kWeightingHighPass(sampleRate: rate)),
            ]
            for (name, coefficients) in filters {
                var state = BiquadState()
                for n in 0..<Int(rate) { _ = state.process(0.5 * sinf(2 * .pi * 997 * Float(n) / Float(rate)), coefficients) }
                var nonZeroAfterTwoSeconds = 0
                for n in 0..<Int(4 * rate) {
                    let y = state.process(0, coefficients)
                    if n >= Int(2 * rate), y != 0 || state.stateForTesting.contains(where: { $0 != 0 }) {
                        nonZeroAfterTwoSeconds += 1
                    }
                }
                XCTAssertEqual(nonZeroAfterTwoSeconds, 0,
                               "\(name) @ \(Int(rate)) Hz never came to rest: still non-zero \(nonZeroAfterTwoSeconds) samples into silence, state \(state.stateForTesting)")
            }
        }
    }

    /// Long digital silence — an ad break, or exactly the gaps Trim Silence now
    /// catches — must leave no recursive state subnormal. A subnormal accumulator
    /// costs a denormal penalty on every render-thread sample it touches, and in
    /// Float a one-pole decaying by 1/2400 per sample does not even reach zero: once
    /// its per-step change falls below half an ulp it sticks, subnormal, for as
    /// long as the silence lasts. Checked at every 1,024-frame buffer boundary,
    /// on the normalizer alone and on the whole chain (both effects on).
    func test_noStateIsEverSubnormal_throughLongDigitalSilence() {
        var normalizer = LoudnessNormalizer(sampleRate: Self.sampleRate, channelCount: 2)
        var chain = SpeechEffectsChain(channelCount: 2, sampleRate: Self.sampleRate)
        let input = Self.sine(hz: 997, peakDBFS: -6, seconds: 3)
            + Array(repeating: Float(0), count: Int(32 * Self.sampleRate))
        var findings: [String] = []
        var checks = 0
        var nonSilentOutput = 0
        let settled = Int(5 * Self.sampleRate)   // 2 s into the silence
        var frame = [Float](repeating: 0, count: 2)
        frame.withUnsafeMutableBufferPointer { f in
            for (n, x) in input.enumerated() {
                f[0] = x; f[1] = 0.7 * x
                normalizer.process(frame: f.baseAddress!, channelCount: 2)
                f[0] = x; f[1] = -0.7 * x
                chain.process(frame: f.baseAddress!, channelCount: 2, voiceBoost: true, normalize: true)
                if n >= settled, f[0] != 0 || f[1] != 0 { nonSilentOutput += 1 }
                guard n % 1_024 == 1_023 else { continue }
                checks += 1
                let seconds = Float(n + 1) / Self.sampleRate
                for (name, state) in [("normalizer", normalizer.stateForTesting), ("chain", chain.stateForTesting)] {
                    if let index = state.firstIndex(where: \.isSubnormal) {
                        findings.append("\(name) state[\(index)] = \(state[index]) at \(seconds) s")
                    }
                }
            }
        }
        XCTAssertGreaterThan(checks, 1_000, "precondition: the silence was actually checked")
        XCTAssertEqual(nonSilentOutput, 0, "digital silence did not come back out as digital silence")
        XCTAssertTrue(findings.isEmpty,
                      "\(findings.count) buffer boundaries with subnormal state, first: \(findings.prefix(4))")
    }

    // MARK: - The chain the tap runs

    /// With both effects off the chain returns every frame bit for bit — the
    /// pure-function half of the "off means today's audio" guarantee.
    func test_chain_withBothEffectsOff_returnsEveryFrameBitForBit() {
        var chain = SpeechEffectsChain(channelCount: 2, sampleRate: Self.sampleRate)
        XCTAssertFalse(chain.isActive(voiceBoost: false, normalize: false))
        let input = (0..<2).map { _ in (0..<4_800).map { _ in Float.random(in: -1.2...1.2) } }
        let out = Self.runFrames(input) { chain.process(frame: $0, channelCount: $1, voiceBoost: false, normalize: false) }
        for c in 0..<2 {
            XCTAssertEqual(out[c].map(\.bitPattern), input[c].map(\.bitPattern), "channel \(c) was modified with both effects off")
        }
    }

    /// Switching an effect off fades it out, then the chain goes fully inactive and
    /// hands audio back untouched.
    func test_chain_afterAnEffectFadesOut_isInactiveAndUntouched() {
        var chain = SpeechEffectsChain(channelCount: 1, sampleRate: Self.sampleRate)
        let tone = Self.sine(hz: 997, peakDBFS: -20, seconds: 0.5)
        _ = Self.runFrames([tone]) { chain.process(frame: $0, channelCount: $1, voiceBoost: true, normalize: true) }
        XCTAssertTrue(chain.isActive(voiceBoost: false, normalize: false), "a fade-out is still in progress")
        _ = Self.runFrames([tone]) { chain.process(frame: $0, channelCount: $1, voiceBoost: false, normalize: false) }
        XCTAssertFalse(chain.isActive(voiceBoost: false, normalize: false), "the fade must finish")
        let after = Self.runFrames([tone]) { chain.process(frame: $0, channelCount: $1, voiceBoost: false, normalize: false) }
        XCTAssertEqual(after[0].map(\.bitPattern), tone.map(\.bitPattern))
    }

    /// Turning Normalize off while it is holding +10 dB must not drop the level in
    /// one sample. Measured as the largest change in level between consecutive 1 ms
    /// windows across the switch.
    func test_chain_switchingAnEffectOff_doesNotStepTheLevel() {
        var chain = SpeechEffectsChain(channelCount: 1, sampleRate: Self.sampleRate)
        let converge = Self.sine(hz: 997, peakDBFS: -26, seconds: 8)
        _ = Self.runFrames([converge]) { chain.process(frame: $0, channelCount: $1, voiceBoost: false, normalize: true) }
        let tail = Self.sine(hz: 997, peakDBFS: -26, seconds: 0.2)
        let out = Self.runFrames([tail]) { chain.process(frame: $0, channelCount: $1, voiceBoost: false, normalize: false) }[0]

        let window = Int(0.001 * Self.sampleRate)
        var levels: [Float] = []
        var start = 0
        while start + window <= out.count {
            levels.append(Self.dB(out[start..<(start + window)].map(abs).max() ?? 0))
            start += window
        }
        let steps = zip(levels, levels.dropFirst()).map { abs($1 - $0) }
        XCTAssertLessThan(steps.max() ?? 0, 1.5, "switching off stepped the level by \(steps.max() ?? 0) dB in 1 ms")
        XCTAssertEqual(levels.last ?? 0, -26, accuracy: 0.5, "…and it must end up back at the unprocessed level")
    }

    /// Re-engaging forgets stale state: a rider that last saw loud material must
    /// not greet quiet material with −10 dB of leftover gain.
    func test_chain_reEngaging_startsFromCleanState() {
        var chain = SpeechEffectsChain(channelCount: 1, sampleRate: Self.sampleRate)
        let loud = Self.sine(hz: 997, peakDBFS: -6, seconds: 8)
        _ = Self.runFrames([loud]) { chain.process(frame: $0, channelCount: $1, voiceBoost: false, normalize: true) }
        let gap = Self.sine(hz: 997, peakDBFS: -26, seconds: 0.2)
        _ = Self.runFrames([gap]) { chain.process(frame: $0, channelCount: $1, voiceBoost: false, normalize: false) }
        let quiet = Self.sine(hz: 997, peakDBFS: -26, seconds: 0.1)
        let out = Self.runFrames([quiet]) { chain.process(frame: $0, channelCount: $1, voiceBoost: false, normalize: true) }[0]
        XCTAssertEqual(Self.sinePeakDBFS(Self.tail(out, seconds: 0.03)), -26, accuracy: 1.5,
                       "re-enabling Normalize resumed the old episode's −10 dB instead of starting at unity")
    }
}
