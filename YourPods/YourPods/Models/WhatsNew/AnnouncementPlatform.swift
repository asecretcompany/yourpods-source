import Foundation

/// A platform as What's New and News name it (`ios`, `mac`, `watch`, `web`; CarPlay features are
/// `ios`). A file may name a platform this build does not know: it is kept as a string, never decoded into this type, so it is
/// simply not this device's platform.
enum AnnouncementPlatform: String, CaseIterable, Sendable {
    case ios, mac, watch, web

    /// This device: `ios` on iPhone and iPad, `mac` on the native Mac app and for the iOS app running on a Mac
    /// (`ProcessInfo.isiOSAppOnMac`), the same split `HTTPUserAgent.platformDescriptor` makes. The display rules take the platform
    /// as an argument; only the caller reads this.
    static var current: AnnouncementPlatform {
        #if os(macOS)
        return .mac
        #elseif os(watchOS)
        return .watch
        #else
        return ProcessInfo.processInfo.isiOSAppOnMac ? .mac : .ios
        #endif
    }
}

/// Decodes one element of an array on its own, so a malformed element becomes nil instead of failing the whole array: one bad
/// release, highlight or news item never discards the rest of a file.
struct LenientElement<Wrapped: Decodable>: Decodable {
    let value: Wrapped?

    init(from decoder: any Decoder) throws {
        value = try? Wrapped(from: decoder)
    }
}

/// A coding key for any name, so a decoder can list every key an object holds (`target` hides an item with a key it does not know).
struct AnnouncementAnyKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil

    init(_ name: String) { stringValue = name }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

/// The contract's timestamps (UTC, `Z`, whole seconds: `2026-12-05T00:00:00Z`).
enum AnnouncementTimestamp {
    /// Exactly `YYYY-MM-DDTHH:MM:SSZ` naming a real instant, or nil. Used where an unreadable value hides an item (`expires`), so it
    /// fails closed the way the web player's reader does: no offset, no fractional seconds, no lowercase `t` or `z`, no surrounding
    /// whitespace, and no date the formatter would roll over (`2099-02-31` is not 3 March), checked by formatting the parsed instant
    /// back to the same text.
    static func parseStrict(_ text: String) -> Date? {
        guard text.wholeMatch(of: /\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z/) != nil else { return nil }
        let formatter = ISO8601DateFormatter()          // default options: .withInternetDateTime, UTC
        guard let date = formatter.date(from: text), formatter.string(from: date) == text else { return nil }
        return date
    }

    /// Any internet date-time, with or without fractional seconds or an offset, or nil. Used only for dates that are shown
    /// (`date_published`, `date_modified`), which never hide or order an item, so a value off the contract's form is still read.
    static func parseLenient(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }
}
