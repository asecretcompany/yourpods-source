import Foundation

/// Pure DSP primitives behind Trim Silence and Volume Boost.
///
/// ⚠️ **Everything in this file is called from `MTAudioProcessingTap`'s process
/// callback, which runs on a real-time audio thread.** Per the feature's design
/// that means: no allocation, no locks, no `Logger`, no Swift runtime metadata
/// work, no `@Observable` mutation. That is the single largest correctness risk
/// in the feature, and it is why these are plain `struct`s of `Float`s operating over caller-owned
/// buffers — no reference types, no throwing paths, nothing that can touch the
/// allocator.
///
/// Keeping the maths here rather than inside the tap is also what makes it
/// testable: `AudioDSPTests` drives every branch with synthetic buffers, with no
/// audio device, asset or simulator capability involved.
enum AudioDSP {
    /// dBFS → linear amplitude. `0 dBFS` is 1.0, `-6 dBFS` is ≈0.5.
    @inline(__always)
    static func linear(fromDBFS db: Float) -> Float { powf(10, db / 20)  }

    /// Below this magnitude a value is treated as zero. Subnormal floats cost
    /// hundreds of cycles on some cores, which is a real-time hazard, and it also
    /// keeps `log10` away from zero.
    @inline(__always)
    static var denormalFloor: Float { 1e-20 }
}

// MARK: - Envelope follower

/// One-pole envelope follower over sample *magnitude*, with separate attack and
/// release times.
///
/// Feed it `abs(sample)`, not the raw sample: an follower tracking signed
/// amplitude sits near zero on symmetric audio and would never detect anything.
struct EnvelopeFollower {
    private let attackCoefficient: Float
    private let releaseCoefficient: Float

    /// The current envelope. Monotonic toward whatever the input is doing, and
    /// never overshoots a constant input — the limiter downstream depends on that.
    private(set) var envelope: Float = 0

    init(attackSeconds: Float, releaseSeconds: Float, sampleRate: Float) {
        attackCoefficient = Self.coefficient(seconds: attackSeconds, sampleRate: sampleRate)
        releaseCoefficient = Self.coefficient(seconds: releaseSeconds, sampleRate: sampleRate)
    }

    /// Fraction of the previous value retained per frame. `exp(-1/(τ·fs))` covers
    /// ~63% of a step change in τ seconds.
    private static func coefficient(seconds: Float, sampleRate: Float) -> Float {
        guard seconds > 0, sampleRate > 0 else { return 0 }   // degenerate → follow instantly
        return expf(-1 / (seconds * sampleRate))
    }

    @inline(__always)
    mutating func process(_ magnitude: Float) -> Float {
        let coefficient = magnitude > envelope ? attackCoefficient : releaseCoefficient
        envelope = coefficient * envelope + (1 - coefficient) * magnitude
        if envelope < AudioDSP.denormalFloor { envelope = 0 }
        return envelope
    }

    /// Forget the envelope without recomputing coefficients — safe on the render
    /// thread (used when a Voice Boost stage re-engages mid-episode).
    mutating func reset() { envelope = 0 }
}

// MARK: - Silence gap detection

/// Decides when a quiet stretch has lasted long enough to count as a gap worth
/// skipping, rather than the ordinary rhythm of speech.
///
/// The hold is the whole point: pauses between sentences are 100–300 ms and must
/// *not* trigger, or playback stutters continuously. Returning to level ends the
/// gap on the very next frame — asymmetric on purpose, because being slow to
/// resume normal speed clips the start of a word.
struct SilenceGapDetector {
    private let thresholdLinear: Float
    private let holdFrames: Int

    private(set) var isInGap = false
    private(set) var framesBelowThreshold = 0

    init(thresholdDBFS: Float, holdSeconds: Float, sampleRate: Float) {
        thresholdLinear = AudioDSP.linear(fromDBFS: thresholdDBFS)
        holdFrames = max(1, Int(holdSeconds * sampleRate))
    }

    @inline(__always)
    mutating func process(envelope: Float) -> Bool {
        if envelope < thresholdLinear {
            if framesBelowThreshold < .max { framesBelowThreshold += 1 }
            // The hold frame itself opens the gap (`>=`, not `>`).
            if framesBelowThreshold >= holdFrames { isInGap = true }
        } else {
            framesBelowThreshold = 0
            isInGap = false
        }
        return isInGap
    }
}

// MARK: - Trim-silence rate control

/// Turns "we are in a gap" into a playback rate, keeping the user's chosen rate
/// and the rate actually sent to the player strictly separate.
///
/// ⚠️ **This separation is the feature's sharpest edge.** Rate is
/// user-visible state: it feeds `MPNowPlayingInfoCenter`, and it is what the speed
/// grids and CarPlay's ± buttons read. If the gap boost is written back into the
/// user's rate, the speed control appears to drift on its own — a worse bug than
/// the feature is worth. `userRate` is an input here and is never mutated; only
/// the returned effective rate goes to `AVPlayer`.
struct TrimSilenceRateController {
    /// Hard bound on what reaches the player. This is a **damage limit on
    /// misdetection**, not a quality target: if the detector ever opens a gap
    /// during speech, this is the fastest that speech can be played, and beyond
    /// roughly this the audio stops being recognisable as speech at all.
    static let maximumEffectiveRate: Float = 5.0

    let gapMultiplier: Float

    @inline(__always)
    func effectiveRate(userRate: Float, isInGap: Bool) -> Float {
        guard isInGap else { return userRate }
        return min(userRate * gapMultiplier, Self.maximumEffectiveRate)
    }
}

// MARK: - Volume boost

/// Downward compression → makeup gain → brickwall limiter.
///
/// **Not a gain multiplier.** Podcast audio frequently sits near full scale;
/// multiplying it clips, and clipping on speech is immediately audible as
/// harshness. The perceptual goal is to raise *quiet* speech relative to loud
/// speech, which is what compression does and what a multiplier cannot.
///
/// The limiter **is** the ceiling, and it is why the feature is safe on
/// any source material. Note that it is genuinely load-bearing rather than
/// belt-and-braces: the envelope starts at zero, so the very first frame of a
/// loud passage is assigned makeup gain as though it were quiet, and the ceiling
/// is what catches the result.
///
/// Constants are tuned by ear on device and are deliberately **not** synced —
/// they are implementation detail, not contract.
struct DynamicsProcessor {
    static let ceilingDBFS: Float = -1
    static let ceilingLinear: Float = AudioDSP.linear(fromDBFS: ceilingDBFS)

    private static let thresholdDBFS: Float = -24
    private static let ratio: Float = 4
    private static let kneeDB: Float = 6
    private static let makeupGainDB: Float = 9

    private var follower: EnvelopeFollower

    init(sampleRate: Float) {
        follower = EnvelopeFollower(attackSeconds: 0.005, releaseSeconds: 0.150,
                                    sampleRate: sampleRate)
    }

    /// Processes one channel in place. `samples` is caller-owned; nothing is
    /// allocated here.
    @inline(__always)
    mutating func process(_ samples: UnsafeMutablePointer<Float>, frameCount: Int) {
        for index in 0..<frameCount {
            let input = samples[index]
            let gain = Self.gain(forEnvelope: follower.process(abs(input)))
            var output = input * gain
            if output > Self.ceilingLinear { output = Self.ceilingLinear }
            else if output < -Self.ceilingLinear { output = -Self.ceilingLinear }
            samples[index] = output
        }
    }

    /// Soft-knee downward compression plus fixed makeup, as a linear multiplier.
    /// Always positive, so polarity is preserved.
    static func gain(forEnvelope envelope: Float) -> Float {
        // Silence must stay silent: no makeup gain on nothing, or the processor
        // manufactures noise from digital black.
        guard envelope > AudioDSP.denormalFloor else { return 1 }

        let envelopeDB = 20 * log10f(envelope)
        let overshoot = envelopeDB - thresholdDBFS
        let halfKnee = kneeDB / 2
        let compressed: Float

        if overshoot <= -halfKnee {
            compressed = overshoot                                  // below the knee: unity
        } else if overshoot >= halfKnee {
            compressed = overshoot / ratio                          // fully compressed
        } else {
            let x = overshoot + halfKnee                            // quadratic soft knee
            compressed = overshoot - (1 - 1 / ratio) * x * x / (2 * kneeDB)
        }

        return powf(10, ((compressed - overshoot) + makeupGainDB) / 20)
    }
}
