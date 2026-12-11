import CryptoKit
import Foundation

/// The clock the translations route compares on.
enum TranslationClock {
    // Computed rather than stored: the format styles are not Sendable on every toolchain.
    private static var withFraction: Date.ISO8601FormatStyle {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt)
    }

    private static var withoutFraction: Date.ISO8601FormatStyle {
        Date.ISO8601FormatStyle(includingFractionalSeconds: false, timeZone: .gmt)
    }

    /// An RFC 3339 UTC stamp with milliseconds: `2026-10-16T18:02:11.500Z`.
    static func stamp(_ date: Date) -> String {
        withFraction.format(date)
    }

    /// Reads a stamp as the server emits it (0 to 6 fraction digits, `Z` or `+00:00`) or as this app writes
    /// it. A fraction longer than 3 digits is truncated, never rounded; a shorter one is padded to 3, so the
    /// parse never depends on how tolerant the style is.
    static func date(_ stamp: String?) -> Date? {
        guard let stamp else { return nil }
        let text = normalized(stamp)
        if let parsed = try? withFraction.parse(text) { return parsed }
        return try? withoutFraction.parse(text)
    }

    /// A pulled copy applies unless the local one is strictly newer. A stamp that is
    /// absent or unreadable on either side never blocks.
    static func pulledApplies(_ pulled: String?, over local: String?) -> Bool {
        guard let pulledDate = date(pulled), let localDate = date(local) else { return true }
        return !(localDate > pulledDate)
    }

    private static func normalized(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix("+00:00") { text = String(text.dropLast(6)) + "Z" }
        guard let dot = text.firstIndex(of: ".") else { return text }
        let fractionStart = text.index(after: dot)
        let fractionEnd = text[fractionStart...].firstIndex { !($0.isASCII && $0.isNumber) } ?? text.endIndex
        let digits = String(text[fractionStart..<fractionEnd])
        let fixed = digits.count > 3
            ? String(digits.prefix(3))
            : digits.padding(toLength: 3, withPad: "0", startingAt: 0)
        return String(text[..<fractionStart]) + fixed + String(text[fractionEnd...])
    }
}

/// The source hashes a translation record carries, so an edit of the source text shows as stale.
enum TranslationHashes {
    /// Lowercase hex of the SHA-256 of the string's UTF-8 bytes.
    static func sha256Hex(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// `start<TAB>title` per chapter, joined by newlines; whole seconds carry no fraction.
    static func chaptersString(_ chapters: [(startSec: Double, title: String)]) -> String {
        chapters.map { "\(number($0.startSec))\t\($0.title)" }.joined(separator: "\n")
    }

    /// An integral value prints without a fraction (`120`, not `120.0`).
    static func number(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 { return String(Int(value)) }
        return String(value)
    }

    /// Hashes the title always, the description when there is one, the chapters when there are any.
    static func current(title: String, description: String?, chapters: [(startSec: Double, title: String)], ultraGeneration: Int?) -> TranslationSourceHashes {
        TranslationSourceHashes(
            title: sha256Hex(title),
            description: description.map(sha256Hex),
            chapters: chapters.isEmpty ? nil : sha256Hex(chaptersString(chapters)),
            ultraGeneration: ultraGeneration)
    }
}
