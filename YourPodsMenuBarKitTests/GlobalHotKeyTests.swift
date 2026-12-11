import AppKit
import Carbon.HIToolbox
import XCTest
@testable import YourPodsMenuBarKit

@MainActor final class GlobalHotKeyTests: XCTestCase {
    func test_recordableSpecialChordsUseNativeMenuCharactersWhileKeepingDisplayGlyphs() {
        let rows: [(Int, String, String)] = [
            (kVK_Space, " ", "Space"), (kVK_Return, "\r", "↩"),
            (kVK_Escape, "\u{1b}", "⎋"), (kVK_Tab, "\t", "⇥")]
        for (keyCode, equivalent, display) in rows {
            let chord = HotKeyChord(keyCode: UInt16(keyCode), modifiers: [.control, .shift])
            XCTAssertNil(chord.rejection)
            XCTAssertEqual(chord.keyEquivalent, equivalent)
            XCTAssertTrue(chord.displayString.hasSuffix(display))
        }
    }
    /// No keyboard layout at all: the ANSI table the glyphs fall back to.
    private let ansi: (UInt16) -> String? = { _ in nil }

    func test_defaultChordIsControlShiftY() {
        let chord = HotKeyChord.default
        XCTAssertEqual(chord.keyCode, UInt16(kVK_ANSI_Y))
        XCTAssertEqual(chord.modifiers, [.control, .shift])
        XCTAssertEqual(chord.displayString(characterFor: ansi), "⌃⇧Y")
    }
    func test_invalidModifierOnlyChordsAreRejected() {
        for key in [kVK_Shift, kVK_Control, kVK_Option, kVK_Command, kVK_Function] {
            let chord = HotKeyChord(keyCode: UInt16(key), modifiers: [.control, .shift])
            XCTAssertNotNil(chord.rejection, "key \(key)")
        }
        XCTAssertNotNil(HotKeyChord(keyCode: UInt16(kVK_ANSI_Y), modifiers: []).rejection)
        XCTAssertNotNil(HotKeyChord(keyCode: UInt16(kVK_ANSI_Y), modifiers: [.option]).rejection)
        XCTAssertNil(HotKeyChord.default.rejection)
    }
    // menubarkit-8: Shift types a capital, so Shift alone cannot be claimed system-wide.
    func test_shiftAloneNeverMakesAGloballyClaimableChord() {
        let needsMore = KitLocalization.text("Add Control or Command to this shortcut.")
        let rows: [(key: Int, modifiers: NSEvent.ModifierFlags, accepted: Bool)] = [
            (kVK_ANSI_A, [.shift], false), (kVK_ANSI_1, [.shift], false), (kVK_Space, [.shift], false),
            (kVK_ANSI_A, [.shift, .option], false), (kVK_ANSI_A, [.option], false),
            // A function key types nothing, so Shift alone is safe there.
            (kVK_F5, [.shift], true),
            (kVK_ANSI_A, [.shift, .control], true), (kVK_ANSI_A, [.shift, .command], true)]
        for row in rows {
            let chord = HotKeyChord(keyCode: UInt16(row.key), modifiers: row.modifiers)
            XCTAssertEqual(chord.rejection == nil, row.accepted, "key \(row.key) \(row.modifiers)")
            if !row.accepted { XCTAssertEqual(chord.rejection, needsMore, "key \(row.key) \(row.modifiers)") }
        }
        let shiftA = HotKeyChord(keyCode: UInt16(kVK_ANSI_A), modifiers: [.shift])
        let fake = FakeCarbonRegistrar()
        XCTAssertFalse(GlobalHotKey(registrar: fake).register(shiftA, action: {}))
        XCTAssertTrue(fake.events.isEmpty, "a refused chord never reaches Carbon")
        XCTAssertNil(HotKeySettings.decode(HotKeySettings.encode(shiftA)),
                     "a Shift-only chord saved by an earlier build falls back to the default")
    }
    // menubarkit-4: the key code is a physical position; the label must follow the layout.
    func test_theGlyphFollowsTheKeyboardLayoutNotTheUSLetterForThePosition() {
        // A German layout: the physical Y position types Z and the Z position types Y.
        let qwertz: (UInt16) -> String? = { code in
            switch Int(code) {
            case kVK_ANSI_Y: "z"
            case kVK_ANSI_Z: "y"
            case kVK_ANSI_Comma: ","
            case kVK_ANSI_Minus: "ß"
            default: nil
            }
        }
        let rows: [(key: Int, display: String, equivalent: String)] = [
            (kVK_ANSI_Y, "⌃⇧Z", "z"), (kVK_ANSI_Z, "⌃⇧Y", "y"),
            (kVK_ANSI_Comma, "⌃⇧,", ","),       // punctuation is no longer "Key 43"
            (kVK_ANSI_Minus, "⌃⇧ß", "ß"),       // capitalising "ß" would make it "SS": left as typed
            (kVK_ANSI_K, "⌃⇧K", "k")]            // a position the layout does not move: the table
        for row in rows {
            let chord = HotKeyChord(keyCode: UInt16(row.key), modifiers: [.control, .shift])
            XCTAssertEqual(chord.displayString(characterFor: qwertz), row.display, "key \(row.key)")
            XCTAssertEqual(chord.keyEquivalent(characterFor: qwertz), row.equivalent, "key \(row.key)")
        }
        // The default chord is the Y position: Carbon fires on it, and the label now says Z.
        XCTAssertEqual(HotKeyChord.default.displayString(characterFor: qwertz), "⌃⇧Z")
    }

    func test_keysThatAreNotLettersKeepTheirOwnGlyphsOnAnyLayout() {
        let everythingIsQ: (UInt16) -> String? = { _ in "q" }
        let rows: [(Int, String)] = [(kVK_Space, "Space"), (kVK_Return, "↩"), (kVK_Escape, "⎋"),
                                     (kVK_Tab, "⇥"), (kVK_F5, "F5")]
        for (key, glyph) in rows {
            let chord = HotKeyChord(keyCode: UInt16(key), modifiers: [.control])
            XCTAssertTrue(chord.displayString(characterFor: everythingIsQ).hasSuffix(glyph), "key \(key)")
        }
        XCTAssertEqual(HotKeyChord(keyCode: UInt16(kVK_F5), modifiers: [.control]).keyEquivalent(characterFor: everythingIsQ),
                       HotKeyChord(keyCode: UInt16(kVK_F5), modifiers: [.control]).keyEquivalent(characterFor: ansi))
        // A layout that reports a control character or nothing sensible falls back to the table.
        let garbage: (UInt16) -> String? = { _ in "\u{3}" }
        XCTAssertEqual(HotKeyChord.default.displayString(characterFor: garbage), "⌃⇧Y")
    }

    func test_theLiveLayoutAnswersWithOneCharacterForALetterKey() {
        let live = HotKeyChord.currentLayoutCharacter(UInt16(kVK_ANSI_A))
        XCTAssertEqual(live?.count, 1, "the current layout's character for the A position: \(String(describing: live))")
        XCTAssertNil(HotKeyChord.currentLayoutCharacter(255), "no such key")
    }

    // No new MainActor.assumeIsolated: a trap there kills the runner.
    func test_noKitSourceAssumesMainActorIsolation() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPodsMenuBarKit")
        let walker = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        var scanned = 0
        for case let url as URL in walker where url.pathExtension == "swift" {
            scanned += 1
            let source = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in source.components(separatedBy: "\n").enumerated() {
                let code = line.components(separatedBy: "//").first ?? ""
                if code.contains("assumeIsolated") { offenders.append("\(url.lastPathComponent):\(index + 1)") }
            }
        }
        XCTAssertGreaterThan(scanned, 10, "the scan found the kit sources")
        XCTAssertEqual(offenders, [])
    }
    func test_keyboardShortcutSerializationRoundTripsAndDerivesMenuEquivalent() {
        let chord = HotKeyChord(keyCode: UInt16(kVK_ANSI_K), modifiers: [.command, .control, .capsLock])
        let encoded = HotKeySettings.encode(chord)
        XCTAssertEqual(HotKeySettings.decode(encoded),
                       HotKeyChord(keyCode: UInt16(kVK_ANSI_K), modifiers: [.command, .control]))
        XCTAssertEqual(chord.keyEquivalent(characterFor: ansi), "k")
        XCTAssertEqual(chord.displayString(characterFor: ansi), "⌃⌘K")
        XCTAssertNil(HotKeySettings.decode("broken"))
    }
    func test_successfulRebindReleasesOldOnlyAfterCandidateSucceeds() {
        let fake = FakeCarbonRegistrar()
        let hotKey = GlobalHotKey(registrar: fake)
        let next = HotKeyChord(keyCode: UInt16(kVK_ANSI_K), modifiers: [.command, .shift])
        XCTAssertTrue(hotKey.register(.default, action: {}))
        XCTAssertTrue(hotKey.register(next, action: {}))
        XCTAssertEqual(fake.events, ["register:1", "register:2", "unregister:1"])
        XCTAssertEqual(hotKey.chord, next)
        XCTAssertEqual(hotKey.displayString, next.displayString)
        XCTAssertEqual(next.displayString(characterFor: ansi), "⇧⌘K")
    }

    func test_failedRebindRetainsOldActualRegistrationAndDisplay() {
        let fake = FakeCarbonRegistrar()
        let hotKey = GlobalHotKey(registrar: fake)
        var invocations = 0
        XCTAssertTrue(hotKey.register(.default, action: { invocations += 1 }))
        fake.failNext = true
        let next = HotKeyChord(keyCode: UInt16(kVK_ANSI_K), modifiers: [.command, .shift])
        XCTAssertFalse(hotKey.register(next, action: {}))
        XCTAssertEqual(fake.events, ["register:1", "register:2"])
        XCTAssertEqual(hotKey.chord, .default)
        XCTAssertEqual(hotKey.displayString, HotKeyChord.default.displayString)
        fake.fire(id: 1)
        XCTAssertEqual(invocations, 1)
    }

    func test_explicitUnregisterClearsHeldChordAndDisplay() {
        let fake = FakeCarbonRegistrar()
        let hotKey = GlobalHotKey(registrar: fake)
        XCTAssertTrue(hotKey.register(.default, action: {}))
        hotKey.unregister()
        XCTAssertEqual(fake.events, ["register:1", "unregister:1"])
        XCTAssertNil(hotKey.chord)
        XCTAssertNil(hotKey.displayString)
    }
    func test_ambientCapsLockDoesNotRebindTheSameEffectiveShortcut() {
        let fake = FakeCarbonRegistrar()
        let hotKey = GlobalHotKey(registrar: fake)
        XCTAssertTrue(hotKey.register(.default, action: {}))
        let ambient = HotKeyChord(keyCode: UInt16(kVK_ANSI_Y), modifiers: [.control, .shift, .capsLock])
        XCTAssertTrue(hotKey.register(ambient, action: {}))
        XCTAssertEqual(fake.events, ["register:1"])
        XCTAssertEqual(hotKey.chord, .default)
    }
    func test_controllerPublishesOnlyHeldShortcutToPanel() {
        let model = PanelModel()
        let controller = MenuBarController(state: BarState(), content: PanelContent(), model: model, settings: AppSettings())
        XCTAssertNil(model.hotKeyDisplay)
        controller.setHotKey(.default)
        XCTAssertEqual(model.hotKeyDisplay, HotKeyChord.default.displayString)
        controller.setHotKey(nil)
        XCTAssertNil(model.hotKeyDisplay)
    }
    func test_heldNonLetterChordPublishesLocalizedDisplayWords() {
        let hotKey = GlobalHotKey(registrar: FakeCarbonRegistrar())
        let model = PanelModel()
        let controller = MenuBarController(state: BarState(), content: PanelContent(), model: model, settings: AppSettings())
        let space = HotKeyChord(keyCode: UInt16(kVK_Space), modifiers: [.control])
        XCTAssertTrue(hotKey.register(space, action: {}))
        controller.setHotKey(hotKey.chord)
        XCTAssertEqual(model.hotKeyDisplay, "⌃Space")

        let unsupported = HotKeyChord(keyCode: 255, modifiers: [.command])
        XCTAssertTrue(hotKey.register(unsupported, action: {}))
        controller.setHotKey(hotKey.chord)
        XCTAssertEqual(model.hotKeyDisplay, "⌘Key 255")
    }
    func test_shortcutDisplayWordsArePackagedInAllSixLocales() throws {
        let expected: [(String, String, String)] = [
            ("en", "Space", "Key %d"), ("de", "Leertaste", "Taste %d"),
            ("es", "Espacio", "Tecla %d"), ("fr", "Espace", "Touche %d"),
            ("it", "Spazio", "Tasto %d"), ("nl", "Spatie", "Toets %d")]
        for (locale, space, fallback) in expected {
            let path = try XCTUnwrap(KitLocalization.bundle.path(forResource: locale, ofType: "lproj"), locale)
            let bundle = try XCTUnwrap(Bundle(path: path), locale)
            XCTAssertEqual(bundle.localizedString(forKey: "Space", value: nil, table: "Localizable"), space, locale)
            XCTAssertEqual(bundle.localizedString(forKey: "Key %d", value: nil, table: "Localizable"), fallback, locale)
        }
    }
}

@MainActor private final class FakeCarbonRegistrar: CarbonHotKeyRegistering {
    var events: [String] = []
    var failNext = false
    var handlers: [UInt32: @MainActor () -> Void] = [:]
    func register(_ chord: HotKeyChord, id: UInt32, handler: @escaping @MainActor () -> Void) -> Bool {
        events.append("register:\(id)")
        if failNext { failNext = false; return false }
        handlers[id] = handler
        return true
    }
    func unregister(id: UInt32) {
        events.append("unregister:\(id)")
        handlers[id] = nil
    }
    func fire(id: UInt32) { handlers[id]?() }
}
