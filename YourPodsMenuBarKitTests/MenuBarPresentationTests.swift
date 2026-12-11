import XCTest
import AppKit
@testable import YourPodsMenuBarKit

@MainActor final class MenuBarPresentationTests: XCTestCase {
    func test_openControlsHaveDistinctPackagedLabelsAndHintsInEveryLocale() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("YourPodsMenuBarKit/Localizable.xcstrings"))
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: [String: Any]])
        for locale in ["en", "de", "es", "fr", "it", "nl"] {
            let path = try XCTUnwrap(KitLocalization.bundle.path(forResource: locale, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            var labels: [String] = [], hints: [String] = []
            for context in PanelView.OpenContext.allCases {
                for (key, isLabel) in [(context.labelKey, true), (context.hintKey, false)] {
                    let entry = try XCTUnwrap(strings[key], key)
                    let translations = try XCTUnwrap(entry["localizations"] as? [String: [String: Any]])
                    let unit = try XCTUnwrap(translations[locale]?["stringUnit"] as? [String: String])
                    XCTAssertEqual(unit["state"], "translated", "\(locale):\(key)")
                    let copy = try XCTUnwrap(unit["value"])
                    XCTAssertFalse(copy.isEmpty)
                    XCTAssertEqual(bundle.localizedString(forKey: key, value: nil, table: "Localizable"), copy)
                    if isLabel { labels.append(copy) } else { hints.append(copy) }
                }
            }
            XCTAssertEqual(Set(labels).count, 3, "\(locale): footer, empty queue and sync notice labels must differ")
            XCTAssertEqual(Set(hints).count, 3, "\(locale): each Open control describes its purpose")
        }
        for context in PanelView.OpenContext.allCases {
            XCTAssertEqual(context.accessibilityLabel, KitLocalization.text(context.labelKey))
            XCTAssertEqual(context.accessibilityHint, KitLocalization.text(context.hintKey))
        }
    }

    func test_eachRequiredOpenEntryConsumesItsContextCopyAndSharedAppAction() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPodsMenuBarKit/Panel/PanelView.swift"), encoding: .utf8)
        for context in ["footer", "emptyQueue", "syncNotice"] {
            XCTAssertEqual(source.components(separatedBy: "openButton(." + context + ")").count - 1, 1,
                           "Each required presentation slot must pass its own context")
        }
        XCTAssertTrue(source.contains(".accessibilityLabel(context.accessibilityLabel)"))
        XCTAssertTrue(source.contains(".accessibilityHint(context.accessibilityHint)"))
        XCTAssertEqual(source.components(separatedBy: "model.onOpenYourPods?()").count - 1, 1,
                       "All three buttons retain one app-owned action route")
    }

    func test_keysAreHandledOnlyByTheKeyPanelAndSystemShortcutsPassThrough() {
        let cases: [(UInt16, NSEvent.ModifierFlags, Bool, PanelKey?)] = [
            (49, [], true, .togglePlayPause), (126, [], true, .up), (125, [], true, .down),
            (36, [], true, .activate), (76, [], true, .activate), (53, [], true, .escape),
            (49, [], false, nil), (36, .command, true, nil), (49, .control, true, nil),
            (49, .option, true, nil), (15, [], true, nil),
            (49, [.control, .option], true, nil), (126, [.control, .option], true, nil),
            (125, [.control, .option, .shift], true, nil), (36, [.control, .option], true, nil)]
        for (code, modifiers, key, expected) in cases {
            XCTAssertEqual(PanelController.keyAction(keyCode: code, characters: nil, modifiers: modifiers, isKey: key), expected)
        }
    }
    // menubarkit-3: holding Space or Return must act once, not flap playback.
    func test_aHeldKeyRepeatsNavigationButNeverReTogglesPlaybackOrReActivates() {
        let rows: [(PanelKey, Bool)] = [
            (.up, true), (.down, true),                       // arrows keep moving the cursor
            (.togglePlayPause, false), (.activate, false),    // Space and Return act once per press
            (.escape, false)]                                  // a second Esc has nothing left to close
        for (key, repeats) in rows {
            XCTAssertEqual(key.repeatsWhileHeld, repeats, "\(key)")
        }
    }
    // menubarkit-6: the position moves twice a second and changes neither accessibility string.
    func test_onlyAChangedStatusOrTitleRewritesTheButtonsAccessibility() {
        let playing = BarState(status: .playing, title: "A", positionSec: 1, durationSec: 60)
        var ticked = playing; ticked.positionSec = 1.5
        var retitled = playing; retitled.title = "B"
        var paused = playing; paused.status = .paused
        let rows: [(BarState?, BarState, Bool, Bool)] = [
            (nil, playing, true, true),        // first state always applies
            (playing, ticked, false, false),   // a tick changes neither
            (playing, retitled, false, true),
            (playing, paused, true, false)]
        for (old, new, label, value) in rows {
            let changes = StatusItemController.accessibilityChanges(from: old, to: new)
            XCTAssertEqual(changes.label, label, "\(new)")
            XCTAssertEqual(changes.value, value, "\(new)")
        }
    }

    private func queued(_ count: Int) -> PanelContent {
        PanelContent.make(from: PanelState(queue: (1...count).map {
            QueueItem(title: "Episode \($0)", episodeUrl: "https://example.invalid/\($0).mp3") }))
    }

    func test_aClosedPanelIsNotHandedContentOnEveryPlaybackTickButIsCaughtUpWhenItOpens() {
        let model = PanelModel()
        let controller = MenuBarController(state: BarState(), content: PanelContent(), model: model, settings: AppSettings())
        let panel = PanelController(model: model, presentation: .init(
            permitsPresentation: { true }, isVisible: { _ in false }, present: { _ in },
            dismiss: { _ in }, installsMonitors: false))
        defer { panel.invalidate() }
        controller.attachPanelForTesting(panel)
        controller.update(state: BarState(), content: queued(3))
        XCTAssertEqual(controller.content.rows.count, 3, "the controller always holds the latest")
        XCTAssertTrue(model.content.rows.isEmpty, "a closed panel is not rebuilt for nobody")
        controller.present(panel, anchor: nil)
        XCTAssertEqual(model.content.rows.count, 3, "caught up as it opens")
    }

    func test_withNoPanelTheModelStillFollowsTheLatestContent() {
        let model = PanelModel()
        let controller = MenuBarController(state: BarState(), content: PanelContent(), model: model, settings: AppSettings())
        controller.update(state: BarState(), content: queued(2))
        XCTAssertEqual(model.content.rows.count, 2)
    }

    func test_statusClickDoesNotDismissBeforeItsToggleRuns() {
        for (panel, status, expected) in [(false, true, false), (true, false, false), (false, false, true)] {
            XCTAssertEqual(PanelController.shouldDismissForClick(insidePanel: panel, insideStatusItem: status), expected)
        }
    }
    func test_brandMarkIsLoadedFromTheFrameworkRatherThanTheHost() throws {
        let url = try XCTUnwrap(BrandMark.resourceURL)
        XCTAssertTrue(url.path.contains("YourPodsMenuBarKit.framework"))
        let image = try XCTUnwrap(BrandMark.template)
        XCTAssertTrue(image.isTemplate); XCTAssertGreaterThan(image.size.width, 0)
    }

    func test_statusContextMenuShowsMeaningfulIconsAndPreservesActionsAndHotKey() {
        let chord = HotKeyChord(keyCode: 16, modifiers: [.command, .shift])
        let menu = StatusItemMenuBuilder.make(target: self, hotKeyChord: chord,
            showPlayerAction: #selector(showPlayerAction(_:)),
            openYourPodsAction: #selector(openYourPodsAction(_:)),
            settingsAction: #selector(settingsAction(_:)),
            quitAction: #selector(quitAction(_:)))
        let expectedTitles = ["Show Player", "Open YourPods", "Settings…", "Quit YourPods"]
        let expectedActions = [#selector(showPlayerAction(_:)), #selector(openYourPodsAction(_:)),
                               #selector(settingsAction(_:)), #selector(quitAction(_:))]
        let expectedSymbols = ["play.rectangle", "macwindow", "gearshape", "power"]

        XCTAssertEqual(menu.items.map(\.title), expectedTitles.map(KitLocalization.text))
        XCTAssertEqual(menu.items.map(\.action), expectedActions)
        XCTAssertTrue(menu.items.allSatisfy { $0.target === self })
        XCTAssertEqual(menu.items[0].keyEquivalent, chord.keyEquivalent)
        XCTAssertEqual(menu.items[0].keyEquivalentModifierMask, chord.significantModifiers)
        for (index, pair) in zip(menu.items, expectedSymbols).enumerated() {
            let (item, symbol) = pair
            XCTAssertEqual(StatusItemMenuBuilder.symbolName(for: expectedTitles[index]), symbol)
            XCTAssertNotNil(item.image, item.title)
            guard let image = item.image else { continue }
            XCTAssertTrue(image.isTemplate, item.title)
            XCTAssertEqual(image.accessibilityDescription, item.title)
            if #available(macOS 27.0, *) {
                XCTAssertEqual(item.preferredImageVisibility, .visible, item.title)
            }
        }
    }

    @objc private func showPlayerAction(_ sender: NSMenuItem) {}
    @objc private func openYourPodsAction(_ sender: NSMenuItem) {}
    @objc private func settingsAction(_ sender: NSMenuItem) {}
    @objc private func quitAction(_ sender: NSMenuItem) {}

    func test_artworkPresentationKeepsItsFixedFrame() {
        XCTAssertEqual(PanelView.artworkSide, 56)
        XCTAssertEqual(PanelView.width, 360)
    }
    func test_voiceOverModifierKeysDoNotAlsoRunThePlainSpaceAction() {
        let model = PanelModel()
        var presses = 0
        model.onTogglePlayPause = { presses += 1 }
        for modifiers: NSEvent.ModifierFlags in [[.control, .option], [.control, .option, .shift]] {
            if let key = PanelController.keyAction(keyCode: 49, characters: " ", modifiers: modifiers, isKey: true) {
                model.handle(key)
            }
        }
        XCTAssertEqual(presses, 0, "AppKit accessibility commands pass through without an extra model press")
        if let key = PanelController.keyAction(keyCode: 49, characters: " ", modifiers: [], isKey: true) {
            model.handle(key)
        }
        XCTAssertEqual(presses, 1, "One plain event takes exactly one model route")
        let drawing = BarContentView()
        drawing.setAccessibilityElement(false)
        XCTAssertFalse(drawing.isAccessibilityElement(), "Only the enclosing status button exposes a press target")
    }
    func test_focusLossClosesForAnotherWindowButProtectsShowStatusClickAndTeardown() {
        for event: NSEvent.EventType in [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp] {
            XCTAssertTrue(PanelController.isStatusClick(eventType: event, insideStatusItem: true))
            XCTAssertFalse(PanelController.isStatusClick(eventType: event, insideStatusItem: false))
        }
        XCTAssertFalse(PanelController.isStatusClick(eventType: .keyDown, insideStatusItem: true),
                       "Pointer over the status item does not suppress keyboard focus loss")
        XCTAssertFalse(PanelController.isStatusClick(eventType: nil, insideStatusItem: true))
        let cases: [(Bool, Bool, Bool, Bool, Bool)] = [
            (true, false, false, false, true), // Other window, Command-backtick, keyboard focus.
            (true, true, false, false, false), // Synchronous show/makeKey stack.
            (true, false, false, true, false), // Status mouse-down before its mouse-up toggle.
            (true, false, true, false, false), // orderOut cannot recursively close.
            (false, false, false, false, false)] // Already closed or invalidated.
        for (open, showing, closing, statusClick, expected) in cases {
            XCTAssertEqual(PanelController.shouldCloseOnFocusLoss(isOpen: open, isShowing: showing,
                isClosing: closing, clickingStatusItem: statusClick), expected)
            var closed = 0
            PanelController.routeFocusLoss(isOpen: open, isShowing: showing,
                isClosing: closing, clickingStatusItem: statusClick, close: { closed += 1 })
            XCTAssertEqual(closed, expected ? 1 : 0)
        }
    }
}
