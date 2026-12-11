import XCTest
@testable import YourPods

/// The two label branches on the Settings stepper.
///
/// Asserted against `DurationFormatting`'s own output rather than against English strings,
/// so the tests say what the label must *contain* in any of the six languages the app ships.
/// A test that pinned "Mark Played With: 1m Left" would pass only in English and would have
/// to be rewritten every time a translator improved the wording.
@MainActor
final class CompletionRemainingLabelTests: XCTestCase {

    /// `0` reads as **Off**, not as "0s Left" — and the difference is a promise to the user.
    ///
    /// At zero the clause does not bind at all: the 95% rule and Skip Outro still decide the
    /// episode. "0s Left" would say the opposite — that nothing counts until a literal 100%
    /// — which is not what the app then does. This is the one value where a formatted
    /// duration is an actively wrong description of the behaviour.
    func test_zero_readsAsOff_notAsAZeroSecondDuration() {
        let off = SettingsView.completionRemainingLabel(0)
        XCTAssertFalse(off.contains(DurationFormatting.compact(0)),
                       "zero must not render as a duration — it is the rule being switched "
                       + "off, not a rule that requires a literal 100%")
        XCTAssertNotEqual(off, SettingsView.completionRemainingLabel(60),
                          "off and one minute are different states and must read differently")
    }

    /// Every other value carries the shared compact duration, so the stepper agrees with
    /// how durations are written everywhere else in the app — and inherits its localization.
    func test_everyOtherValue_carriesTheSharedCompactDuration() {
        for seconds in [15, 30, 45, 60, 120, 300, 600] {
            XCTAssertTrue(
                SettingsView.completionRemainingLabel(seconds).contains(DurationFormatting.compact(TimeInterval(seconds))),
                "\(seconds)s must render through DurationFormatting.compact, not a hand-written '\(seconds)s'"
            )
        }
    }

    /// VoiceOver gets the spoken form — "one minute", not "1m".
    func test_theSpokenValue_usesTheSpokenDuration_notTheCompactOne() {
        for seconds in [15, 60, 300] {
            XCTAssertTrue(
                SettingsView.completionRemainingSpokenValue(seconds).contains(DurationFormatting.spoken(seconds)),
                "\(seconds)s: VoiceOver reads a duration aloud and must not be handed '1m'"
            )
        }
        XCTAssertFalse(SettingsView.completionRemainingSpokenValue(0).contains(DurationFormatting.spoken(0)),
                       "off is spoken as off")
    }

    /// The stepper's range must be able to reach the shipped default, which is not obvious:
    /// the step is 15 and a default off the grid would be unreachable once nudged away from.
    func test_theShippedDefault_landsOnTheStepperGrid() {
        let step = 15, upperBound = 600
        let value = EpisodeCompletionRule.defaultCompletionRemainingSeconds
        XCTAssertEqual(value % step, 0,
                       "the default must be a multiple of the stepper's step, or a user who "
                       + "nudges it once can never get back to it")
        XCTAssertLessThanOrEqual(value, upperBound)
    }
}
