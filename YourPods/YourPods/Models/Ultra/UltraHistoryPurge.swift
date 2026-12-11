import Foundation

/// The `200` answer of `DELETE /account/ultra/history`. `purged` is always true on a `200`; `purgedAt` is
/// the purge's time, the same instant `POST /auth/session` then sends as `ultraPurgedAt`. `removed` is informational, may be
/// absent and may carry keys this build does not know, so it is not read at all.
struct UltraHistoryPurgeAnswer: Equatable, Sendable {
    let purged: Bool
    let purgedAt: Date
}

extension UltraHistoryPurgeAnswer: Decodable {
    private enum CodingKeys: String, CodingKey { case purged, purgedAt }

    /// Throws unless `purged` is true and `purgedAt` is a readable time: a `200` without them is not a purge this device can act on.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Bool.self, forKey: .purged) else {
            throw DecodingError.dataCorruptedError(forKey: .purged, in: c, debugDescription: "purged is not true")
        }
        guard let at = UltraPurgeClock.parse(try c.decode(String.self, forKey: .purgedAt)) else {
            throw DecodingError.dataCorruptedError(forKey: .purgedAt, in: c, debugDescription: "purgedAt is not an RFC 3339 time")
        }
        purged = true
        purgedAt = at
    }
}

/// The purge time's rules ("What a client does"). Times are compared as times, never as strings.
enum UltraPurgeClock {
    /// An RFC 3339 time, with or without fractional seconds; nil for anything else. The server trims trailing zeros and sends 0 to 6
    /// fractional digits; `ISO8601DateFormatter` keeps only three, so the fraction is read here and added to the whole second.
    static func parse(_ raw: String?) -> Date? {
        guard let raw, let dot = raw.firstIndex(of: "."), raw[..<dot].contains("T") else { return UltraTime.parse(raw) }
        let fractionStart = raw.index(after: dot)
        let fractionEnd = raw[fractionStart...].firstIndex { !($0.isASCII && $0.isNumber) } ?? raw.endIndex
        let digits = raw[fractionStart..<fractionEnd]
        guard !digits.isEmpty, let fraction = Double("0.\(digits)"),
              let whole = UltraTime.parse(String(raw[..<dot] + raw[fractionEnd...])) else { return nil }
        return whole.addingTimeInterval(fraction)
    }

    /// Whether a purge time this device hears of is one to act on: any time while none is stored, else only a later one. Compared in
    /// whole milliseconds, so the same instant read from `purgedAt` and from `ultraPurgedAt` is the same time.
    static func shouldAct(on incoming: Date, stored: Date?) -> Bool {
        guard let stored else { return true }
        return milliseconds(incoming) > milliseconds(stored)
    }

    private static func milliseconds(_ date: Date) -> Double { (date.timeIntervalSince1970 * 1000).rounded() }

    /// Whether an unsent write stamped `stamp` is one the server drops after a purge at `purgedAt`: the server reads the stamp in
    /// whole seconds (it truncates; a done mark goes out in whole seconds), and drops it when that is at or before
    /// the purge.
    static func isAtOrBefore(_ stamp: Date, purgedAt: Date) -> Bool {
        Date(timeIntervalSince1970: stamp.timeIntervalSince1970.rounded(.down)) <= purgedAt
    }
}
