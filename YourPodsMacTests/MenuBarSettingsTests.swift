import XCTest
import AppKit
@testable import YourPods
import YourPodsMenuBarKit

@MainActor final class MenuBarSettingsTests: XCTestCase {
    func test_recorderInputReachesHeldMenuChordAndCancelsOnlyUnmodifiedEscape() throws {
        let registrar = RecorderRegistrar()
        let hotKey = GlobalHotKey(registrar: registrar)
        XCTAssertTrue(hotKey.register(.default, action: {}))
        let actions = MenuBarSettingsActions(unlocked: { true }, visible: { true }, login: { false },
            heldShortcut: { hotKey.displayString }, requestMacUnlock: {}, changeVisibility: { _ in },
            changeHotKey: { hotKey.register($0, action: {}) }, changeLogin: { _ in false })
        for (code, equivalent) in [(UInt16(49), " "), (36, "\r"), (53, "\u{1b}"), (48, "\t")] {
            let chord = try XCTUnwrap(MenuBarHotKeyRecorder.recordedChord(keyCode: code, modifiers: [.control, .shift, .capsLock]))
            XCTAssertNil(actions.record(chord))
            XCTAssertEqual(hotKey.chord?.keyEquivalent, equivalent)
            XCTAssertEqual(actions.shortcut, chord.displayString)
        }
        XCTAssertNil(MenuBarHotKeyRecorder.recordedChord(keyCode: 53, modifiers: []))
        let old = hotKey.chord
        registrar.accepts = false
        let candidate = try XCTUnwrap(MenuBarHotKeyRecorder.recordedChord(keyCode: 0, modifiers: .control))
        XCTAssertNotNil(actions.record(candidate))
        XCTAssertEqual(hotKey.chord, old)
    }

    func test_lockedUnlockUsesInjectedCallbackOnceAndCannotReachPlatformActions() {
        var unlocks = 0, writes = 0
        let actions = MenuBarSettingsActions(unlocked: { false }, visible: { true }, login: { false }, heldShortcut: { "⌃⇧Y" }, requestMacUnlock: { unlocks += 1 }, changeVisibility: { _ in writes += 1 }, changeHotKey: { _ in writes += 1; return true }, changeLogin: { _ in writes += 1; return true })
        actions.unlock()
        actions.setVisible(true)
        XCTAssertFalse(actions.setLaunchAtLogin(true))
        XCTAssertNotNil(actions.record(.default))
        XCTAssertEqual(unlocks, 1)
        XCTAssertEqual(writes, 0)
    }
    func test_visibilityReadsActualOwnerIncludingDragOutAndRoutesToggle() {
        var actual = true
        let actions = MenuBarSettingsActions(unlocked: { true }, visible: { actual }, login: { false }, heldShortcut: { nil }, requestMacUnlock: {}, changeVisibility: { actual = $0 }, changeHotKey: { _ in false }, changeLogin: { _ in false })
        XCTAssertTrue(actions.isVisible)
        actual = false
        XCTAssertFalse(actions.isVisible)
        actions.setVisible(true)
        XCTAssertTrue(actual)
    }
    func test_recorderRejectedOrFailedCandidateRetainsHeldDisplayAndSuccessReflectsOwner() {
        var held = "⌃⇧Y", calls = 0, accepts = false
        let actions = MenuBarSettingsActions(unlocked: { true }, visible: { true }, login: { false }, heldShortcut: { held }, requestMacUnlock: {}, changeVisibility: { _ in }, changeHotKey: { chord in calls += 1; if accepts { held = chord.displayString }; return accepts }, changeLogin: { _ in false })
        XCTAssertNotNil(actions.record(HotKeyChord(keyCode: 0, modifiers: [])))
        XCTAssertEqual(calls, 0)
        let candidate = HotKeyChord(keyCode: 0, modifiers: [.control, .shift])
        XCTAssertNotNil(actions.record(candidate))
        XCTAssertEqual(actions.shortcut, "⌃⇧Y")
        accepts = true
        XCTAssertNil(actions.record(candidate))
        XCTAssertEqual(actions.shortcut, candidate.displayString)
        XCTAssertEqual(calls, 2)
    }
    func test_loginStartsOffAndOnlySuccessfulProducerChangesOwner() {
        var enabled = false, accepts = false
        let actions = MenuBarSettingsActions(unlocked: { true }, visible: { true }, login: { enabled }, heldShortcut: { nil }, requestMacUnlock: {}, changeVisibility: { _ in }, changeHotKey: { _ in false }, changeLogin: { value in if accepts { enabled = value }; return accepts })
        XCTAssertFalse(actions.launchAtLogin)
        XCTAssertFalse(actions.setLaunchAtLogin(true))
        XCTAssertFalse(actions.launchAtLogin)
        accepts = true
        XCTAssertTrue(actions.setLaunchAtLogin(true))
        XCTAssertTrue(actions.launchAtLogin)
        XCTAssertTrue(actions.setLaunchAtLogin(false))
        XCTAssertFalse(actions.launchAtLogin)
    }
    func test_discoveryRemainsPendingUntilVisibleAppearanceAndIsConsumedOnce() {
        var seen = false, writes = 0
        let hint = MacMenuBarDiscovery(seen: { seen }, markSeen: { seen = true; writes += 1 }, tipsEnabled: { true })
        XCTAssertFalse(hint.shouldPresent(statusVisible: false, mainWindowVisible: true))
        XCTAssertFalse(hint.shouldPresent(statusVisible: true, mainWindowVisible: false))
        XCTAssertFalse(hint.didAppear(statusVisible: true, mainWindowVisible: false))
        XCTAssertEqual(writes, 0)
        XCTAssertTrue(hint.shouldPresent(statusVisible: true, mainWindowVisible: true))
        XCTAssertEqual(writes, 0)
        XCTAssertTrue(hint.didAppear(statusVisible: true, mainWindowVisible: true))
        XCTAssertFalse(hint.shouldPresent(statusVisible: true, mainWindowVisible: true))
        XCTAssertFalse(hint.didAppear(statusVisible: true, mainWindowVisible: true))
        XCTAssertEqual(writes, 1)
    }
    func test_discovery_neverPresentsWhileTipsAreOff() {
        var writes = 0
        let hint = MacMenuBarDiscovery(seen: { false }, markSeen: { writes += 1 }, tipsEnabled: { false })
        XCTAssertFalse(hint.shouldPresent(statusVisible: true, mainWindowVisible: true))
        XCTAssertFalse(hint.didAppear(statusVisible: true, mainWindowVisible: true))
        XCTAssertEqual(writes, 0, "a hint that did not show must not be marked seen")
    }
    func test_discoveryUsesOnlyActuallyHeldChordOrOmitsShortcutSentence() {
        XCTAssertEqual(MacMenuBarDiscovery.message(heldShortcut: "⌃⇧A"), "YourPods is in your menu bar — press ⌃⇧A. If you can’t see it, your menu bar may be full.")
        let absent = MacMenuBarDiscovery.message(heldShortcut: nil)
        XCTAssertEqual(absent, "YourPods is in your menu bar. If you can’t see it, your menu bar may be full.")
        XCTAssertFalse(absent.contains("⌃⇧Y"))
    }
    func test_livePreviewUsesExistingPlaybackValuesWithoutConstructingController() {
        let settings = AppSettings().applying(.everything)
        let preview = MacMenuBarPreview.state(hasCurrent: true, playing: true, buffering: false, playbackError: false, syncAttention: false, title: "Episode", position: 61, duration: 100, settings: settings)
        XCTAssertEqual(preview.status, .playing)
        XCTAssertEqual(preview.title, "Episode")
        XCTAssertEqual(preview.positionSec, 61)
        XCTAssertEqual(preview.durationSec, 100)
        XCTAssertEqual(preview.settings, settings)
        XCTAssertEqual(MenuBarController.liveStatusItemCount, 0)
    }
    func test_localAppearanceSnapshotRoundTripsAndClampsWithoutChangingShortcutOrLogin() {
        var settings = AppSettings().applying(.everything)
        settings.maxWidth = 999; settings.titleFontSize = 13; settings.titleScrollSpeed = 88
        settings.titleScrollExtent = .always; settings.timePosition = .left
        settings.visualizerPosition = .left; settings.visualizerMotion = .hover
        settings.visualizerBars = 19; settings.visualizerBarThickness = 4
        let roundTrip = MenuBarAppearancePreferences.decode(MenuBarAppearancePreferences.encode(settings))
        XCTAssertEqual(roundTrip, settings.clamped)
        XCTAssertEqual(MenuBarAppearancePreferences.decode(nil), AppSettings())
        XCTAssertEqual(MenuBarAppearancePreferences.decode("malformed"), AppSettings())
    }
}

@MainActor private final class RecorderRegistrar: CarbonHotKeyRegistering {
    var accepts = true
    func register(_ chord: HotKeyChord, id: UInt32, handler: @escaping @MainActor () -> Void) -> Bool { accepts }
    func unregister(id: UInt32) {}
}
