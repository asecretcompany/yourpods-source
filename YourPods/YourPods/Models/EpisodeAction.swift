import Foundation
import os

/// Represents a gPodder episode action for sync.
struct EpisodeAction: Codable, Identifiable, Sendable {
    private static let logger = Logger(subsystem: "com.yourpods", category: "episodeActionSync")

    var id: String { "\(podcast)|\(episode)|\(timestamp)" }
    
    let podcast: String
    let episode: String
    let guid: String?
    let action: String  // "play", "new", "download", "delete"
    let timestamp: Int   // Unix epoch seconds
    let position: Int?
    let started: Int?
    let total: Int?
    let device: String?
    
    /// `true` when this action is gPodder's explicit "back to unplayed" marker.
    ///
    /// Matched case-insensitively on purpose: Nextcloud's gpoddersync returns the
    /// verb uppercased (`"NEW"`), gpodder.net lowercased, and this app pushes
    /// lowercase. The verb is the whole payload of the action — a "new" row carries
    /// `position: 0` here and no `position` at all from Nextcloud, so nothing else
    /// about it distinguishes it from a row that means nothing.
    var isMarkUnplayed: Bool { action.lowercased() == "new" }

    /// `true` for the two verbs that say something about listening: `play` and `new`.
    ///
    /// `download` and `delete` rows (AntennaPod uploads one when it fetches or auto-deletes a
    /// file) carry no position, so played state and Up Next evidence come only from these two.
    var isPlayStateAction: Bool {
        let verb = action.lowercased()
        return verb == "play" || verb == "new"
    }

    /// Encode for upload to gPodder server.
    func toUploadJSON() -> [String: Any] {
        var dict: [String: Any] = [
            "podcast": podcast,
            "episode": episode,
            "action": action,
            // Same output as a default `ISO8601DateFormatter`, without rebuilding one
            // per action — uploads batch.
            "timestamp": Self.isoWithTZ.string(
                from: Date(timeIntervalSince1970: TimeInterval(timestamp))
            ),
        ]
        if let guid { dict["guid"] = guid }
        if let position { dict["position"] = position }
        if let started { dict["started"] = started }
        if let total { dict["total"] = total }
        if let device { dict["device"] = device }
        return dict
    }
    
    // MARK: - Timestamp Parsing

    // The three formatters are `internal` rather than `private` so
    // `EpisodeActionTests` can assert their contract directly. That contract —
    // each formatter accepts *only* its own shape — is what makes the chain safe,
    // so it needs pinning on the formatters themselves, not just end-to-end.

    /// `.withInternetDateTime` requires a timezone designator, so a plain
    /// `ISO8601DateFormatter` rejects every timezone-less server timestamp.
    /// Also rejects fractional seconds — hence the separate fractional variant.
    // Concurrency-safety: configured once in the initializer closure and never mutated;
    // assumes a configured ISO8601DateFormatter is safe to share (the SDK documents that for DateFormatter only).
    nonisolated(unsafe) static let isoWithTZ: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    // Concurrency-safety: configured once in the initializer closure and never mutated;
    // assumes a configured ISO8601DateFormatter is safe to share (the SDK documents that for DateFormatter only).
    nonisolated(unsafe) static let isoWithTZFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Real backends omit the timezone entirely — Nextcloud gpoddersync emits PHP
    /// `format("Y-m-d\TH:i:s")` and the gpodder.net docs use `2009-12-12T09:00:00`.
    /// Both are UTC by convention.
    ///
    /// Tried last, but ordering is *not* what stops an offset-bearing string being
    /// read as UTC: `DateFormatter` is strict here and returns nil rather than
    /// prefix-matching, so this formatter declines `…+01:00` wherever it sits in the
    /// chain. Verified on the Foundation we test against (iOS 26 simulator, macOS 26)
    /// and pinned by `test_timestampFormatters_eachAcceptsOnlyItsOwnShape`.
    /// Not re-verified on iOS 17/18 Foundation, so last position is kept as
    /// defence in depth rather than removed.
    static let isoNoTZ: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    /// Parse a gPodder wire timestamp to Unix epoch seconds.
    ///
    /// Returns `0` — never wall-clock now — when nothing parses. A garbled row must
    /// sort OLDEST so it can never win the staleness comparison in
    /// `EpisodeActionSyncService` (where a "now" stamp would let stale full-history
    /// rows overwrite newer local state) nor drag the since-cursor forward.
    /// Sub-second precision is truncated, not rounded, by `Int(timeIntervalSince1970)`.
    static func parseTimestamp(_ raw: Any?) -> Int {
        if let ts = raw as? Int { return ts }
        guard let str = raw as? String else {
            logger.debug("Episode action timestamp missing or non-string — sorting oldest")
            return 0
        }
        if let date = isoWithTZFractional.date(from: str) ?? isoWithTZ.date(from: str) ?? isoNoTZ.date(from: str) {
            return Int(date.timeIntervalSince1970)
        }
        logger.warning("Unparseable episode action timestamp '\(str, privacy: .public)' — sorting oldest")
        return 0
    }

    /// Parse from gPodder server JSON.
    static func from(json: [String: Any]) -> EpisodeAction? {
        guard let podcast = json["podcast"] as? String,
              let episode = json["episode"] as? String,
              let action = json["action"] as? String
        else { return nil }

        let timestamp = parseTimestamp(json["timestamp"])

        return EpisodeAction(
            podcast: podcast,
            episode: episode,
            guid: json["guid"] as? String,
            action: action,
            timestamp: timestamp,
            position: json["position"] as? Int,
            started: json["started"] as? Int,
            total: json["total"] as? Int,
            device: json["device"] as? String
        )
    }
    
    /// Copy this action but preserve the device field from an existing action
    /// when this action's device is nil. Used by the echo guard to prevent
    /// losing the local device stamp when the server echoes back our action
    /// without a device field.
    func preservingDevice(from existing: EpisodeAction) -> EpisodeAction {
        EpisodeAction(
            podcast: podcast,
            episode: episode,
            guid: guid,
            action: action,
            timestamp: timestamp,
            position: position,
            started: started,
            total: total,
            device: device ?? existing.device
        )
    }
}
