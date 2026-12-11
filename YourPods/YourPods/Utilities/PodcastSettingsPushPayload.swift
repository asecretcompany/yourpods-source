import Foundation

/// What a per-podcast settings PATCH has to carry: what THIS device changed since the server last accepted a push, and
/// nothing else.
///
/// The server merges each podcast's payload additively, per key — `payload || EXCLUDED.payload` — with one `updated_at`
/// per row and no per-key timestamps ("Server merge model"). A key in the PATCH overwrites whatever
/// is there, including a value the web player wrote after this device last pulled, so client rule 1 is: PATCH only the
/// keys this device changed (sparse). A push that re-sent every key it held, before pulling, reverted every web edit
/// made since the last sync.
///
/// - A key goes out when its VALUE differs from the one in the confirmed-push record (`lastPushed`): not merely when
///   the key is new, and not when it is unchanged. The record holds what the server accepted from this device, plus
///   what a pull showed this device and the server agreeing on (`PodcastManager.applyPerPodcastOverridesFromServer`),
///   so an adopted value is not echoed back either.
/// - Clearing has to be said out loud. Absence means "leave it alone", and on this endpoint an explicit `null`
///   **deletes** the key (`- $5::text[]`), so a key that was pushed before and is not set now goes out as `.null`. (The
///   global `PATCH /settings/profile` stores a null as a value instead; the two endpoints do not agree.)
/// - A key this build only carries — another platform's, in `serverExtras` — is never sent and never nulled
///   (`ownPayload`). The settings sheet never showed it, so the user changed nothing about it.
enum PodcastSettingsPushPayload {

    /// What this device itself holds for one podcast, as wire keys: the properties this build models, and never
    /// `serverExtras`. `PodcastSettings.toServerPayload()` merges the extras in so a full round trip keeps them; a push
    /// must not, or it re-sends another platform's value.
    static func ownPayload(of settings: PodcastSettings) -> [String: AnyCodableValue] {
        var own = settings
        own.serverExtras = [:]
        return own.toServerPayload()
    }

    /// The settings with the properties behind these wire keys unset, and nothing else touched: the local-only fields, and
    /// `serverExtras`, stay. A pull uses it to let the server's value in for a key this device has not changed: the merge
    /// keeps whatever is set locally, so the stale local value has to be cleared first.
    static func clearing(_ keys: Set<String>, in settings: PodcastSettings) -> PodcastSettings {
        var cleared = settings
        for key in keys {
            switch key {
            case "skipIntroSec": cleared.skipIntroSeconds = nil
            case "skipOutroSec": cleared.skipOutroSeconds = nil
            case "autopilot": cleared.autoQueueMode = nil
            case "playbackSpeed": cleared.playbackSpeed = nil
            case "autoDownload": cleared.autoDownloadNewEpisodes = nil
            case "downloadCleanup": cleared.downloadCleanupPolicy = nil
            case "autoDownloadEpisodeLimit": cleared.autoDownloadEpisodeLimit = nil
            case "archiveOnComplete": cleared.archiveOnComplete = nil
            case "privacyMode": cleared.privacyMode = nil
            case "notifications": cleared.notificationsEnabled = nil
            case "autoHideUnplayedDays": cleared.autoHideUnplayedDays = nil
            case "episodeSort": cleared.episodeSortOrder = nil
            case "trimSilence": cleared.trimSilence = nil
            case "volumeBoost": cleared.volumeBoost = nil
            case "voiceBoost": cleared.voiceBoost = nil
            case "normalizeLoudness": cleared.normalizeLoudness = nil
            case "ultraTranscriptSource": cleared.ultraTranscriptSource = nil
            case "ultraChaptersSource": cleared.ultraChaptersSource = nil
            case "skipForwardSec": cleared.skipForwardSeconds = nil
            case "skipBackwardSec": cleared.skipBackwardSeconds = nil
            default: break      // not a key this build models: never touched
            }
        }
        return cleared
    }

    /// Value equality for settings, with numbers compared as numbers: the server JSON-normalises whole numbers, and the
    /// confirmed-push record round-trips through JSON, so `2` and `2.0` are one value (the sync contract client rule 2)
    /// and must never read as a change. `nil` (absent) equals only `nil`.
    static func valuesEqual(_ a: AnyCodableValue?, _ b: AnyCodableValue?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case (.some(let lhs), .some(let rhs)):
            switch (lhs, rhs) {
            case (.int(let i), .double(let d)), (.double(let d), .int(let i)): return Double(i) == d
            default: return lhs == rhs
            }
        default: return false
        }
    }

    /// The payload to send for one podcast.
    ///
    /// - Parameters:
    ///   - current: what this device holds now (`ownPayload(of:)`).
    ///   - lastPushed: the confirmed-push record for this podcast: key to the value the server last accepted from this
    ///     device or showed it agreeing on. A key mapped to `.null` was pushed by an older build that recorded names
    ///     only: its value is unknown, so it never equals what the device holds. Empty for a podcast this device has
    ///     never pushed, which is what keeps a fresh install from announcing clears it never made.
    ///   - clearable: the keys this build models. A key outside it is never nulled.
    /// - Returns: the keys whose value changed, plus `.null` for each clearable key that was pushed before and is not
    ///   set now. Empty when there is nothing to say, which is the caller's signal to leave the podcast out of the
    ///   batch entirely — the server rejects an item with no payload.
    static func forPush(
        current: [String: AnyCodableValue],
        lastPushed: [String: AnyCodableValue],
        clearable: Set<String>
    ) -> [String: AnyCodableValue] {
        var payload: [String: AnyCodableValue] = [:]
        for (key, value) in current where !valuesEqual(lastPushed[key], value) {
            payload[key] = value
        }
        for key in lastPushed.keys where current[key] == nil && clearable.contains(key) {
            payload[key] = .null
        }
        return payload
    }
}
