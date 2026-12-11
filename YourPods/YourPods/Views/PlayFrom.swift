// YourPods/YourPods/Views/PlayFrom.swift
import Foundation

/// The spoken words of the Play from button. The visible title is the shared-episode preview's own
/// "Play from %@" key, written inline in each sheet so both say the same thing. Whether the button seeks or
/// starts the episode is not decided here: it is `EpisodeDetailSheetHelper.tapStartsEpisode`.
enum PlayFromCopy {
    /// A position said in full, seconds included: "12 minutes 34 seconds". `DurationFormatting.spoken` is for lengths
    /// and drops the seconds once there is a minute, which is right for "45 minutes" and wrong for a place to land.
    static func spokenPosition(_ seconds: Int) -> String {
        let total = max(0, seconds)
        let hoursAndMinutes = total - total % 60
        let rest = total % 60
        if hoursAndMinutes == 0 { return DurationFormatting.spoken(rest) }
        if rest == 0 { return DurationFormatting.spoken(hoursAndMinutes) }
        return DurationFormatting.spoken(hoursAndMinutes) + " " + DurationFormatting.spoken(rest)
    }

    /// "Play from 12 minutes 34 seconds".
    static func accessibilityLabel(seconds: Int) -> String {
        String(localized: "a11y.playFrom", defaultValue: "Play from \(spokenPosition(seconds))",
               comment: "VoiceOver label of the Play from button on the episode page, opened from a timestamp link. The argument is the position said in full, such as '12 minutes 34 seconds'. 'Play' is the verb.")
    }
}

/// Whether a timestamp link's position can be offered as Play from. A position at or past the end of the episode would
/// finish it instead of playing it (completion, sync, archive, Up Next advance), so such a link is treated like a link
/// without `t`, the way the router already treats a negative `t`. An unknown duration (nil, or 0 or less) offers it.
enum PlayFromOffer {
    static func isOffered(seconds: Int, durationSeconds: Int?) -> Bool {
        guard seconds >= 0 else { return false }
        guard let durationSeconds, durationSeconds > 0 else { return true }
        return seconds < durationSeconds
    }
}
