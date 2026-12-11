import Foundation
import os

/// Robust RSS/Atom feed date parser. One normalization pass + an ordered cascade
/// covering RFC822/2822, RFC3339/ISO8601, asctime, zoneless, and date-only forms.
/// Mirrors the multi-format strategy of ChapterService. Every formatter and pattern
/// is built once and only read afterwards: parses run concurrently (one per feed), so
/// nothing shared is ever mutated after initialization.
enum FeedDateParser {
    private static let logger = Logger(subsystem: "com.yourpods", category: "sync")

    private static let namedZones: [String: String] = [
        "GMT": "+0000", "UT": "+0000", "UTC": "+0000", "Z": "+0000",
        "EST": "-0500", "EDT": "-0400", "CST": "-0600", "CDT": "-0500",
        "MST": "-0700", "MDT": "-0600", "PST": "-0800", "PDT": "-0700",
        "CET": "+0100", "CEST": "+0200",
    ]

    /// RFC 3339 with and without fractional seconds. Value types and `Sendable`: safe to share across concurrent parses.
    private static let isoFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoPlain = Date.ISO8601FormatStyle()

    /// The DateFormatter cascade, in order (POSIX locale, GMT default for zoneless): one formatter per format,
    /// each configured once.
    private static let cascade: [DateFormatter] = [
        "EEE, d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm Z",
        "d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm Z",
        "EEE, d MMMM yyyy HH:mm:ss Z", "d MMM yy HH:mm:ss Z",
        "EEE, d MMM yyyy, HH:mm:ss Z", "EEE MMM d HH:mm:ss yyyy", // asctime
        "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm",
        "yyyy-MM-dd", // date-only — the qurangarden fix
    ].map { format in
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = format
        return f
    }

    private static let septPattern = try? NSRegularExpression(pattern: #"\bSept\b"#)
    private static let whitespacePattern = try? NSRegularExpression(pattern: #"\s+"#)
    private static let trailingZoneCommentPattern = try? NSRegularExpression(pattern: #"\s*\([^)]*\)\s*$"#)
    private static let offsetColonPattern = try? NSRegularExpression(pattern: #"([+-]\d\d):(\d\d)$"#)
    private static let fractionPattern = try? NSRegularExpression(pattern: #"\.\d+"#)

    static func parse(_ raw: String) -> Date? {
        let s = normalize(raw)
        guard !s.isEmpty else { return nil }

        // 1. ISO8601 fast path (Atom + extended RSS).
        if let d = try? isoFractional.parse(s) { return d }
        if let d = try? isoPlain.parse(s) { return d }

        // 2-4. DateFormatter cascade.
        for f in cascade {
            if let d = f.date(from: s) { return d }
        }

        // 5. Weekday-strip recursion (handles 4-letter weekdays / odd prefixes).
        if let comma = s.firstIndex(of: ","),
           s[..<comma].allSatisfy({ $0.isLetter }) {
            let tail = String(s[s.index(after: comma)...]).trimmingCharacters(in: .whitespaces)
            if tail != s { return parse(tail) }
        }

        logger.debug("FeedDateParser: unparsed date '\(raw, privacy: .public)'")
        return nil
    }

    private static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return s }
        s = s.replacingOccurrences(of: "/", with: "-")
        s = replacing(septPattern, in: s, with: "Sep")
        s = replacing(whitespacePattern, in: s, with: " ")
        s = replacing(trailingZoneCommentPattern, in: s, with: "") // trailing (zone)
        // Substitute a trailing named zone with a numeric offset.
        for (name, offset) in namedZones {
            if s.hasSuffix(" \(name)") {
                s = String(s.dropLast(name.count)) + offset
                break
            }
        }
        // Strip the colon from a trailing numeric offset (+02:00 -> +0200).
        s = replacing(offsetColonPattern, in: s, with: "$1$2")
        // Normalize a trailing fractional-second run to 3 digits.
        if let match = fractionPattern?.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
           let r = Range(match.range, in: s) {
            let digits = s[s.index(after: r.lowerBound)..<r.upperBound]
            let three = String((digits + "000").prefix(3))
            s.replaceSubrange(r, with: "." + three)
        }
        return s
    }

    /// Every match of a prebuilt pattern replaced by `template` (`$1`-style references). A pattern that failed to
    /// compile leaves the string unchanged.
    private static func replacing(_ pattern: NSRegularExpression?, in s: String, with template: String) -> String {
        guard let pattern else { return s }
        return pattern.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }
}
