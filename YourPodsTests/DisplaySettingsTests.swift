import SwiftUI
import XCTest
@testable import YourPods

final class MotionPreferenceTests: XCTestCase {
    func test_animation_isDropped_whenReduceMotionIsOn() {
        let designed = Animation.easeInOut(duration: 0.3)
        XCTAssertEqual(MotionPreference.animation(designed, reduceMotion: false), designed)
        XCTAssertNil(MotionPreference.animation(designed, reduceMotion: true))
    }

    func test_loopingEffects_stopUnderReduceMotion() {
        XCTAssertTrue(MotionPreference.allowsLoopingEffects(reduceMotion: false))
        XCTAssertFalse(MotionPreference.allowsLoopingEffects(reduceMotion: true))
    }
}

final class ContrastPreferenceTests: XCTestCase {
    func test_textOpacity_isOpaqueUnderIncreaseContrast() {
        let rows: [(Double, ColorSchemeContrast, Double)] = [
            (0.8, .standard, 0.8), (0.8, .increased, 1), (0.9, .standard, 0.9), (0.9, .increased, 1), (1, .increased, 1),
        ]
        for (designed, contrast, expected) in rows {
            XCTAssertEqual(ContrastPreference.textOpacity(designed, contrast: contrast), expected, "\(designed) \(contrast)")
        }
    }

    func test_chipText_fallsBackToPrimaryUnderIncreaseContrast() {
        XCTAssertEqual(ContrastPreference.chipText(.orange, contrast: .standard), .orange)
        XCTAssertEqual(ContrastPreference.chipText(.orange, contrast: .increased), .primary)
        XCTAssertEqual(ContrastPreference.chipText(.red, contrast: .increased), .primary)
    }
}

final class NoteColorLabelTests: XCTestCase {
    /// The wire values ("blue" …) stay on disk; only what is spoken and shown is localized. The
    /// tests run in English.
    func test_colorLabel_namesEachNoteColour_andPassesAnUnknownOneThrough() {
        let rows: [(String, String)] = [
            ("blue", "Blue"), ("green", "Green"), ("purple", "Purple"), ("yellow", "Yellow"), ("red", "Red"),
            ("teal", "teal"),
        ]
        for (stored, spoken) in rows {
            XCTAssertEqual(AddEditNoteSheet.colorLabel(for: stored), spoken, stored)
        }
    }
}
