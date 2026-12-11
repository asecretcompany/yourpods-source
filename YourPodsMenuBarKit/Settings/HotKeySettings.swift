import AppKit

/// Pure representation of the app-owned local shortcut preference.
nonisolated public enum HotKeySettings {
    public static func encode(_ chord: HotKeyChord) -> String {
        "\(chord.keyCode):\(chord.significantModifiers.rawValue)"
    }
    public static func decode(_ stored: String?) -> HotKeyChord? {
        guard let stored else { return nil }
        let parts = stored.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let key = UInt16(parts[0]), let flags = UInt(parts[1]),
              flags & ~NSEvent.ModifierFlags([.control, .option, .shift, .command]).rawValue == 0 else { return nil }
        let chord = HotKeyChord(keyCode: key, modifiers: NSEvent.ModifierFlags(rawValue: flags))
        return chord.rejection == nil ? chord : nil
    }
}
