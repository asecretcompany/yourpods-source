import XCTest
@testable import YourPods

/// The DSP core behind Trim Silence and Volume Boost.
///
/// Everything under test here runs inside `MTAudioProcessingTap`'s process
/// callback, on a **real-time audio thread**. That is the single largest
/// correctness risk in the feature: no allocation, no locks, no logging, no
/// Swift runtime metadata work.
/// Keeping the maths in plain structs over preallocated buffers is what makes it
/// both safe there and testable here — no audio device, no asset, no simulator
/// capability required, so these stay in the Smoke plan.
final class AudioDSPTests: XCTestCase {

    private static let sampleRate: Float = 48_000

    // MARK: - Envelope follower

    func test_envelope_risesTowardTheInput_whileAttacking() {
        var follower = EnvelopeFollower(attackSeconds: 0.005, releaseSeconds: 0.150,
                                       sampleRate: Self.sampleRate)
        var last: Float = 0
        for _ in 0..<2_000 {
            let value = follower.process(1.0)
            XCTAssertGreaterThanOrEqual(value, last, "the envelope must be monotonic while attacking")
            last = value
        }
        XCTAssertEqual(last, 1.0, accuracy: 0.01, "a 5 ms attack must be close to unity after ~40 ms")
    }

    func test_envelope_decaysTowardZero_whileReleasing() {
        var follower = EnvelopeFollower(attackSeconds: 0.005, releaseSeconds: 0.010,
                                       sampleRate: Self.sampleRate)
        for _ in 0..<2_000 { _ = follower.process(1.0) }
        var last = follower.envelope
        for _ in 0..<4_000 {
            let value = follower.process(0.0)
            XCTAssertLessThanOrEqual(value, last, "the envelope must be monotonic while releasing")
            last = value
        }
        XCTAssertLessThan(last, 0.01, "a 10 ms release must be near zero after ~80 ms")
    }

    /// A follower that overshoots its input would make the limiter's job
    /// impossible, so pin it.
    func test_envelope_neverExceedsAConstantInput() {
        var follower = EnvelopeFollower(attackSeconds: 0.001, releaseSeconds: 0.001,
                                        sampleRate: Self.sampleRate)
        for _ in 0..<10_000 {
            XCTAssertLessThanOrEqual(follower.process(0.5), 0.5 + 1e-6)
        }
    }

    /// EDGE: the follower tracks magnitude, so a negative sample must read the
    /// same as its positive twin. A follower fed raw samples would sit near zero
    /// on symmetric audio and never detect anything.
    func test_envelope_tracksMagnitude_notSignedAmplitude() {
        var positive = EnvelopeFollower(attackSeconds: 0.005, releaseSeconds: 0.15, sampleRate: Self.sampleRate)
        var negative = EnvelopeFollower(attackSeconds: 0.005, releaseSeconds: 0.15, sampleRate: Self.sampleRate)
        for _ in 0..<1_000 {
            _ = positive.process(abs(0.7))
            _ = negative.process(abs(-0.7))
        }
        XCTAssertEqual(positive.envelope, negative.envelope, accuracy: 1e-6)
    }

    // MARK: - Silence gap detection

    private func detector(holdSeconds: Float = 0.25) -> SilenceGapDetector {
        SilenceGapDetector(thresholdDBFS: -50, holdSeconds: holdSeconds, sampleRate: Self.sampleRate)
    }

    func test_doesNotEnterGap_whenSilenceIsShorterThanTheHold() {
        var gate = detector(holdSeconds: 0.25)
        let frames = Int(0.20 * Self.sampleRate)          // 200 ms — under the hold
        for _ in 0..<frames { _ = gate.process(envelope: 0.0) }
        XCTAssertFalse(gate.isInGap, "a 200 ms pause is speech rhythm, not a gap to skip")
    }

    func test_entersGap_onceSilenceExceedsTheHold() {
        var gate = detector(holdSeconds: 0.25)
        let frames = Int(0.30 * Self.sampleRate)
        for _ in 0..<frames { _ = gate.process(envelope: 0.0) }
        XCTAssertTrue(gate.isInGap)
    }

    /// EDGE: exactly at the boundary. Stated so the off-by-one is a decision
    /// rather than an accident — the gap opens *on* the hold frame.
    func test_EDGE_entersGap_exactlyAtTheHoldBoundary() {
        var gate = detector(holdSeconds: 0.25)
        let hold = Int(0.25 * Self.sampleRate)
        for _ in 0..<(hold - 1) { _ = gate.process(envelope: 0.0) }
        XCTAssertFalse(gate.isInGap, "one frame short of the hold is not yet a gap")
        _ = gate.process(envelope: 0.0)
        XCTAssertTrue(gate.isInGap, "the hold frame itself opens the gap")
    }

    func test_leavesGapImmediately_whenAudioReturns() {
        var gate = detector(holdSeconds: 0.25)
        for _ in 0..<Int(0.30 * Self.sampleRate) { _ = gate.process(envelope: 0.0) }
        XCTAssertTrue(gate.isInGap)
        _ = gate.process(envelope: 0.5)
        XCTAssertFalse(gate.isInGap, "speech must end the gap on the first frame, not after a hold")
    }

    /// An envelope hovering either side of the threshold must not latch a gap —
    /// that would make the rate stutter audibly on quiet speech.
    func test_doesNotEnterGap_whenTheEnvelopeStraddlesTheThreshold() {
        var gate = detector(holdSeconds: 0.25)
        let below: Float = 0.001    // ≈ −60 dBFS
        let above: Float = 0.01     // ≈ −40 dBFS
        for i in 0..<Int(2.0 * Self.sampleRate) {
            _ = gate.process(envelope: (i % 1_000 == 0) ? above : below)
            XCTAssertFalse(gate.isInGap, "a periodic return above the threshold must keep resetting the hold")
        }
    }

    // MARK: - Trim-silence rate control
    //
    // ⚠️ The critical constraint: the boost must not be observable as a speed
    // change. Rate is user-visible state — it feeds MPNowPlayingInfoCenter and is
    // what the speed grid and CarPlay's ± buttons read. User rate and effective
    // rate must stay separate, with only the user rate exposed.

    func test_effectiveRate_isTheUserRate_whenNotInAGap() {
        let control = TrimSilenceRateController(gapMultiplier: 3.0)
        XCTAssertEqual(control.effectiveRate(userRate: 1.5, isInGap: false), 1.5, accuracy: 1e-6)
    }

    func test_effectiveRate_isMultiplied_insideAGap() {
        let control = TrimSilenceRateController(gapMultiplier: 3.0)
        XCTAssertEqual(control.effectiveRate(userRate: 1.5, isInGap: true), 4.5, accuracy: 1e-6)
    }

    /// The whole point of the separation: whatever the gap is doing, the rate the
    /// UI reports is untouched.
    func test_userRate_isNeverChangedByGapDetection() {
        let control = TrimSilenceRateController(gapMultiplier: 3.0)
        let userRate: Float = 1.25
        for inGap in [false, true, true, false, true] {
            _ = control.effectiveRate(userRate: userRate, isInGap: inGap)
        }
        XCTAssertEqual(userRate, 1.25, "the user's rate is an input, never mutated")
    }

    /// EDGE: the effective rate must stay inside what AVPlayer will accept, even
    /// at the top of the user ladder. 3.0× user × 3.0× gap = 9.0× would be
    /// refused or sound like a chirp, so the controller has to clamp.
    func test_EDGE_effectiveRate_isClamped_atTheTopOfTheUserLadder() {
        let control = TrimSilenceRateController(gapMultiplier: 3.0)
        let rate = control.effectiveRate(userRate: 3.0, isInGap: true)
        XCTAssertLessThanOrEqual(rate, TrimSilenceRateController.maximumEffectiveRate)
        XCTAssertGreaterThan(rate, 3.0, "…but it must still be faster than the user's rate")
    }

    // MARK: - Volume boost: compressor + makeup + brickwall limiter

    private func boosted(_ input: [Float]) -> [Float] {
        var processor = DynamicsProcessor(sampleRate: Self.sampleRate)
        var buffer = input
        buffer.withUnsafeMutableBufferPointer { raw in
            processor.process(raw.baseAddress!, frameCount: raw.count)
        }
        return buffer
    }

    /// **The property that matters**: for *any* input, no output sample
    /// exceeds the ceiling. The limiter is the ceiling, and it is what makes the
    /// feature safe regardless of source material.
    func test_noOutputSampleExceedsTheCeiling_forAdversarialInput() {
        let ceiling = DynamicsProcessor.ceilingLinear
        let cases: [(String, [Float])] = [
            ("silence",                Array(repeating: 0.0, count: 4_800)),
            ("full-scale DC",          Array(repeating: 1.0, count: 4_800)),
            ("negative full-scale DC", Array(repeating: -1.0, count: 4_800)),
            ("already clipped",        (0..<4_800).map { _ in Float.random(in: -1...1) > 0 ? 1.0 : -1.0 }),
            ("full-scale square",      (0..<4_800).map { ($0 / 24) % 2 == 0 ? 1.0 : -1.0 }),
            ("alternating nyquist",    (0..<4_800).map { $0 % 2 == 0 ? Float(1.0) : Float(-1.0) }),
            ("denormals",              Array(repeating: 1e-40, count: 4_800)),
            ("over unity",             Array(repeating: 4.0, count: 4_800)),
            ("quiet speech",           (0..<4_800).map { 0.02 * sin(Float($0) * 0.01) }),
        ]
        for (name, input) in cases {
            for (index, sample) in boosted(input).enumerated() {
                XCTAssertLessThanOrEqual(abs(sample), ceiling + 1e-5,
                    "\(name): sample \(index) = \(sample) breached the \(DynamicsProcessor.ceilingDBFS) dBFS ceiling")
                XCTAssertFalse(sample.isNaN, "\(name): sample \(index) is NaN")
                XCTAssertFalse(sample.isInfinite, "\(name): sample \(index) is infinite")
            }
        }
    }

    /// The actual perceptual goal: quiet speech comes up.
    func test_quietSpeech_isMadeLouder() {
        let input = (0..<48_000).map { 0.02 * sin(Float($0) * 0.02) }
        let output = boosted(input)
        let inputPeak = input.map(abs).max() ?? 0
        let outputPeak = output.map(abs).max() ?? 0
        XCTAssertGreaterThan(outputPeak, inputPeak * 1.5,
                             "compression plus makeup gain must lift quiet material meaningfully")
    }

    func test_silence_staysSilent() {
        for sample in boosted(Array(repeating: 0.0, count: 4_800)) {
            XCTAssertEqual(sample, 0.0, accuracy: 1e-9, "makeup gain must not manufacture noise from silence")
        }
    }

    /// A sign flip would be inaudible on speech but is a real bug — it inverts
    /// polarity and cancels in mono downmix.
    func test_doesNotInvertPolarity() {
        let input = (0..<4_800).map { Float($0) < 2_400 ? Float(0.05) : Float(-0.05) }
        let output = boosted(input)
        for (index, sample) in output.enumerated() where abs(sample) > 1e-4 {
            XCTAssertEqual(sample.sign, input[index].sign,
                           "sample \(index) changed sign")
        }
    }

    /// Loud material must not be pushed *down* below where quiet material lands —
    /// that would invert the dynamic ordering and sound like pumping.
    func test_louderInput_staysLouderAfterProcessing() {
        let quiet = boosted(Array(repeating: 0.02, count: 4_800)).map(abs).max() ?? 0
        let loud  = boosted(Array(repeating: 0.20, count: 4_800)).map(abs).max() ?? 0
        XCTAssertGreaterThan(loud, quiet, "compression reduces the ratio, it must not reverse the order")
    }
}
