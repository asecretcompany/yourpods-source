import XCTest
@testable import YourPods

/// Skip Outro must never fire before the episode has started.
///
/// The periodic time observer triggers skip-outro at `position >= duration - outro`,
/// with no upper bound on the outro. A configured outro **longer than the episode**
/// makes that mark negative, so the condition is already true on the first tick that
/// reports a ready item: the episode skips at position 0 and — because skip-outro is a
/// completing advance — is marked played without a second of audio having played.
///
/// Nothing clamps the value anywhere on the path. Both Steppers accept `0...999`,
/// `QueueItem.skipOutroSeconds` is a bare `Int`, and `AudioManager.skipOutroSeconds` is
/// assigned raw from the settings resolver. The realistic shape is not a typo: it is a
/// five-minute outro set on a show whose feed also carries ninety-second trailers, which
/// are then permanently unplayable.
///
/// The web client has always had this guard (`skipOutroSec >= duration` returns false)
/// and its behaviour is the correct one.
///
/// ## Why the suite could not see it
///
/// The predicate was written out **twice** — once in the observer closure inside
/// `setupPlayerObservers()`, once in `testableShouldSkipOutro()`, the latter carrying the
/// comment *"IMPORTANT: This MUST stay in sync with the real detection code."* Every
/// skip-outro test drove the copy, so no test had ever exercised the production rule.
///
/// Two declarations above it, `testableIsSpuriousCompletion()` had already been repaired
/// this exact way — *"Reads the SAME computed property … it no longer re-states the
/// predicate, so it cannot drift away from the real guard."* The fix here is that same
/// one shape: a single `hasReachedSkipOutroMark`, the guard living inside it, and both
/// the observer and the test seam reading it. Adding the guard in two places instead
/// would have recreated the drift on the day it was found, which is why
/// `test_theSkipOutroMarkIsDefinedExactlyOnce` exists alongside the behavioural tests.
@MainActor
final class SkipOutroLongerThanEpisodeTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        clearPersistedQueue()
    }

    override func tearDown() async throws {
        clearPersistedQueue()
        try await super.tearDown()
    }

    /// `AudioManager.queue`'s didSet persists to the real `UserDefaults.standard`.
    private func clearPersistedQueue() {
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - The mark

    /// One table over every meaningful shape of (duration, outro, position).
    ///
    /// The rows that carry the defect are the ones where `outro >= duration`: today they
    /// return `true` at position 0, which is the episode skipping before it has played.
    func test_skipOutroMark_matrix() {
        // duration, outro, position, isAdvancing, expected, why
        let cases: [(Double, Int, Double, Bool, Bool, String)] = [
            (3600, 0, 3599, false, false, "outro off — never fires, however near the end"),
            (3600, 300, 3299, false, false, "one second before the mark"),
            (3600, 300, 3300, false, true, "exactly at the mark"),
            (3600, 300, 3400, false, true, "past the mark"),
            (3600, 300, 3400, true, false, "past the mark, but a queue advance is already in flight"),

            // The defect.
            (240, 300, 0, false, false, "EDGE: outro longer than the episode — must not fire at position 0"),
            (240, 300, 120, false, false, "EDGE: outro longer than the episode — must not fire mid-episode"),
            (240, 300, 239, false, false, "EDGE: outro longer than the episode — not even near the end"),
            // Exact equality holds here because the test writes `currentDuration` directly.
            // A real asset's duration comes from a `CMTime` at a sample-rate timescale and
            // rarely lands on a whole second, so this row pins the rule, not the field —
            // see the known-residual note on `skipOutroIsApplicable`.
            (240, 240, 0, false, false, "EDGE: outro exactly equals the duration — the mark is position 0"),

            // The boundary just inside the guard: an outro one second shorter than the
            // episode is legitimate, and its mark is one second in.
            (240, 239, 0, false, false, "EDGE: outro one second under duration — mark is at 1s, not yet reached"),
            (240, 239, 1, false, true, "EDGE: outro one second under duration — mark reached"),

            // The minimum-remainder tolerance. An outro within a second of the episode's
            // own length leaves a mark that the first tick is effectively already past,
            // which is the same user-visible symptom as a negative one: audio for a blink,
            // then advance, marked played. 1s is the agreed value on both clients, and it
            // is chosen to sit above the 0.5s observer tick — a smaller tolerance cannot
            // change the outcome it exists to change.
            (300.5, 300, 0.6, false, false, "EDGE: half a second of episode left over — not applicable"),
            (300.9, 300, 300, false, false, "EDGE: 0.9s remainder — not applicable even at the very end"),
            (301, 300, 0.9, false, false, "EDGE: exactly 1s remainder is applicable, but its mark is at 1.0s"),
            (301, 300, 1.0, false, true, "EDGE: exactly 1s remainder — the tolerance's own boundary, accepted"),

            // Duration unknown. The episode's length is not merely short, it is unknown,
            // and a rule about "the end" cannot be asked about it.
            (0, 300, 0, false, false, "EDGE: duration unknown — cannot ask where the end is"),
            (0, 0, 0, false, false, "EDGE: nothing known at all"),
        ]

        for (duration, outro, position, advancing, expected, why) in cases {
            let audio = AudioManager()
            audio.currentDuration = duration
            audio.skipOutroSeconds = outro
            audio.currentPosition = position
            audio.isAdvancingQueue = advancing

            XCTAssertEqual(
                audio.testableShouldSkipOutro(), expected,
                "duration=\(duration) outro=\(outro) position=\(position) advancing=\(advancing) — \(why)"
            )
        }
    }

    /// A negative mark is the mechanism, so pin it directly rather than only through the
    /// matrix: with a 5-minute outro on a 4-minute episode, `duration - outro` is -60, and
    /// every non-negative position is `>=` it.
    func test_skipOutroMark_isNotReachedAtPositionZero_whenTheOutroExceedsTheEpisode() {
        let audio = AudioManager()
        audio.currentDuration = 240      // 4:00 trailer
        audio.skipOutroSeconds = 300     // 5:00 outro configured on the show
        audio.currentPosition = 0

        XCTAssertLessThan(audio.currentDuration - Double(audio.skipOutroSeconds), 0,
                          "precondition: this is the negative-mark shape the guard exists for")
        XCTAssertFalse(audio.testableShouldSkipOutro(),
                       "a 4:00 episode on a show with a 5:00 outro must be playable")
    }

    // MARK: - The duplication that hid it

    /// The test seam must **delegate** to the production rule, not restate it.
    ///
    /// This is the defect that actually happened, so it is the one pinned structurally:
    /// `testableShouldSkipOutro()` used to carry its own copy of the comparison under a
    /// comment asking whoever changed one to remember the other, so every skip-outro test
    /// asserted against the copy and the real rule was never exercised. An episode that
    /// skipped before it played reached users with this suite green.
    ///
    /// **Scope — this reduces the odds of drift, it does not prevent it.** An adversarial
    /// pass broke an earlier, more confident version of this test in two lines, and the
    /// escape still works: declare the restatement as a *separate* private member and
    /// return it from here, and the banned identifiers all sit outside the range this
    /// scans. `test_theRuleIsNotRestatedElsewhere` below is the answer to that particular
    /// escape. Neither is a proof — no text search can be — and saying so here is the
    /// point: a guard that overclaims is worse than one whose limits are written down,
    /// because the next reader trusts it further than it earns.
    func test_theTestSeamDelegates_ratherThanRestatingTheRule() throws {
        let source = try audioManagerSource()

        guard let seamStart = source.range(of: "func testableShouldSkipOutro() -> Bool {") else {
            return XCTFail("testableShouldSkipOutro() not found — this scan is misrooted")
        }
        guard let seamEnd = source.range(of: "\n    }", range: seamStart.upperBound..<source.endIndex) else {
            return XCTFail("could not find the end of testableShouldSkipOutro()")
        }
        let body = String(source[seamStart.upperBound..<seamEnd.lowerBound])

        XCTAssertTrue(
            body.contains("hasReachedSkipOutroMark"),
            "testableShouldSkipOutro() must read the production predicate. Body was:\n\(body)"
        )
        for input in ["currentDuration", "currentPosition", "skipOutroSeconds", "isAdvancingQueue"] {
            XCTAssertFalse(
                body.contains(input),
                "testableShouldSkipOutro() names `\(input)`, so it is restating the rule rather than reading it — which is how the missing outro-longer-than-episode guard shipped with this suite green. Point it at hasReachedSkipOutroMark."
            )
        }
    }

    /// The decision — a position compared against the configured outro — is made on one
    /// line of `AudioManager.swift`.
    ///
    /// This is the net under the seam test above, and it catches the escape that one
    /// misses: a restatement declared as a separate member still has to compare a
    /// position against the outro somewhere, and doing so on one line is the only way to
    /// write it that reads naturally. Hoisting *both* operands into locals evades this
    /// too. That is the honest limit — three nets, none of them a proof, each catching
    /// the shape the previous one lets through.
    func test_theRuleIsNotRestatedElsewhere() throws {
        let source = try audioManagerSource()
        let offenders = source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .enumerated()
            .filter { _, line in
                !line.hasPrefix("    ///") && !line.trimmingCharacters(in: .whitespaces).hasPrefix("//")
                    && line.contains("currentPosition") && line.contains("skipOutroSeconds")
            }
            .map { "line \($0.offset + 1): \($0.element.trimmingCharacters(in: .whitespaces))" }

        XCTAssertEqual(
            offenders.count, 1,
            "The skip-outro decision compares a position against the outro in \(offenders.count) places, not one: \(offenders). Both readers must go through hasReachedSkipOutroMark."
        )
    }

    /// The mark and the applicability bound are each written once.
    ///
    /// The cheapest of the three nets, and the most easily evaded: it is a text search,
    /// so it catches a literal copy-paste — the failure that actually occurred — and
    /// nothing subtler. `position + Double(outro) >= currentDuration` contains neither
    /// pattern, and hoisting the conversion into a `let` breaks the adjacency both
    /// require. Kept because a literal copy-paste is the realistic way this regresses,
    /// and its known escapes are written here rather than left to be rediscovered.
    ///
    /// Both patterns anchor **both** operands. An earlier version of the `bound` pattern
    /// anchored only `skipOutroSeconds`, which would have failed this test on any
    /// unrelated future comparison against that value — a clamp on the Stepper range, say
    /// — with a message about a duration bound that had nothing to do with it. A guard
    /// that fires on innocent code gets deleted, and takes the real check with it.
    func test_theMarkAndItsBound_areEachWrittenOnce() throws {
        let source = try audioManagerSource()
        let range = NSRange(source.startIndex..., in: source)

        let mark = try NSRegularExpression(pattern: #"currentDuration\s*-\s*Double\("#)
        XCTAssertEqual(
            mark.numberOfMatches(in: source, range: range), 1,
            "The skip-outro mark is written out more than once in AudioManager.swift. It needs one definition that both the periodic time observer and the test seam read."
        )

        // Re-pointed when the minimum-remainder tolerance landed, deliberately keeping
        // the assertion ("the bound is compared in exactly one place") and moving only the
        // shape it recognises. Re-pointing a guard's *constant* to make it pass is how the
        // intent gets deleted while the test stays green; re-pointing the *pattern* at the
        // expression that replaced it keeps the check pointed at the thing it guards.
        // Still anchors both operands — an earlier version anchored only `skipOutroSeconds`
        // and would have fired on any unrelated future comparison against that value.
        let bound = try NSRegularExpression(
            pattern: #"Double\(\s*(self\.)?skipOutroSeconds\s*\)[^\n]*[<>]=?[^\n]*currentDuration"#
        )
        XCTAssertEqual(
            bound.numberOfMatches(in: source, range: range), 1,
            "The outro-versus-duration bound is compared in more than one place. The gate and the log line that reports it must both read skipOutroIsApplicable — a copy written for logging is no safer than one written for gating, it just fails later and more confusingly, by describing a rule the app has stopped following."
        )
    }

    // MARK: - Source access

    private func audioManagerSource() throws -> String {
        var repoRoot = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/ThisFile.swift
        repoRoot.deleteLastPathComponent()               // …/YourPodsTests
        repoRoot.deleteLastPathComponent()               // repo root
        let url = repoRoot.appendingPathComponent("YourPods/YourPods/Audio/AudioManager.swift")
        let source = try String(contentsOf: url, encoding: .utf8)

        // Positive control: a mistyped path would otherwise "pass" by finding nothing.
        XCTAssertGreaterThan(source.count, 50_000,
                             "AudioManager.swift not found at \(url.path) — this scan is misrooted")
        XCTAssertTrue(source.contains("skipOutroSeconds"),
                      "AudioManager.swift no longer mentions skipOutroSeconds — this scan is misrooted")
        return source
    }

    // MARK: - Engine-stopped ticks (audit 02.2)

    /// A paused scrub into the outro, or another device's position adopted onto a paused item, ticks the clock with the
    /// engine stopped. Skip Outro means "audio reached the mark": that tick must neither complete the episode nor start the next.
    func test_skipOutro_doesNotFire_onATickWithTheEngineStopped() async throws {
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        func episode(_ id: String) -> QueueItem {
            QueueItem(id: id, title: id, podcastTitle: "Pod", audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
                      durationSeconds: 3600, positionSeconds: 0, podcastUrl: "https://example.com/feed", pubDate: nil)
        }
        audio.currentItem = episode("current")
        audio.testableSetPlaybackState(position: 100, duration: 3600)
        audio.skipOutroSeconds = 60
        audio.appendToQueue([episode("next")])
        var completed: [String] = []
        audio.onEpisodeCompleted = { completed.append($0.id) }

        audio.testablePlayerTick(3570, engineIsRunning: false)

        XCTAssertEqual(completed, [], "no audio reached the outro, so nothing finished")
        XCTAssertFalse(audio.wantsPlaybackForTest, "and nothing may start playing")
        XCTAssertFalse(audio.testableIsAdvancingQueue)
        XCTAssertEqual(audio.currentItem?.id, "current")

        audio.testablePlayerTick(3571, engineIsRunning: true)   // the same mark reached by audio still fires
        XCTAssertEqual(completed, ["current"])
        audio.stop()
    }

    /// The other half of the rule (server review of audit 02.2): the listener scrubs a paused episode into its outro, so
    /// nothing fires, then presses Play inside the outro. Audio is now past the mark, so Skip Outro fires as it always
    /// did: the episode completes once and Up Next advances with playback intended.
    func test_Scenario_pausedScrubIntoTheOutro_thenPlay_completesAndAutoAdvances() async throws {
        let fixture = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
        defer { fixture.cleanUp() }
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        func episode(_ id: String) -> QueueItem {
            QueueItem(id: id, title: id, podcastTitle: "Pod", audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
                      durationSeconds: 3600, positionSeconds: 0, podcastUrl: "https://example.com/feed", pubDate: nil)
        }
        audio.currentItem = episode("current")
        audio.testableSetPlaybackState(position: 100, duration: 3600)
        audio.skipOutroSeconds = 60
        var next = episode("next")
        next.localFileUrl = fixture.url   // local: the advance loads without the network
        audio.appendToQueue([next])
        var completed: [String] = []
        audio.onEpisodeCompleted = { completed.append($0.id) }

        audio.testablePlayerTick(3570, engineIsRunning: false)   // the paused scrub
        XCTAssertEqual(completed, [], "precondition: the scrub itself finishes nothing")
        XCTAssertEqual(audio.currentItem?.id, "current")

        audio.isPlaying = true                                   // Play, as play() and the rate KVO set it
        audio.testablePlayerTick(3570.5, engineIsRunning: true)  // the first tick audio produces, inside the outro

        XCTAssertEqual(completed, ["current"], "playing inside the outro finishes the episode")
        XCTAssertTrue(audio.wantsPlaybackForTest, "and the advance intends to keep playing")
        let deadline = Date().addingTimeInterval(5)
        while audio.currentItem?.id != "next", Date() < deadline { await Task.yield() }
        XCTAssertEqual(audio.currentItem?.id, "next", "Up Next advances to the next episode")
        XCTAssertEqual(completed, ["current"], "exactly one completion")
        audio.stop()
    }
}
