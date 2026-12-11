import Foundation

/// Pure DSP behind Voice Boost and Normalize Loudness.
///
/// ⚠️ Same contract as `AudioDSP.swift`: everything here with `process` in its
/// name runs inside `MTAudioProcessingTap`'s process callback, on a **real-time
/// audio thread**. No allocation, no locks, no `Logger`, no Swift runtime
/// metadata work, no protocols or existentials of our own on that path. Plain
/// structs of `Float`s over caller-owned memory and arrays sized in advance.
///
/// **Every coefficient is computed off the audio thread.** Filter coefficients,
/// time constants and per-channel state are built in the initialisers, which the
/// tap calls from its `prepare` callback (not real-time) — and again whenever
/// the processing format changes, which is how a sample-rate change is handled.
/// `process` only reads stored `Float`s. `reset()` zeroes state in place; it
/// computes nothing and allocates nothing, so it is safe on the render thread.
///
/// Constants are tuned for spoken word and are deliberately **not** synced —
/// implementation detail, not contract, like Volume Boost's (per the Trim Silence
/// and Volume Boost design). They need a human ear on a device;
/// `SpeechEffectsDSPTests` pins only the measurable properties.
extension AudioDSP {
    /// A processing format's sample rate, or 48 kHz when the format reports
    /// something unusable. Filters designed for the wrong rate are merely off;
    /// filters designed for NaN are permanent silence.
    static func usableSampleRate(_ rate: Float) -> Float {
        rate.isFinite && rate > 0 ? rate : 48_000
    }

    /// The last line of defence, and NaN-safe: ±∞ lands on the ceiling and NaN
    /// becomes silence rather than propagating into the output device.
    @inline(__always)
    static func clampToCeiling(_ sample: Float, _ ceiling: Float) -> Float {
        if sample > ceiling { return ceiling }
        if sample < -ceiling { return -ceiling }
        return sample.isNaN ? 0 : sample
    }

    /// Per-frame one-pole smoothing factor: the fraction of the remaining
    /// distance covered each frame, so a step is ~63% complete after `seconds`.
    static func smoothingFactor(seconds: Float, sampleRate: Float) -> Float {
        guard seconds > 0 else { return 1 }
        return 1 - expf(-1 / (seconds * usableSampleRate(sampleRate)))
    }
}

// MARK: - Biquad

/// One second-order IIR section, normalised so `a0 == 1`.
///
/// Designed in `Double` (the RBJ cookbook and ITU-R BS.1770 formulas), stored as
/// `Float` for the render thread. A design request the rate cannot honour — a
/// non-finite or non-positive sample rate — returns `.passthrough` rather than
/// NaN coefficients, because NaN in a recursive filter is silence for the rest of
/// the episode.
struct BiquadCoefficients: Equatable {
    var b0: Float
    var b1: Float
    var b2: Float
    var a1: Float
    var a2: Float

    static let passthrough = BiquadCoefficients(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    /// RBJ cookbook high-pass.
    static func highPass(cutoffHz: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        guard let w0 = angularFrequency(cutoffHz, sampleRate: sampleRate), q > 0, q.isFinite else { return .passthrough }
        let cosW = cos(w0), alpha = sin(w0) / (2 * q)
        return normalised(b0: (1 + cosW) / 2, b1: -(1 + cosW), b2: (1 + cosW) / 2,
                          a0: 1 + alpha, a1: -2 * cosW, a2: 1 - alpha)
    }

    /// RBJ cookbook peaking EQ: `gainDB` at `centerHz`, unity far from it.
    static func peaking(centerHz: Double, q: Double, gainDB: Double, sampleRate: Double) -> BiquadCoefficients {
        guard let w0 = angularFrequency(centerHz, sampleRate: sampleRate), q > 0, q.isFinite, gainDB.isFinite
        else { return .passthrough }
        let a = pow(10, gainDB / 40)
        let cosW = cos(w0), alpha = sin(w0) / (2 * q)
        return normalised(b0: 1 + alpha * a, b1: -2 * cosW, b2: 1 - alpha * a,
                          a0: 1 + alpha / a, a1: -2 * cosW, a2: 1 - alpha / a)
    }

    /// ITU-R BS.1770-4 K-weighting, stage 1 (the head's high shelf), derived for
    /// any rate from its analogue prototype — libebur128's formulation — so it
    /// reproduces the recommendation's 48 kHz table and is right at 44.1 kHz too.
    static func kWeightingShelf(sampleRate: Double) -> BiquadCoefficients {
        let f0 = 1_681.974450955533, gainDB = 3.999843853973347, q = 0.7071752369554196
        guard isUsable(sampleRate), f0 < 0.5 * sampleRate else { return .passthrough }
        let k = tan(.pi * f0 / sampleRate)
        let vh = pow(10, gainDB / 20)
        let vb = pow(vh, 0.4996667741545416)
        return normalised(b0: vh + vb * k / q + k * k, b1: 2 * (k * k - vh), b2: vh - vb * k / q + k * k,
                          a0: 1 + k / q + k * k, a1: 2 * (k * k - 1), a2: 1 - k / q + k * k)
    }

    /// K-weighting stage 2, the RLB high-pass. The numerator is (1, −2, 1)
    /// un-normalised, exactly as the recommendation's own table has it.
    static func kWeightingHighPass(sampleRate: Double) -> BiquadCoefficients {
        let f0 = 38.13547087602444, q = 0.5003270373238773
        guard isUsable(sampleRate), f0 < 0.5 * sampleRate else { return .passthrough }
        let k = tan(.pi * f0 / sampleRate)
        let a0 = 1 + k / q + k * k
        return BiquadCoefficients(b0: 1, b1: -2, b2: 1,
                                  a1: Float(2 * (k * k - 1) / a0), a2: Float((1 - k / q + k * k) / a0))
    }

    /// Magnitude response at `frequency`, in dB. For tests and documentation —
    /// never called on the render thread.
    func magnitudeDB(atHz frequency: Double, sampleRate: Double) -> Double {
        let w = 2 * Double.pi * frequency / sampleRate
        let c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w)
        let nr = Double(b0) + Double(b1) * c1 + Double(b2) * c2
        let ni = -(Double(b1) * s1 + Double(b2) * s2)
        let dr = 1 + Double(a1) * c1 + Double(a2) * c2
        let di = -(Double(a1) * s1 + Double(a2) * s2)
        return 10 * log10((nr * nr + ni * ni) / (dr * dr + di * di))
    }

    private static func isUsable(_ sampleRate: Double) -> Bool { sampleRate.isFinite && sampleRate > 0 }

    /// Clamped below Nyquist (0.45 fs) so a band the rate cannot represent — the
    /// 3 kHz presence band on 4 kHz audio — degrades to a lower, stable band.
    private static func angularFrequency(_ hz: Double, sampleRate: Double) -> Double? {
        guard isUsable(sampleRate), hz.isFinite, hz > 0 else { return nil }
        return 2 * .pi * min(hz, 0.45 * sampleRate) / sampleRate
    }

    private static func normalised(b0: Double, b1: Double, b2: Double,
                                   a0: Double, a1: Double, a2: Double) -> BiquadCoefficients {
        BiquadCoefficients(b0: Float(b0 / a0), b1: Float(b1 / a0), b2: Float(b2 / a0),
                           a1: Float(a1 / a0), a2: Float(a2 / a0))
    }
}

/// One channel's filter memory (transposed direct form II).
struct BiquadState {
    private var z1: Float = 0
    private var z2: Float = 0

    @inline(__always)
    mutating func process(_ x: Float, _ c: BiquadCoefficients) -> Float {
        let y = c.b0 * x + z1
        // A non-finite input would poison the recursion for the rest of the
        // episode; drop it and start clean instead.
        guard y.isFinite else {
            z1 = 0; z2 = 0
            return 0
        }
        z1 = c.b1 * x - c.a1 * y + z2
        z2 = c.b2 * x - c.a2 * y
        // Flushed TOGETHER, never one at a time. Zeroing one half of a live state
        // is an energy injection: in a filter with poles near the unit circle (the
        // 38 Hz K-weighting high-pass) it restarted the decay forever — a limit
        // cycle at ~1e-18 that kept silence from ever returning to exact zero.
        if abs(z1) < AudioDSP.denormalFloor && abs(z2) < AudioDSP.denormalFloor {
            z1 = 0
            z2 = 0
        }
        return y
    }
}

// MARK: - Dynamics building blocks

/// Soft-knee downward compression plus makeup gain — the same curve as
/// `DynamicsProcessor.gain(forEnvelope:)`, parameterised. (Volume Boost keeps
/// its own copy untouched; its output is pinned bit-for-bit.)
struct CompressorCurve {
    let thresholdDB: Float
    let ratio: Float
    let kneeDB: Float
    let makeupDB: Float

    /// Linear gain for an envelope. Always positive, so polarity is kept; unity
    /// on silence, so makeup never manufactures noise from digital black.
    @inline(__always)
    func gain(forEnvelope envelope: Float) -> Float {
        guard envelope > AudioDSP.denormalFloor else { return 1 }
        let overshoot = 20 * log10f(envelope) - thresholdDB
        let halfKnee = kneeDB / 2
        let slope = 1 - 1 / ratio
        let reductionDB: Float
        if overshoot <= -halfKnee {
            reductionDB = 0
        } else if overshoot >= halfKnee {
            reductionDB = overshoot * slope
        } else {
            let x = overshoot + halfKnee
            reductionDB = slope * x * x / (2 * kneeDB)
        }
        return powf(10, (makeupDB - reductionDB) / 20)
    }
}

/// Peak limiter with instant attack and exponential release — the "never clips"
/// guarantee for each new stage.
///
/// The envelope jumps to any peak immediately, so `peak × gain` can never exceed
/// the ceiling; it then relaxes over `releaseSeconds`, so the gain recovers
/// smoothly instead of chattering. Without lookahead the very first samples of a
/// new peak are caught rather than anticipated — a softer event than clipping,
/// and rare at these stages' levels. A lookahead limiter (a short per-channel
/// delay line) is the refinement if device listening finds it audible.
struct PeakLimiter {
    let ceiling: Float
    private let releaseCoefficient: Float
    private(set) var envelope: Float = 0

    init(ceilingDBFS: Float, releaseSeconds: Float, sampleRate: Float) {
        ceiling = AudioDSP.linear(fromDBFS: ceilingDBFS)
        releaseCoefficient = releaseSeconds > 0
            ? expf(-1 / (releaseSeconds * AudioDSP.usableSampleRate(sampleRate)))
            : 0
    }

    @inline(__always)
    mutating func gain(forPeak peak: Float) -> Float {
        let decayed = envelope * releaseCoefficient
        envelope = peak > decayed ? peak : decayed
        if envelope < AudioDSP.denormalFloor { envelope = 0 }
        return envelope > ceiling ? ceiling / envelope : 1
    }

    mutating func reset() { envelope = 0 }
}

// MARK: - Voice Boost

/// Speech clarity: rumble high-pass → broad presence lift → light, stereo-linked
/// compressor → −1 dBFS peak limiter.
///
/// Subtle by construction: the compressor is 2:1 with a wide knee, and its
/// makeup is chosen so ordinary speech (envelope ≈ −12 dBFS) comes out at unity —
/// quiet speech gains up to ≈ +4 dB, loud speech loses ≈ 3 dB. Measured bounds are
/// pinned in `SpeechEffectsDSPTests` (never more than 5 dB either way).
struct VoiceBoostProcessor {
    /// 80 Hz, 2nd-order Butterworth (Q 0.7071, maximally flat — no bump above the
    /// corner). Removes handling noise, HVAC and plosive thumps; the lowest male
    /// fundamentals (~85 Hz) sit above the corner.
    static let highPassHz: Double = 80
    static let highPassQ: Double = 0.7071
    /// +3 dB at 3 kHz, Q 0.8 (~1.7 octaves): the consonant/intelligibility band,
    /// lifted broadly so it reads as clarity, not as a whistle or harshness.
    static let presenceHz: Double = 3_000
    static let presenceQ: Double = 0.8
    static let presenceGainDB: Double = 3
    /// −20 dBFS threshold, 2:1, 10 dB knee, +4 dB makeup → unity at −12 dBFS.
    static let compressor = CompressorCurve(thresholdDB: -20, ratio: 2, kneeDB: 10, makeupDB: 4)
    /// Syllabic, not per-cycle: 10 ms attack catches onsets, 200 ms release rides
    /// words rather than modulating inside them (which would be distortion).
    static let attackSeconds: Float = 0.010
    static let releaseSeconds: Float = 0.200
    static let ceilingDBFS: Float = -1
    static let ceilingLinear: Float = AudioDSP.linear(fromDBFS: ceilingDBFS)
    static let limiterReleaseSeconds: Float = 0.080

    let highPass: BiquadCoefficients
    let presence: BiquadCoefficients
    private var highPassStates: [BiquadState]
    private var presenceStates: [BiquadState]
    private var follower: EnvelopeFollower
    private var limiter: PeakLimiter

    /// NOT real-time: designs the filters and allocates per-channel state.
    init(sampleRate: Float, channelCount: Int) {
        let rate = AudioDSP.usableSampleRate(sampleRate)
        highPass = .highPass(cutoffHz: Self.highPassHz, q: Self.highPassQ, sampleRate: Double(rate))
        presence = .peaking(centerHz: Self.presenceHz, q: Self.presenceQ, gainDB: Self.presenceGainDB,
                            sampleRate: Double(rate))
        let channels = max(1, channelCount)
        highPassStates = Array(repeating: BiquadState(), count: channels)
        presenceStates = Array(repeating: BiquadState(), count: channels)
        follower = EnvelopeFollower(attackSeconds: Self.attackSeconds, releaseSeconds: Self.releaseSeconds,
                                    sampleRate: rate)
        limiter = PeakLimiter(ceilingDBFS: Self.ceilingDBFS, releaseSeconds: Self.limiterReleaseSeconds,
                              sampleRate: rate)
    }

    /// Real-time safe: zeroes state in place.
    mutating func reset() {
        for c in highPassStates.indices {
            highPassStates[c] = BiquadState()
            presenceStates[c] = BiquadState()
        }
        follower.reset()
        limiter.reset()
    }

    /// One frame (one sample per channel), in place. Filters are per channel;
    /// the gain is linked across channels so the stereo image never moves.
    @inline(__always)
    mutating func process(frame: UnsafeMutablePointer<Float>, channelCount: Int) {
        let channels = min(channelCount, highPassStates.count)
        var peak: Float = 0
        for c in 0..<channels {
            let toned = presenceStates[c].process(highPassStates[c].process(frame[c], highPass), presence)
            frame[c] = toned
            let magnitude = abs(toned)
            if magnitude > peak { peak = magnitude }
        }
        let compression = Self.compressor.gain(forEnvelope: follower.process(peak))
        let gain = compression * limiter.gain(forPeak: peak * compression)
        for c in 0..<channels {
            frame[c] = AudioDSP.clampToCeiling(frame[c] * gain, Self.ceilingLinear)
        }
    }
}

// MARK: - Normalize Loudness

/// A slow gain rider toward −16 LUFS (stereo-equivalent), with a −1 dBFS peak
/// limiter.
///
/// **Measurement.** K-weighted (BS.1770) mean power per channel, ×2, so a mono
/// stream counts as if played on two speakers — Apple's −16 LUFS stereo / −19
/// mono podcast guidance lands both at the same perceived level. It is an
/// exponentially weighted, gated *estimate*, not a compliant meter: "−16 LUFS-ish".
///
/// **Gating.** A fast (50 ms) activity detector gates the programme estimate at
/// −45 LUFS: pauses and room tone contribute nothing, so the gain holds through
/// silence instead of creeping up and greeting the next word too loud.
///
/// **Speed.** Programme loudness integrates over ~3 s (the BS.1770 short-term
/// window, as a one-pole); the gain then follows at 1.5 s when falling and 4 s
/// when rising. Double smoothing at seconds scale is what keeps syllable-rate
/// modulation out of the gain (no pumping). The first 2 s of gated audio use
/// faster constants (0.5 s / 0.75 s) so a quiet episode is not a 30-second fade-in.
///
/// **Range.** ±12 dB. Beyond that the material is either near-silence (which must
/// not be dragged up to speech level) or already broken.
struct LoudnessNormalizer {
    static let targetLUFS: Float = -16
    static let maxBoostDB: Float = 12
    static let maxCutDB: Float = 12
    static let gateLUFS: Float = -45
    static let activitySeconds: Float = 0.05
    static let programSeconds: Float = 3
    static let gainFallSeconds: Float = 1.5
    static let gainRiseSeconds: Float = 4
    static let warmUpSeconds: Float = 2
    static let warmUpProgramSeconds: Float = 0.5
    static let warmUpGainSeconds: Float = 0.75
    static let ceilingDBFS: Float = -1
    static let ceilingLinear: Float = AudioDSP.linear(fromDBFS: ceilingDBFS)
    static let limiterReleaseSeconds: Float = 0.100

    /// Stereo-equivalent LUFS ↔ K-weighted mean power per channel.
    static func meanSquare(forLUFS lufs: Float) -> Float { powf(10, (lufs + 0.691) / 10) / 2 }
    static func lufs(forMeanSquare meanSquare: Float) -> Float { -0.691 + 10 * log10f(2 * meanSquare) }

    private static let targetPower = meanSquare(forLUFS: targetLUFS)
    private static let gatePower = meanSquare(forLUFS: gateLUFS)
    private static let minimumGain = AudioDSP.linear(fromDBFS: -maxCutDB)
    private static let maximumGain = AudioDSP.linear(fromDBFS: maxBoostDB)

    private let kShelf: BiquadCoefficients
    private let kHighPass: BiquadCoefficients
    private var kShelfStates: [BiquadState]
    private var kHighPassStates: [BiquadState]
    private let activityFactor: Float
    private let programFactor: Float
    private let warmUpProgramFactor: Float
    private let gainFallFactor: Float
    private let gainRiseFactor: Float
    private let warmUpGainFactor: Float
    private let warmUpFrames: Int
    private var limiter: PeakLimiter

    private var activity: Float = 0
    /// Seeded AT the target, so the desired gain starts at unity: an episode
    /// begins at the level it arrived at and moves from there.
    private var program: Float = LoudnessNormalizer.targetPower
    private var gatedFrames = 0
    /// The rider's current gain (before the limiter).
    private(set) var gain: Float = 1

    /// NOT real-time: designs the K-weighting and allocates per-channel state.
    init(sampleRate: Float, channelCount: Int) {
        let rate = AudioDSP.usableSampleRate(sampleRate)
        kShelf = .kWeightingShelf(sampleRate: Double(rate))
        kHighPass = .kWeightingHighPass(sampleRate: Double(rate))
        let channels = max(1, channelCount)
        kShelfStates = Array(repeating: BiquadState(), count: channels)
        kHighPassStates = Array(repeating: BiquadState(), count: channels)
        activityFactor = AudioDSP.smoothingFactor(seconds: Self.activitySeconds, sampleRate: rate)
        programFactor = AudioDSP.smoothingFactor(seconds: Self.programSeconds, sampleRate: rate)
        warmUpProgramFactor = AudioDSP.smoothingFactor(seconds: Self.warmUpProgramSeconds, sampleRate: rate)
        gainFallFactor = AudioDSP.smoothingFactor(seconds: Self.gainFallSeconds, sampleRate: rate)
        gainRiseFactor = AudioDSP.smoothingFactor(seconds: Self.gainRiseSeconds, sampleRate: rate)
        warmUpGainFactor = AudioDSP.smoothingFactor(seconds: Self.warmUpGainSeconds, sampleRate: rate)
        warmUpFrames = Int(Self.warmUpSeconds * rate)
        limiter = PeakLimiter(ceilingDBFS: Self.ceilingDBFS, releaseSeconds: Self.limiterReleaseSeconds,
                              sampleRate: rate)
    }

    /// Real-time safe: zeroes state in place.
    mutating func reset() {
        for c in kShelfStates.indices {
            kShelfStates[c] = BiquadState()
            kHighPassStates[c] = BiquadState()
        }
        activity = 0
        program = Self.targetPower
        gatedFrames = 0
        gain = 1
        limiter.reset()
    }

    /// One frame, in place. The measurement is taken on the input; the gain is
    /// one scalar for every channel.
    @inline(__always)
    mutating func process(frame: UnsafeMutablePointer<Float>, channelCount: Int) {
        let channels = min(channelCount, kShelfStates.count)
        guard channels > 0 else { return }
        var power: Float = 0
        var peak: Float = 0
        for c in 0..<channels {
            let x = frame[c]
            let weighted = kHighPassStates[c].process(kShelfStates[c].process(x, kShelf), kHighPass)
            power += weighted * weighted
            let magnitude = abs(x)
            if magnitude > peak { peak = magnitude }
        }
        power /= Float(channels)

        activity += activityFactor * (power - activity)
        // In digital silence this decays by 1/2400 per sample, and in Float it
        // never reaches zero on its own: once each step is under half an ulp it
        // sticks, subnormal, for as long as the silence lasts. The gate (−45 LUFS)
        // is ~15 decades above the floor, so flushing cannot change a decision.
        // Denormal audit of this file's other state: biquad states and both
        // envelopes are flushed; `gain` is clamped to ±12 dB; `program` only moves
        // while `activity` is above the gate; `EffectRamp.mix` is linear to 0.
        if activity < AudioDSP.denormalFloor { activity = 0 }
        let warmingUp = gatedFrames < warmUpFrames
        if activity > Self.gatePower {
            program += (warmingUp ? warmUpProgramFactor : programFactor) * (power - program)
            if warmingUp { gatedFrames += 1 }
        }

        // sqrt of a power ratio is the amplitude gain that closes the gap. A
        // programme estimate at zero divides to +∞, which the clamp turns into
        // the maximum boost — never NaN.
        let desired = min(Self.maximumGain, max(Self.minimumGain, sqrtf(Self.targetPower / program)))
        let factor = warmingUp ? warmUpGainFactor : (desired < gain ? gainFallFactor : gainRiseFactor)
        gain += factor * (desired - gain)

        let applied = gain * limiter.gain(forPeak: peak * gain)
        for c in 0..<channels {
            frame[c] = AudioDSP.clampToCeiling(frame[c] * applied, Self.ceilingLinear)
        }
    }
}

// MARK: - The chain the tap runs

/// A linear 0…1 crossfade that moves an effect in or out over 30 ms, so a toggle
/// mid-episode is a quick fade rather than a click or a level step.
struct EffectRamp {
    static let seconds: Float = 0.030
    private let step: Float
    private(set) var mix: Float = 0

    init(sampleRate: Float) {
        step = 1 / max(1, Self.seconds * AudioDSP.usableSampleRate(sampleRate))
    }

    /// Fully out: the effect's stage is not run at all.
    var isBypassed: Bool { mix == 0 }

    @inline(__always)
    mutating func advance(towardOn on: Bool) -> Float {
        mix = on ? min(1, mix + step) : max(0, mix - step)
        return mix
    }
}

/// Normalize Loudness → Voice Boost, one frame at a time, with click-free
/// switching.
///
/// **Order, and why.** The tap runs: Trim Silence detection on the audio as it
/// arrived → this chain → Volume Boost.
/// - Normalize first: Voice Boost's compressor has an absolute threshold, so it
///   only behaves the same on every episode if every episode reaches it at the
///   same level.
/// - Voice Boost second: tone and gentle dynamics on levelled speech.
/// - Volume Boost last (in the tap): it is the user's explicit "louder", and its
///   −1 dBFS limiter is the final ceiling. A rider after it would undo it.
///
/// **Off is free.** With both effects off and their fades finished, `process`
/// returns without touching the frame, and the tap skips the chain entirely
/// (`isActive`), so the audio is bit-for-bit what it was before these effects existed.
/// Re-enabling an effect resets its state first, so it never resumes with an
/// old episode's gain.
struct SpeechEffectsChain {
    let channelCount: Int
    private var normalizer: LoudnessNormalizer
    private var voiceBoost: VoiceBoostProcessor
    private var normalizeRamp: EffectRamp
    private var voiceBoostRamp: EffectRamp
    /// One frame of dry signal for a crossfade in progress. Preallocated here,
    /// never grown on the render thread.
    private var dry: [Float]

    /// NOT real-time: builds both stages for this channel count and sample rate.
    init(channelCount: Int, sampleRate: Float) {
        self.channelCount = max(1, channelCount)
        normalizer = LoudnessNormalizer(sampleRate: sampleRate, channelCount: self.channelCount)
        voiceBoost = VoiceBoostProcessor(sampleRate: sampleRate, channelCount: self.channelCount)
        normalizeRamp = EffectRamp(sampleRate: sampleRate)
        voiceBoostRamp = EffectRamp(sampleRate: sampleRate)
        dry = Array(repeating: 0, count: self.channelCount)
    }

    /// False when `process` would return every frame untouched — the caller can
    /// skip the frame loop altogether.
    func isActive(voiceBoost: Bool, normalize: Bool) -> Bool {
        voiceBoost || normalize || !voiceBoostRamp.isBypassed || !normalizeRamp.isBypassed
    }

    mutating func process(frame: UnsafeMutablePointer<Float>, channelCount: Int,
                          voiceBoost voiceBoostOn: Bool, normalize normalizeOn: Bool) {
        let channels = min(channelCount, self.channelCount)
        guard channels > 0 else { return }

        if normalizeOn || !normalizeRamp.isBypassed {
            let engaging = normalizeRamp.isBypassed
            let mix = normalizeRamp.advance(towardOn: normalizeOn)
            if mix > 0 {
                if engaging { normalizer.reset() }
                if mix < 1 { for c in 0..<channels { dry[c] = frame[c] } }
                normalizer.process(frame: frame, channelCount: channels)
                if mix < 1 { for c in 0..<channels { frame[c] = dry[c] + mix * (frame[c] - dry[c]) } }
            }
        }

        if voiceBoostOn || !voiceBoostRamp.isBypassed {
            let engaging = voiceBoostRamp.isBypassed
            let mix = voiceBoostRamp.advance(towardOn: voiceBoostOn)
            if mix > 0 {
                if engaging { voiceBoost.reset() }
                if mix < 1 { for c in 0..<channels { dry[c] = frame[c] } }
                voiceBoost.process(frame: frame, channelCount: channels)
                if mix < 1 { for c in 0..<channels { frame[c] = dry[c] + mix * (frame[c] - dry[c]) } }
            }
        }
    }
}

// MARK: - Test introspection
//
// Every piece of recursive `Float` state, flattened, so a test can assert on all
// of it at once (`SpeechEffectsDSPTests.test_noStateIsEverSubnormal…`). Allocates:
// NEVER call on the render thread. A state variable added to one of these structs
// and left out here is invisible to that test — add it.

extension BiquadState {
    var stateForTesting: [Float] { [z1, z2] }
}

extension VoiceBoostProcessor {
    var stateForTesting: [Float] {
        highPassStates.flatMap(\.stateForTesting) + presenceStates.flatMap(\.stateForTesting)
            + [follower.envelope, limiter.envelope]
    }
}

extension LoudnessNormalizer {
    var stateForTesting: [Float] {
        kShelfStates.flatMap(\.stateForTesting) + kHighPassStates.flatMap(\.stateForTesting)
            + [activity, program, gain, limiter.envelope]
    }
}

extension SpeechEffectsChain {
    var stateForTesting: [Float] {
        normalizer.stateForTesting + voiceBoost.stateForTesting + [normalizeRamp.mix, voiceBoostRamp.mix]
    }
}
