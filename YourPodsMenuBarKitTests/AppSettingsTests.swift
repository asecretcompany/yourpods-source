import Foundation
import XCTest

@testable import YourPodsMenuBarKit

/// The bar's settings, which are the whole reason `BarSettings` had a `clamped` property in
/// the first place: the Omarchy host validated `manifest.json` for us and nothing does
/// here, so every value is clamped on the way in rather than trusted.
@MainActor final class AppSettingsTests: XCTestCase {

    // MARK: - Defaults

    func test_defaultsAreTheTitlePreset_scrollingAt25In160Points() {
        // Once Mac Extras unlocks the bar, it starts as a scrolling title at 25 points a second
        // in at most 160 points (the original default was Minimal, glyph only, at 30 and 180).
        // The other knob defaults carried over from `manifest.json` are the values a preset does
        // *not* touch.
        let s = AppSettings()
        XCTAssertTrue(s.preset == .title)
        XCTAssertTrue(s.titleMode == .scroll)
        XCTAssertTrue(s.timeDisplay == .none)
        XCTAssertTrue(!s.showChomper)
        XCTAssertTrue(!s.showVisualizer)
        XCTAssertTrue(s.titleScrollSpeed == 25)
        XCTAssertTrue(s.maxWidth == 160)
        XCTAssertTrue(s.visualizerBars == 9)
        XCTAssertTrue(s.visualizerBarThickness == 2)
    }
    func test_shortcutAndLoginAreLocalSnapshotDefaults() {
        let settings = AppSettings()
        XCTAssertEqual(settings.hotKeyChord, .default)
        XCTAssertFalse(settings.launchAtLogin)
    }

    func test_titleFontSizeZeroMeansFollowTheMenuBar() {
        // Not a magic number of ours: 0 is what `NSFont.menuBarFont(ofSize:)` already
        // reads as "the system size", so the setting and the API agree.
        XCTAssertTrue(AppSettings().titleFontSize == 0)
        XCTAssertTrue(AppSettings(titleFontSize: 0).clamped.titleFontSize == 0)
    }

    // MARK: - Clamping

    func test_numericKnobsAreClampedOnTheWayIn() {
        var s = AppSettings()
        s.titleScrollSpeed = 0
        s.maxWidth = 10
        s.visualizerBars = 1
        s.visualizerBarThickness = 0

        let c = s.clamped
        XCTAssertTrue(c.titleScrollSpeed == 5)
        XCTAssertTrue(c.maxWidth == 80)
        XCTAssertTrue(c.visualizerBars == 3)
        XCTAssertTrue(c.visualizerBarThickness == 2)   // `Panel.qml:45` floors at 2
    }

    func test_numericKnobsHaveCeilingsToo() {
        var s = AppSettings()
        s.titleScrollSpeed = 5_000
        s.maxWidth = 5_000
        s.visualizerBars = 99
        s.visualizerBarThickness = 40
        s.titleFontSize = 40

        let c = s.clamped
        XCTAssertTrue(c.titleScrollSpeed == 200)
        XCTAssertTrue(c.maxWidth == 480)
        XCTAssertTrue(c.visualizerBars == 24)
        XCTAssertTrue(c.visualizerBarThickness == 6)
        XCTAssertTrue(c.titleFontSize == 18)
    }

    func test_aNonZeroTitleFontSizeIsFlooredIntoLegibility() {
        // 0 is a legal value meaning "follow the bar"; 3 is not, and rounding it up is
        // better than drawing a title nobody can read in a 30 pt bar.
        XCTAssertTrue(AppSettings(titleFontSize: 3).clamped.titleFontSize == 9)
        XCTAssertTrue(AppSettings(titleFontSize: 12).clamped.titleFontSize == 12)
    }

    func test_clampingIsIdempotent() {
        var s = AppSettings()
        s.maxWidth = 5_000
        s.visualizerBars = 0
        XCTAssertTrue(s.clamped == s.clamped.clamped)
    }

    func test_nonFiniteValuesDegradeRatherThanPropagate() {
        // A NaN width silently poisons every width comparison downstream — the label
        // budget, the ceiling, and the intrinsic size of the status item.
        var s = AppSettings()
        s.maxWidth = .nan
        s.titleScrollSpeed = .infinity
        s.titleFontSize = .nan

        let c = s.clamped
        XCTAssertTrue(c.maxWidth == AppSettings().maxWidth)
        XCTAssertTrue(c.titleScrollSpeed == AppSettings().titleScrollSpeed)
        XCTAssertTrue(c.titleFontSize == 0)
    }

    // MARK: - Presets

    func test_presetsSetOnlyThePresentationKnobs() {
        var s = AppSettings()
        s.titleScrollSpeed = 42
        s.maxWidth = 300
        s.visualizerBars = 15

        let everything = s.applying(.everything)
        XCTAssertTrue(everything.titleMode == .scroll)
        XCTAssertTrue(everything.timeDisplay == .elapsed)
        XCTAssertTrue(everything.showChomper)
        XCTAssertTrue(everything.showVisualizer)
        // Untouched: a preset is a shortcut through four switches, not a reset.
        XCTAssertTrue(everything.titleScrollSpeed == 42)
        XCTAssertTrue(everything.maxWidth == 300)
        XCTAssertTrue(everything.visualizerBars == 15)
    }

    func test_theTitlePresetIsGlyphPlusTitleAndNothingElse() {
        let s = AppSettings().applying(.title)
        XCTAssertTrue(s.titleMode == .scroll)
        XCTAssertTrue(s.timeDisplay == .none)
        XCTAssertTrue(!s.showChomper)
        XCTAssertTrue(!s.showVisualizer)
    }

    func test_theMinimalPresetIsOneGlyph() {
        let s = AppSettings().applying(.everything).applying(.minimal)
        XCTAssertTrue(s.titleMode == .hidden)
        XCTAssertTrue(s.timeDisplay == .none)
        XCTAssertTrue(!s.showChomper)
        XCTAssertTrue(!s.showVisualizer)
    }

    func test_everyPresetRoundTripsThroughDetection() {
        for preset in BarPreset.allCases {
            XCTAssertTrue(AppSettings().applying(preset).preset == preset)
        }
    }

    func test_anUnrecognisedCombinationIsCustom() {
        var s = AppSettings().applying(.title)
        s.showVisualizer = true
        XCTAssertTrue(s.preset == nil)
    }

    func test_changingANonPresentationKnobDoesNotLeaveThePreset() {
        // Otherwise the form would snap to "Custom" the moment someone nudged the
        // scroll speed, which reads as having lost their preset.
        var s = AppSettings().applying(.everything)
        s.titleScrollSpeed = 90
        s.visualizerBars = 20
        XCTAssertTrue(s.preset == .everything)
    }

    // MARK: - Enums

    func test_displayEnumsParseLooselyAndDegradeToTheDefault() {
        XCTAssertTrue(TimeDisplay(setting: "Remaining") == .remaining)
        XCTAssertTrue(TimeDisplay(setting: "REMAINING") == .remaining)
        XCTAssertTrue(TimeDisplay(setting: "Compact") == .none)   // option removed
        XCTAssertTrue(TimeDisplay(setting: nil) == .none)
        XCTAssertTrue(BarEdge(setting: "Left") == .left)
        XCTAssertTrue(BarEdge(setting: "nonsense") == .right)
    }

    func test_timeDisplayRawValuesAreWhatModelTimeLabelParses() {
        // `Model.timeLabel` is the ported, defensive parser; the settings enum feeds it
        // directly, so a rename here silently switches the readout off.
        XCTAssertTrue(Model.timeLabel(mode: TimeDisplay.none.rawValue, position: 10, duration: 100).isEmpty)
        XCTAssertTrue(Model.timeLabel(mode: TimeDisplay.elapsed.rawValue, position: 65, duration: 100) == "1:05")
        XCTAssertTrue(Model.timeLabel(mode: TimeDisplay.remaining.rawValue, position: 65, duration: 100) == "-0:35")
        XCTAssertTrue(Model.timeLabel(mode: TimeDisplay.total.rawValue, position: 65, duration: 100) == "1:05 / 1:40")
        // Verbatim from `manifest.json:104-110`; `Model.timeLabel` matches the
        // substring "total", so shortening this to "Total" would still work and
        // still be a divergence from the source enum for no reason.
        XCTAssertTrue(TimeDisplay.total.rawValue == "Elapsed and total")
    }

}
