import XCTest
@testable import YourPods

/// Settings → About → Show Tips / Show Tips Again, and the two older hints (the Up Next banner, the Mac menu bar hint)
/// obeying the switch. The banner's rule is a pure function; the rows and the two wires are source scans, because a view
/// that never reads the switch fails silently. No test here touches `TipsCenter.shared`: it is bound to the host's real
/// settings, and a test must not turn the listener's tips off.
@MainActor
final class TipsSettingsTests: XCTestCase {

    private func source(_ path: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
    }

    /// The text of `SettingsView`'s `if pane.shows(.about) { … }` block, strings kept, comments and iOS-only arms dropped.
    private func aboutBlock() throws -> [Character] {
        let view = SourceScanning.prepared(try source("YourPods/YourPods/Views/SettingsView.swift"), keepStrings: true)
        let gate = try XCTUnwrap(SourceScanning.indices(of: "if pane.shows(.about) {", in: view).first, "the About gate is there")
        let open = try XCTUnwrap(view[gate...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(view, open: open))
        return Array(view[open...close])
    }

    // MARK: - The Up Next banner

    func test_queueInfoBanner_hiddenWhenTipsAreOff() {
        let table: [(hasSeen: Bool, dismissed: Bool, tipsEnabled: Bool, shown: Bool)] = [
            (false, false, true, true),
            (false, false, false, false),
            (false, true, true, false),
            (false, true, false, false),
            (true, false, true, false),
            (true, false, false, false),
            (true, true, true, false),
            (true, true, false, false),
        ]
        for row in table {
            XCTAssertEqual(
                QueueInfoBanner.isShown(hasSeen: row.hasSeen, dismissedThisSession: row.dismissed, tipsEnabled: row.tipsEnabled),
                row.shown,
                "hasSeen=\(row.hasSeen) dismissed=\(row.dismissed) tipsEnabled=\(row.tipsEnabled)")
        }
    }

    /// `QueueView` has to ask `isShown`, with the live switch and the old state's polarity: `showDismissableMessage` is true
    /// until dismissed, so "dismissed this session" is its negation.
    func test_queueView_asksTheBannerRule_withTheLiveSwitch() throws {
        let view = String(SourceScanning.prepared(try source("YourPods/YourPods/Views/QueueView.swift"), keepStrings: true))
        let compact = view.filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains("QueueInfoBanner.isShown(hasSeen:hasSeenQueueMessage,dismissedThisSession:!showDismissableMessage,tipsEnabled:settingsManager.tipsEnabled)"),
                      "QueueView.body shows the banner only through QueueInfoBanner.isShown, with settingsManager.tipsEnabled")
        XCTAssertFalse(compact.contains("if!hasSeenQueueMessage&&showDismissableMessage{"), "the old condition, which ignored the switch, is gone")
    }

    // MARK: - Where the rows sit

    func test_settingsAboutSection_hasTipsRowsAfterGettingStarted() throws {
        let about = try aboutBlock()
        let show = SourceScanning.indices(of: "\"settings.tips.show\"", in: about)
        let showAgain = SourceScanning.indices(of: "\"settings.tips.showAgain\"", in: about)
        XCTAssertEqual(show.count, 1, "the Show Tips toggle is in About, once (the quotes keep it apart from showAgain and the hint keys)")
        XCTAssertEqual(showAgain.count, 1, "the Show Tips Again button is in About, once")

        let anchor = SourceScanning.indices(of: "GetStartedSettingsRow(", in: about).first
            ?? SourceScanning.indices(of: "Text(\"Build\")", in: about).first
        let after = try XCTUnwrap(anchor, "About draws Show Getting Started, or at least Build, for the rows to follow")
        let first = try XCTUnwrap(show.first)
        let second = try XCTUnwrap(showAgain.first)
        XCTAssertGreaterThan(first, after, "Show Tips comes after Show Getting Started")
        XCTAssertGreaterThan(second, first, "Show Tips Again comes after Show Tips")
    }

    /// Both rows act through `TipsCenter` (so the gate parameter, the saved flag and the reset request stay in one place),
    /// each says what it does to VoiceOver, the reset says out loud what it will do, and the footer sits under them.
    func test_tipsRows_actThroughTheCenter_andSpeakToVoiceOver() throws {
        let about = String(try aboutBlock())
        let compact = about.filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains("get:{settings.tipsEnabled}"), "the toggle reads the saved switch")
        XCTAssertTrue(compact.contains("TipsCenter.shared.setTipsEnabled($0)"), "the toggle writes through the center")
        XCTAssertTrue(compact.contains("TipsCenter.shared.requestHistoryReset()"), "Show Tips Again asks the center for the reset")
        XCTAssertTrue(compact.contains("AccessibilityNotification.Announcement(Self.tipsFooter).post()"),
                      "Show Tips Again says aloud that tips return the next time YourPods opens")
        XCTAssertTrue(compact.contains("footer:{Text(Self.tipsFooter)}"), "the footer sits under the rows")
        XCTAssertEqual(compact.components(separatedBy: ".accessibilityHint(String(localized:\"a11y.settings.tips.show.hint\"").count - 1, 1,
                       "the toggle has its hint")
        XCTAssertEqual(compact.components(separatedBy: ".accessibilityHint(String(localized:\"a11y.settings.tips.showAgain.hint\"").count - 1, 1,
                       "the button has its hint")
    }

    // MARK: - The footer

    /// The reset is deferred, so the footer must say "the next time you open YourPods". Pinned to the
    /// timing constant so the words and the behavior cannot drift apart. `String(localized:)` takes its key as a literal, so
    /// `tipsFooter` cannot be built from `tipsFooterKey`; the scan ties the two together, so the key the test pins is the one
    /// the footer reads.
    func test_tipsFooter_followsTheResetTiming() throws {
        XCTAssertEqual(SettingsView.tipsFooterKey, "settings.tips.footer.nextLaunch")
        XCTAssertTrue(TipsReset.appliesAtNextLaunch, "the footer says the next launch; the reset applies at the next launch")

        let view = SourceScanning.prepared(try source("YourPods/YourPods/Views/SettingsView.swift"), keepStrings: true)
        let decl = try XCTUnwrap(SourceScanning.indices(of: "static var tipsFooter: String {", in: view).first, "tipsFooter is declared")
        let open = try XCTUnwrap(view[decl...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(view, open: open))
        let body = String(view[open...close]).filter { !$0.isWhitespace }
        XCTAssertTrue(body.contains("String(localized:\"\(SettingsView.tipsFooterKey)\""), "tipsFooter reads the catalog entry tipsFooterKey names")
    }

    // MARK: - The Mac menu bar hint

    func test_macMenuBarHost_passesTheSwitchToTheDiscovery_andGatesTheOverlay() throws {
        let host = String(SourceScanning.masked(try source("YourPods/YourPods/Mac/MacMenuBarLiveSource.swift")))
        let compact = host.filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains("tipsEnabled:{settings.tipsEnabled}"), "the live discovery reads the saved switch")
        XCTAssertTrue(compact.contains("!hintDismissed,settings.tipsEnabled,hintPresented||"),
                      "a hint already on screen goes when the switch goes off")
    }
}
