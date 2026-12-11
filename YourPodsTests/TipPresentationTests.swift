import XCTest
@testable import YourPods

/// How tips are presented while VoiceOver runs: no popover (it would take focus from the control the listener is on, and
/// VoiceOver cannot run in the Simulator, so the device check is owed in platform_feature_checklist.md); inline tips stay,
/// read in order with the screen.
final class TipPresentationTests: XCTestCase {

    func test_policy() {
        let rows: [(voiceOver: Bool, popover: Bool)] = [
            (true, false),
            (false, true),
        ]
        for row in rows {
            XCTAssertEqual(TipPresentationPolicy.presentsPopover(voiceOverRunning: row.voiceOver), row.popover, "popover, VoiceOver \(row.voiceOver)")
        }
    }

    /// The popover modifier, comments blanked and whitespace removed.
    private func popoverModifier() throws -> String {
        let url = SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/Tips/YourPodsTip.swift")
        let text = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8))).filter { !$0.isWhitespace }
        let start = try XCTUnwrap(text.range(of: "privatestructYourPodsPopoverTipModifier"), "the popover modifier moved or was renamed")
        let end = try XCTUnwrap(text[start.upperBound...].range(of: "structYourPodsInlineTip"))
        return String(text[start.lowerBound..<end.lowerBound])
    }

    func test_popoverModifier_presentsNothing_andRecordsNoDay_whileVoiceOverRuns() throws {
        let modifier = try popoverModifier()
        XCTAssertTrue(modifier.contains("@Environment(\\.accessibilityVoiceOverEnabled)privatevarvoiceOverRunning"),
                      "the modifier reads whether VoiceOver runs")
        XCTAssertTrue(modifier.contains("letsuppressed=!TipPresentationPolicy.presentsPopover(voiceOverRunning:voiceOverRunning)"))
        XCTAssertTrue(modifier.contains(".popoverTip(held||suppressed?nil:tip,"), "a suppressed popover passes nil to popoverTip")
        XCTAssertTrue(modifier.contains("ShowingKey(tipID:tip.id,held:held,suppressed:suppressed)"),
                      "the TipKit feed restarts when VoiceOver starts or stops")
        XCTAssertTrue(modifier.contains("TipActionRouting.feed(recorder,from:tip,held:held||suppressed)"),
                      "and is skipped while suppressed, so a popover nobody saw uses none of its two days")
    }

    func test_inlineTip_isUnchangedByVoiceOver() throws {
        let url = SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/Tips/YourPodsTip.swift")
        let text = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8))).filter { !$0.isWhitespace }
        let start = try XCTUnwrap(text.range(of: "structYourPodsInlineTip"))
        let end = try XCTUnwrap(text[start.upperBound...].range(of: "privateenumTipActionRouting"))
        let inline = text[start.lowerBound..<end.lowerBound]
        XCTAssertFalse(inline.contains("accessibilityVoiceOverEnabled"), "an inline tip is read in order; VoiceOver does not hide it")
        XCTAssertFalse(inline.contains("TipViewStyle"), "VO_HEADER = system: TipView's own layout already reads title, message, actions, Close")
    }
}
