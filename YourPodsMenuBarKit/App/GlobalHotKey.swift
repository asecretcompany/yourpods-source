import AppKit
import Carbon.HIToolbox
import os

nonisolated public struct HotKeyChord: Sendable, Equatable {
    public var keyCode: UInt16
    public var modifiers: NSEvent.ModifierFlags
    public init(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }
    public static let `default` = HotKeyChord(keyCode: UInt16(kVK_ANSI_Y), modifiers: [.control, .shift])
    /// How the chord is written for the person who set it, on the keyboard layout in use.
    public var displayString: String { displayString(characterFor: Self.currentLayoutCharacter) }
    /// `characterFor` answers what a key position types, or nil when that is not known; the
    /// layout can be swapped out so a test does not depend on the keyboard it runs on.
    func displayString(characterFor character: (UInt16) -> String?) -> String {
        var text = ""
        if significantModifiers.contains(.control) { text += "⌃" }
        if significantModifiers.contains(.option) { text += "⌥" }
        if significantModifiers.contains(.shift) { text += "⇧" }
        if significantModifiers.contains(.command) { text += "⌘" }
        if keyCode == UInt16(kVK_Space) { return text + KitLocalization.text("Space") }
        return text + (keyGlyph(characterFor: character).map(Self.capitalized)
            ?? KitLocalization.format("Key %d", Int(keyCode)))
    }

    /// What the key is called. The key code is a physical position, so the character on it
    /// comes from the keyboard layout in use: on a German layout the position the table calls
    /// "Y" is labelled Z. Keys that say the same thing on every layout (Return, Tab, Escape,
    /// the function keys) are fixed, and the ANSI table is the fallback when the layout cannot
    /// say.
    private func keyGlyph(characterFor character: (UInt16) -> String?) -> String? {
        if let fixed = Self.fixedKeyNames[Int(keyCode)] { return fixed }
        if let typed = character(keyCode), let glyph = Self.printable(typed) { return glyph }
        return Self.ansiKeyNames[Int(keyCode)]
    }

    /// The capital form for display, unless that changes the length ("ß" would become "SS").
    private static func capitalized(_ glyph: String) -> String {
        let capital = glyph.uppercased()
        return capital.count == glyph.count ? capital : glyph
    }

    /// One visible character, or nil (control characters, whitespace, several characters).
    private static func printable(_ text: String) -> String? {
        guard text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first,
              scalar.value > 0x20, scalar.value != 0x7F, !(0x80...0x9F).contains(scalar.value) else { return nil }
        return text
    }

    /// The character the current keyboard layout types on `keyCode`, with no modifiers and
    /// no dead keys; nil when the layout has no Unicode data (an input method) or the call
    /// is not on the main thread (the input-source calls are main-thread only).
    static func currentLayoutCharacter(_ keyCode: UInt16) -> String? {
        guard Thread.isMainThread,
              let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let layoutData = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(layoutData) else { return nil }
        var deadKeyState: UInt32 = 0
        var length = 0
        var buffer = [UniChar](repeating: 0, count: 4)
        let keyboardType = CGEventSource(stateID: .hidSystemState)?.keyboardType ?? 0
        let status = bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layout in
            UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDisplay), 0,
                           keyboardType,
                           OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState,
                           buffer.count, &length, &buffer)
        }
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: buffer, count: length)
    }
    public var rejection: String? {
        if [UInt16(kVK_Shift), UInt16(kVK_RightShift), UInt16(kVK_Control), UInt16(kVK_RightControl),
            UInt16(kVK_Option), UInt16(kVK_RightOption), UInt16(kVK_Command), UInt16(kVK_RightCommand),
            UInt16(kVK_CapsLock), UInt16(kVK_Function)].contains(keyCode) || significantModifiers.isEmpty {
            return KitLocalization.text("Choose a key and a modifier.")
        }
        // Option types a character, and so does Shift (a capital): a global claim on either
        // would stop that character being typed in every app. A function key types nothing,
        // so Shift alone is safe there.
        let shiftOnly = significantModifiers == [.shift] && !Self.functionKeys.contains(Int(keyCode))
        if significantModifiers == [.option] || significantModifiers == [.option, .shift] || shiftOnly {
            return KitLocalization.text("Add Control or Command to this shortcut.")
        }
        return nil
    }
    public var significantModifiers: NSEvent.ModifierFlags {
        modifiers.intersection([.control, .option, .shift, .command])
    }
    var carbonModifiers: UInt32 {
        var mask = 0
        if significantModifiers.contains(.control) { mask |= controlKey }
        if significantModifiers.contains(.option) { mask |= optionKey }
        if significantModifiers.contains(.shift) { mask |= shiftKey }
        if significantModifiers.contains(.command) { mask |= cmdKey }
        return UInt32(mask)
    }
    public var keyEquivalent: String { keyEquivalent(characterFor: Self.currentLayoutCharacter) }
    func keyEquivalent(characterFor character: (UInt16) -> String?) -> String {
        // Menu equivalents are unmodified characters, distinct from display glyphs.
        switch Int(keyCode) {
        case kVK_Space: return " "
        case kVK_Return: return "\r"
        case kVK_Escape: return "\u{1b}"
        case kVK_Tab: return "\t"
        default: break
        }
        if let index = Self.functionKeys.firstIndex(of: Int(keyCode)) {
            return UnicodeScalar(NSF1FunctionKey + index).map(String.init) ?? ""
        }
        // A menu matches the character the key types, so it is the layout's, like the label:
        // the menu item and the Carbon hot key must answer to the same physical key.
        guard let name = keyGlyph(characterFor: character), name.count == 1 else { return "" }
        return name.lowercased()
    }
    private static let functionKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
        kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14,
        kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
    /// Keys that are called the same thing on every layout.
    private static let fixedKeyNames: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Escape: "⎋", kVK_Tab: "⇥",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5",
        kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10",
        kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14",
        kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18",
        kVK_F19: "F19", kVK_F20: "F20"]
    /// What the US layout types on each position: the fallback when the layout cannot say.
    private static let ansiKeyNames: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D",
        kVK_ANSI_E: "E", kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H",
        kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
        kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P",
        kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
        kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z", kVK_ANSI_0: "0", kVK_ANSI_1: "1",
        kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4", kVK_ANSI_5: "5",
        kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9"]
}

@MainActor public protocol CarbonHotKeyRegistering {
    func register(_ chord: HotKeyChord, id: UInt32, handler: @escaping @MainActor () -> Void) -> Bool
    func unregister(id: UInt32)
}

@MainActor public final class CarbonHotKeyRegistrar: CarbonHotKeyRegistering {
    fileprivate nonisolated static let signature: OSType = 0x5950_4D42 // YPMB
    private static var eventHandler: EventHandlerRef?
    private static var handlers: [UInt32: @MainActor () -> Void] = [:]
    private var refs: [UInt32: EventHotKeyRef] = [:]
    public init() {}
    public func register(_ chord: HotKeyChord, id: UInt32, handler: @escaping @MainActor () -> Void) -> Bool {
        guard Self.installHandler() else { return false }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(chord.keyCode), chord.carbonModifiers,
            EventHotKeyID(signature: Self.signature, id: id), GetEventDispatcherTarget(), 0, &ref)
        guard status == noErr, let ref else {
            Self.log.error("Could not register \(chord.displayString, privacy: .public): OSStatus \(status)")
            return false
        }
        refs[id] = ref
        Self.handlers[id] = handler
        return true
    }
    public func unregister(id: UInt32) {
        guard let ref = refs.removeValue(forKey: id) else { return }
        UnregisterEventHotKey(ref)
        Self.handlers[id] = nil
    }
    isolated deinit {
        for id in Array(refs.keys) { unregister(id: id) }
    }
    private static let log = Logger(subsystem: "com.asecretcompany.yourpods.menu", category: "hotkey")
    private static func installHandler() -> Bool {
        if eventHandler != nil { return true }
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), menuBarHotKeyEventHandler,
                                         1, &event, nil, &eventHandler)
        if status != noErr { log.error("Could not install hotkey event handler: OSStatus \(status)") }
        return status == noErr
    }
    static func dispatch(id: UInt32) { handlers[id]?() }
}

@MainActor public final class GlobalHotKey {
    private let registrar: any CarbonHotKeyRegistering
    private var registrationID: UInt32?
    private var nextID: UInt32 = 1
    public private(set) var chord: HotKeyChord?
    public var displayString: String? { chord?.displayString }
    public init(registrar: any CarbonHotKeyRegistering = CarbonHotKeyRegistrar()) {
        self.registrar = registrar
    }
    @discardableResult public func register(_ requested: HotKeyChord,
        action: @escaping @MainActor () -> Void) -> Bool {
        let candidate = HotKeyChord(keyCode: requested.keyCode,
                                    modifiers: requested.significantModifiers)
        guard candidate.rejection == nil else { return false }
        if candidate == chord, registrationID != nil { return true }
        let id = nextID
        nextID &+= 1
        guard registrar.register(candidate, id: id, handler: action) else { return false }
        if let old = registrationID { registrar.unregister(id: old) }
        registrationID = id
        chord = candidate
        return true
    }
    public func unregister() {
        if let registrationID { registrar.unregister(id: registrationID) }
        registrationID = nil
        chord = nil
    }
    isolated deinit { unregister() }
}

private nonisolated func menuBarHotKeyEventHandler(_ callRef: EventHandlerCallRef?,
    _ event: EventRef?, _ context: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
    guard status == noErr else { return status }
    guard hotKeyID.signature == CarbonHotKeyRegistrar.signature else { return OSStatus(eventNotHandledErr) }
    let id = hotKeyID.id
    // A hop, not `assumeIsolated`: the handler runs on the main thread today, but a trap here
    // would take the whole app down if the dispatcher ever delivered the event elsewhere.
    Task { @MainActor in CarbonHotKeyRegistrar.dispatch(id: id) }
    return noErr
}
