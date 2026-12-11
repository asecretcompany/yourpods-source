import Foundation

/// Controls how new episodes are auto-added to the queue (AutoPilot).
enum AutoQueueMode: String, Codable, CaseIterable {
    /// Don't auto-add new episodes to Up Next.
    case off
    /// Add new episodes to the bottom of Up Next.
    case normal
    /// Add new episodes to the top of Up Next (play next).
    case priority
    
    /// Human-readable label for the UI.
    var displayName: String {
        switch self {
        case .off:      return String(localized: "autopilot.mode.off", defaultValue: "Off", comment: "AutoPilot picker option (Settings → New Podcast Defaults and a podcast's settings sheet): new episodes are not added to Up Next automatically. The STATE of the setting, not the preposition. 'AutoPilot' is a feature name and is never translated.")
        case .normal:   return String(localized: "autopilot.mode.addToQueue", defaultValue: "Add to Queue", comment: "AutoPilot picker option: new episodes of this podcast are appended to the end of the Up Next queue automatically. Name of a mode, shown next to 'Off' and 'Play Next'. Queue = the ordered list of episodes waiting to play.")
        case .priority: return String(localized: "autopilot.mode.playNext", defaultValue: "Play Next", comment: "AutoPilot picker option: new episodes of this podcast go to the top of the Up Next queue automatically, so they play after the current one. Name of a mode, shown next to 'Off' and 'Add to Queue'. It does not start playback.")
        }
    }
    
    /// Short description explaining the behavior.
    var subtitle: String {
        switch self {
        case .off:      return String(localized: "autopilot.mode.off.subtitle", defaultValue: "Don't auto-add new episodes", comment: "Explanation under the AutoPilot picker when 'Off' is selected.")
        case .normal:   return String(localized: "autopilot.mode.addToQueue.subtitle", defaultValue: "New episodes are added to the bottom of Up Next", comment: "Explanation under the AutoPilot picker when 'Add to Queue' is selected. 'Up Next' is the queue screen's name: use the same translation as that screen's title.")
        case .priority: return String(localized: "autopilot.mode.playNext.subtitle", defaultValue: "New episodes are added to the top of Up Next", comment: "Explanation under the AutoPilot picker when 'Play Next' is selected. 'Up Next' is the queue screen's name: use the same translation as that screen's title.")
        }
    }
    
    /// Server API value (differs from rawValue).
    var serverValue: String {
        switch self {
        case .off:      return "off"
        case .normal:   return "addToQueue"
        case .priority: return "playNext"
        }
    }
    
    /// Create from server API value.
    static func fromServerValue(_ value: String) -> AutoQueueMode? {
        switch value {
        case "off":         return .off
        case "addToQueue":  return .normal
        case "playNext":    return .priority
        default:            return nil
        }
    }
}

/// Controls when downloaded episode files are automatically cleaned up.
enum DownloadCleanupPolicy: String, Codable, CaseIterable {
    /// Delete the download immediately when the episode finishes playing.
    case oncePlayed
    /// Delete the download 7 days after the episode finishes playing.
    case afterOneWeek
    /// Delete the download 30 days after the episode finishes playing.
    case afterOneMonth
    /// Never automatically delete downloads.
    case never
    
    var displayName: String {
        switch self {
        case .oncePlayed: String(localized: "downloadCleanup.oncePlayed", defaultValue: "Once Played", comment: "Download Cleanup picker option: a downloaded episode's file is deleted after the episode has been played to the end. Short picker row.")
        case .afterOneWeek: String(localized: "downloadCleanup.afterOneWeek", defaultValue: "After 1 Week", comment: "Download Cleanup picker option: downloaded files are deleted one week after download. Short picker row.")
        case .afterOneMonth: String(localized: "downloadCleanup.afterOneMonth", defaultValue: "After 1 Month", comment: "Download Cleanup picker option: downloaded files are deleted one month after download. Short picker row.")
        case .never: String(localized: "downloadCleanup.never", defaultValue: "Never", comment: "Download Cleanup picker option: downloaded files are never deleted automatically. Short picker row.")
        }
    }
    
    /// Server API value.
    var serverValue: String {
        switch self {
        case .oncePlayed:   return "oncePlayed"
        case .afterOneWeek: return "1week"
        case .afterOneMonth: return "1month"
        case .never:        return "never"
        }
    }
    
    /// Create from server API value.
    static func fromServerValue(_ value: String) -> DownloadCleanupPolicy? {
        switch value {
        case "oncePlayed":  return .oncePlayed
        case "1week":       return .afterOneWeek
        case "1month":      return .afterOneMonth
        case "never":       return .never
        default:            return nil
        }
    }
}

/// Listening Profile — per-podcast settings that override global defaults.
/// Any nil field means "use the global default from SettingsManager".
struct PodcastSettings: Codable, Hashable {
    var autoQueueMode: AutoQueueMode? = nil
    var skipIntroSeconds: Int? = nil
    var skipOutroSeconds: Int? = nil
    var archiveOnComplete: Bool? = nil
    var playbackSpeed: Double? = nil
    var autoDownloadNewEpisodes: Bool? = nil
    var downloadCleanupPolicy: DownloadCleanupPolicy? = nil
    var autoDownloadEpisodeLimit: Int? = nil
    var markedPlayedBefore: Date? = nil
    /// P3 — Privacy Preserving Playback override. nil = use global default.
    var privacyMode: Bool? = nil
    /// Per-podcast notification override. nil/false = don't notify, true = notify.
    /// Opt-in model: users must explicitly enable per podcast.
    var notificationsEnabled: Bool? = nil
    /// Per-podcast auto-hide override. nil = use global, 0 = disabled, N = custom days.
    var autoHideUnplayedDays: Int? = nil
    /// How this podcast's episode list is ordered. nil = never chosen, which
    /// resolves to `EpisodeSortOrder.default` — see `resolvedEpisodeSortOrder`.
    var episodeSortOrder: EpisodeSortOrder? = nil
    /// Shorten long silences during playback. nil = use the global setting.
    /// Boolean on the wire, confirmed against production 2026-08-23.
    var trimSilence: Bool? = nil
    /// Even out quiet and loud speech. nil = use the global setting.
    /// Boolean on the wire — a continuous gain would be a NEW key
    /// (`volumeBoostDb`), never a retype of this one.
    var volumeBoost: Bool? = nil
    /// Make speech clearer (rumble cut, presence lift, light compression).
    /// nil = use the global setting. Bool on the wire, tri-state
    /// here exactly like `volumeBoost`.
    var voiceBoost: Bool? = nil
    /// Keep loudness steady within and between episodes. nil = use the global
    /// setting. Bool on the wire, tri-state like `voiceBoost`.
    var normalizeLoudness: Bool? = nil

    /// YourPods Ultra (26.10.1): which transcript opens first for this podcast when an
    /// episode has both Ultra's and the publisher's. nil = use the global setting
    /// (`SettingsManager.ultraTranscriptSourceRaw`). A string on the wire: `"ultra"` or `"publisher"`; any
    /// other string is kept raw and re-emitted unchanged (a later build may add a value), and only the
    /// user's pick replaces it.
    var ultraTranscriptSource: String? = nil
    /// As `ultraTranscriptSource`, for chapters.
    var ultraChaptersSource: String? = nil

    /// How far skip forward moves for this podcast, in seconds. nil = use the
    /// global (`SettingsManager.skipForwardSeconds`). `skipForwardSec` on the wire, an integer in `validSkipDistance`.
    var skipForwardSeconds: Int? = nil
    /// As `skipForwardSeconds`, for skip back (`skipBackwardSec`).
    var skipBackwardSeconds: Int? = nil

    /// The distances a skip may have. Anything else on the wire reads as unset.
    static let validSkipDistance = 1...300

    /// The skip-distance reader. A reader takes the number's value, so a whole-valued double (`60.0`) is 60; a fraction is not a
    /// whole number of seconds and is never rounded (the global's `asInt` rounds, which this key must not). Out of range, a
    /// string, a bool or `null` is absent: nil, never a property and never banked in `serverExtras`, so it is not echoed.
    static func skipDistance(from value: AnyCodableValue?) -> Int? {
        let seconds: Int?
        switch value {
        case .int(let v): seconds = v
        case .double(let v): seconds = Int(exactly: v)
        default: seconds = nil
        }
        guard let seconds, validSkipDistance.contains(seconds) else { return nil }
        return seconds
    }

    /// The order to actually sort by, with the "never chosen" case resolved.
    var resolvedEpisodeSortOrder: EpisodeSortOrder { episodeSortOrder ?? .default }

    /// Whether Archive on Complete applies to this show: its own override, else the global default.
    /// With no global default to ask (no `SettingsManager` in reach) the answer is off. The one
    /// definition behind both the show's switch and the hide itself, so the switch shows what applies.
    func resolvedArchiveOnComplete(globalDefault: Bool?) -> Bool {
        archiveOnComplete ?? globalDefault ?? false
    }
    
    /// Whether any setting is overridden from defaults.
    var hasOverrides: Bool {
        autoQueueMode != nil ||
        skipIntroSeconds != nil ||
        skipOutroSeconds != nil ||
        archiveOnComplete != nil ||
        playbackSpeed != nil ||
        autoDownloadNewEpisodes != nil ||
        downloadCleanupPolicy != nil ||
        autoDownloadEpisodeLimit != nil ||
        markedPlayedBefore != nil ||
        privacyMode != nil ||
        notificationsEnabled != nil ||
        autoHideUnplayedDays != nil ||
        episodeSortOrder != nil ||
        trimSilence != nil ||
        volumeBoost != nil ||
        voiceBoost != nil ||
        normalizeLoudness != nil ||
        ultraTranscriptSource != nil ||
        ultraChaptersSource != nil ||
        skipForwardSeconds != nil ||
        skipBackwardSeconds != nil
    }
    
    static let useDefaults = PodcastSettings()
    
    // MARK: - Migration from removeDownloadAfterPlay Bool
    
    enum CodingKeys: String, CodingKey {
        case autoQueueMode, skipIntroSeconds, skipOutroSeconds, archiveOnComplete
        case playbackSpeed, autoDownloadNewEpisodes, downloadCleanupPolicy
        case autoDownloadEpisodeLimit, markedPlayedBefore
        case privacyMode, notificationsEnabled, autoHideUnplayedDays
        case episodeSortOrder
        case trimSilence, volumeBoost
        case voiceBoost, normalizeLoudness
        case ultraTranscriptSource, ultraChaptersSource
        case skipForwardSeconds, skipBackwardSeconds
        case serverExtras
        case removeDownloadAfterPlay // legacy key for migration
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        autoQueueMode = try container.decodeIfPresent(AutoQueueMode.self, forKey: .autoQueueMode)
        skipIntroSeconds = try container.decodeIfPresent(Int.self, forKey: .skipIntroSeconds)
        skipOutroSeconds = try container.decodeIfPresent(Int.self, forKey: .skipOutroSeconds)
        archiveOnComplete = try container.decodeIfPresent(Bool.self, forKey: .archiveOnComplete)
        playbackSpeed = try container.decodeIfPresent(Double.self, forKey: .playbackSpeed)
        autoDownloadNewEpisodes = try container.decodeIfPresent(Bool.self, forKey: .autoDownloadNewEpisodes)
        autoDownloadEpisodeLimit = try container.decodeIfPresent(Int.self, forKey: .autoDownloadEpisodeLimit)
        markedPlayedBefore = try container.decodeIfPresent(Date.self, forKey: .markedPlayedBefore)
        privacyMode = try container.decodeIfPresent(Bool.self, forKey: .privacyMode)
        notificationsEnabled = try container.decodeIfPresent(Bool.self, forKey: .notificationsEnabled)
        autoHideUnplayedDays = try container.decodeIfPresent(Int.self, forKey: .autoHideUnplayedDays)
        episodeSortOrder = try container.decodeIfPresent(EpisodeSortOrder.self, forKey: .episodeSortOrder)
        trimSilence = try container.decodeIfPresent(Bool.self, forKey: .trimSilence)
        volumeBoost = try container.decodeIfPresent(Bool.self, forKey: .volumeBoost)
        voiceBoost = try container.decodeIfPresent(Bool.self, forKey: .voiceBoost)
        normalizeLoudness = try container.decodeIfPresent(Bool.self, forKey: .normalizeLoudness)
        ultraTranscriptSource = try container.decodeIfPresent(String.self, forKey: .ultraTranscriptSource)
        ultraChaptersSource = try container.decodeIfPresent(String.self, forKey: .ultraChaptersSource)
        skipForwardSeconds = try container.decodeIfPresent(Int.self, forKey: .skipForwardSeconds)
        skipBackwardSeconds = try container.decodeIfPresent(Int.self, forKey: .skipBackwardSeconds)
        serverExtras = (try container.decodeIfPresent([String: AnyCodableValue].self, forKey: .serverExtras)) ?? [:]
        // An older build's copy of a key this build models is an echo, not a choice.
        for key in Self.passthroughEchoKeys { serverExtras.removeValue(forKey: key) }
        
        // Try new key first, fall back to legacy Bool
        if let policy = try container.decodeIfPresent(DownloadCleanupPolicy.self, forKey: .downloadCleanupPolicy) {
            downloadCleanupPolicy = policy
        } else if let legacyBool = try container.decodeIfPresent(Bool.self, forKey: .removeDownloadAfterPlay) {
            downloadCleanupPolicy = legacyBool ? .oncePlayed : nil
        }
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(autoQueueMode, forKey: .autoQueueMode)
        try container.encodeIfPresent(skipIntroSeconds, forKey: .skipIntroSeconds)
        try container.encodeIfPresent(skipOutroSeconds, forKey: .skipOutroSeconds)
        try container.encodeIfPresent(archiveOnComplete, forKey: .archiveOnComplete)
        try container.encodeIfPresent(playbackSpeed, forKey: .playbackSpeed)
        try container.encodeIfPresent(autoDownloadNewEpisodes, forKey: .autoDownloadNewEpisodes)
        try container.encodeIfPresent(downloadCleanupPolicy, forKey: .downloadCleanupPolicy)
        try container.encodeIfPresent(autoDownloadEpisodeLimit, forKey: .autoDownloadEpisodeLimit)
        try container.encodeIfPresent(markedPlayedBefore, forKey: .markedPlayedBefore)
        try container.encodeIfPresent(privacyMode, forKey: .privacyMode)
        try container.encodeIfPresent(notificationsEnabled, forKey: .notificationsEnabled)
        try container.encodeIfPresent(autoHideUnplayedDays, forKey: .autoHideUnplayedDays)
        try container.encodeIfPresent(episodeSortOrder, forKey: .episodeSortOrder)
        try container.encodeIfPresent(trimSilence, forKey: .trimSilence)
        try container.encodeIfPresent(volumeBoost, forKey: .volumeBoost)
        try container.encodeIfPresent(voiceBoost, forKey: .voiceBoost)
        try container.encodeIfPresent(normalizeLoudness, forKey: .normalizeLoudness)
        try container.encodeIfPresent(ultraTranscriptSource, forKey: .ultraTranscriptSource)
        try container.encodeIfPresent(ultraChaptersSource, forKey: .ultraChaptersSource)
        try container.encodeIfPresent(skipForwardSeconds, forKey: .skipForwardSeconds)
        try container.encodeIfPresent(skipBackwardSeconds, forKey: .skipBackwardSeconds)
        if !serverExtras.isEmpty {
            try container.encode(serverExtras, forKey: .serverExtras)
        }
        // Do NOT encode legacy removeDownloadAfterPlay — new data uses downloadCleanupPolicy
    }
    
    init() {}
    
    // MARK: - Server Sync Mapping
    
    /// Extra keys from the server that don't map to a local property.
    /// Preserved for round-tripping so other platforms don't lose data.
    var serverExtras: [String: AnyCodableValue] = [:]
    
    /// The payload keys this build models — the ones it can both write and read
    /// back into a property.
    ///
    /// Anything outside this set is another platform's, carried through
    /// `serverExtras` untouched. That is also the limit of what this build is
    /// allowed to *clear*: a key it cannot show the user is not a key the user
    /// can have asked it to delete (`PodcastSettingsPushPayload`).
    static let syncedWireKeys: Set<String> = [
        "skipIntroSec", "skipOutroSec", "autopilot", "playbackSpeed",
        "autoDownload", "downloadCleanup", "autoDownloadEpisodeLimit",
        "archiveOnComplete", "privacyMode", "notifications", "autoHideUnplayedDays",
        "episodeSort", "trimSilence", "volumeBoost",
        // Membership is what makes a reset to Global Setting an
        // explicit null (`PodcastSettingsPushPayload`), and what keeps the
        // trailing loop in `fromServerPayload` from banking them in extras too.
        "voiceBoost", "normalizeLoudness",
        // 26.10.1: the two Ultra source overrides, for the same reason as the pair above.
        "ultraTranscriptSource", "ultraChaptersSource",
        // The per-podcast skip distances, for the same reason.
        "skipForwardSec", "skipBackwardSec"
    ]

    /// Keys an earlier build of this app could only carry as `serverExtras`
    /// passthrough, one group per release that began modelling them. Append a group;
    /// never edit or reorder one — `PodcastManager` records how many it has applied.
    ///
    /// For these keys, a copy in `serverExtras` or an entry in the confirmed-push
    /// record (`proPodcastSettingsBase_*`) can only have come from an older build
    /// echoing a value it could not read — never from a choice made on this device.
    /// So `init(from:)` drops the copy, `toServerPayload()` never sends one, and
    /// `PodcastManager` forgets the record entries once, at upgrade. Without that, the
    /// first push after upgrading sent the stale echo — or, echo gone, a null that
    /// deleted another device's choice from the server.
    ///
    /// Deliberately NOT retrofitted to `trimSilence`/`volumeBoost` (promoted in build
    /// 12): builds 12–43 modelled them, so their record entries may be genuine, and
    /// forgetting one would silently swallow a reset to Global Setting.
    static let promotedFromPassthrough: [Set<String>] = [
        ["voiceBoost", "normalizeLoudness"],   // 26.9.0
        ["ultraTranscriptSource", "ultraChaptersSource"],   // 26.10.1
        ["skipForwardSec", "skipBackwardSec"],               // after 26.11.0
    ]
    static let passthroughEchoKeys: Set<String> = Set(promotedFromPassthrough.joined())

    /// Convert local settings to the server's payload format.
    /// Only includes non-nil overrides. Unknown keys from `serverExtras` are merged.
    func toServerPayload() -> [String: AnyCodableValue] {
        var payload: [String: AnyCodableValue] = [:]
        
        if let skipIntroSeconds { payload["skipIntroSec"] = .int(skipIntroSeconds) }
        if let skipOutroSeconds { payload["skipOutroSec"] = .int(skipOutroSeconds) }
        if let autoQueueMode { payload["autopilot"] = .string(autoQueueMode.serverValue) }
        if let playbackSpeed { payload["playbackSpeed"] = .double(playbackSpeed) }
        if let autoDownloadNewEpisodes { payload["autoDownload"] = .bool(autoDownloadNewEpisodes) }
        if let downloadCleanupPolicy { payload["downloadCleanup"] = .string(downloadCleanupPolicy.serverValue) }
        if let autoDownloadEpisodeLimit { payload["autoDownloadEpisodeLimit"] = .int(autoDownloadEpisodeLimit) }
        if let archiveOnComplete { payload["archiveOnComplete"] = .bool(archiveOnComplete) }
        if let privacyMode { payload["privacyMode"] = .bool(privacyMode) }
        if let notificationsEnabled { payload["notifications"] = .bool(notificationsEnabled) }
        if let autoHideUnplayedDays { payload["autoHideUnplayedDays"] = .int(autoHideUnplayedDays) }
        if let trimSilence { payload["trimSilence"] = .bool(trimSilence) }
        if let volumeBoost { payload["volumeBoost"] = .bool(volumeBoost) }
        if let voiceBoost { payload["voiceBoost"] = .bool(voiceBoost) }
        if let normalizeLoudness { payload["normalizeLoudness"] = .bool(normalizeLoudness) }
        if let ultraTranscriptSource { payload["ultraTranscriptSource"] = .string(ultraTranscriptSource) }
        if let ultraChaptersSource { payload["ultraChaptersSource"] = .string(ultraChaptersSource) }
        // Always an integer on the wire (`60`, never `60.0`).
        if let skipForwardSeconds { payload["skipForwardSec"] = .int(skipForwardSeconds) }
        if let skipBackwardSeconds { payload["skipBackwardSec"] = .int(skipBackwardSeconds) }
        
        // Merge unknown keys for round-tripping.
        //
        // Guarded on `payload[key] == nil` rather than overwriting blindly. An
        // install that predates a key's *promotion* still carries the old value
        // in `serverExtras` — nothing prunes it — and a blind overwrite lets that
        // stale copy beat the user's current choice on every push. The existing
        // code solved this for `episodeSort` alone by re-asserting it after the
        // merge (below); this generalises it to every promoted key, which is what
        // `trimSilence`/`volumeBoost` needed on promotion.
        //
        // Deliberately NOT `where !Self.syncedWireKeys.contains(key)`: an
        // `episodeSort` value this build does not recognise legitimately lives in
        // extras, and skipping modelled keys wholesale would drop it on push,
        // losing the choice of whichever device set it.
        for (key, value) in serverExtras where payload[key] == nil && !Self.passthroughEchoKeys.contains(key) {
            payload[key] = value
        }
        
        // After the extras merge, deliberately. A device can be carrying an
        // `episodeSort` value it did not recognise (a future order, or another
        // platform's) in `serverExtras` at the same time as the user picks a
        // real one here — and a locally chosen order is the newer fact. Written
        // first, the extras loop would put the stale value straight back.
        //
        // Omitted entirely when nothing is chosen: the server's per-podcast
        // merge is additive (`payload || EXCLUDED.payload`), so an absent key
        // means "leave it alone" and can never overwrite another device's
        // choice with a default.
        //
        // Clearing therefore has to be said with an explicit null, and this
        // method never says it — absence here means "not set", which is not the
        // same claim. `PodcastSettingsPushPayload` adds the nulls at push time,
        // where the record of what the server last accepted lives. The sort
        // picker still offers no "unset" option, so `episodeSort` in particular
        // has no clear transition to make; every picker with a Default row does.
        if let episodeSortOrder {
            payload["episodeSort"] = .string(episodeSortOrder.rawValue)
        }
        
        return payload
    }
    
    /// Reads a boolean override that may arrive as a bool, or — defensively — as
    /// a number. `nil` means the key was absent, which means "inherit"; it is
    /// deliberately distinct from `false`, which is an explicit off.
    private static func decodeFlag(_ value: AnyCodableValue?) -> Bool? {
        switch value {
        case .bool(let v):   return v
        case .double(let v): return v != 0
        case .int(let v):    return v != 0
        default:             return nil
        }
    }

    /// The per-podcast keys whose server value this build reads as whole seconds, rounded and clamped at 0.
    static let skipSecondsWireKeys: Set<String> = ["skipIntroSec", "skipOutroSec"]

    /// Whole seconds from a server skip value, rounded to nearest with ties away from zero (`.rounded()`): the web stores
    /// fractions such as 15.6, which read as 16. A negative value reads as 0, as the web reads it: a per-show "no skip" that
    /// overrides the global. `nil` only for a value this build cannot read: a non-number, or a number with no `Int`
    /// representation (never the trapping `Int(_:)`).
    static func skipSeconds(from value: AnyCodableValue) -> Int? {
        value.asInt.map { max(0, $0) }
    }

    /// The server's payload as this build reads it, for comparing with what the device holds: each skip value becomes the
    /// `.int` it decodes to (rounded, a negative clamped to 0), so a stored 15.6 equals a local 16, and a stored -5 a local 0,
    /// and neither is pushed back as a local edit. A skip value
    /// this build cannot read is left out; `unreadableKeys(in:)` names it, so a caller leaves the key alone instead of
    /// reading its absence as a server-side clear.
    static func comparablePayload(_ payload: [String: AnyCodableValue]) -> [String: AnyCodableValue] {
        var comparable = payload
        for key in skipSecondsWireKeys {
            guard let raw = payload[key], raw != .null else { continue }
            comparable[key] = skipSeconds(from: raw).map { AnyCodableValue.int($0) }
        }
        return comparable
    }

    /// Skip keys the server holds with a value this build cannot read (`skipSeconds(from:)`: a non-number, or a number with
    /// no `Int` representation; a negative is readable and clamps to 0). A pull leaves these alone:
    /// the local value stays and nothing, never a `null`, is pushed for them.
    static func unreadableKeys(in payload: [String: AnyCodableValue]) -> Set<String> {
        let skipSeconds = skipSecondsWireKeys.filter { key in
            guard let raw = payload[key], raw != .null else { return false }
            return Self.skipSeconds(from: raw) == nil
        }
        // A per-show skip distance outside 1–300, `0`, a fraction or a string reads as absent, and a client never rewrites it
        // (the sync contract).
        let skipDistances = skipDistanceWireKeys.filter { key in
            guard let raw = payload[key], raw != .null else { return false }
            return skipDistance(from: raw) == nil
        }
        return skipSeconds.union(skipDistances)
    }

    /// The per-show skip distance keys.
    static let skipDistanceWireKeys: Set<String> = ["skipForwardSec", "skipBackwardSec"]

    /// Whether `value` is a word this build cannot read for the enum key `key` (an out-of-vocabulary
    /// value of an enum key). Three keys are covered, each judged by its WIRE vocabulary, so a local raw value such as `afterOneWeek` counts as unknown:
    /// `autopilot` (`AutoQueueMode.fromServerValue`), `downloadCleanup` (`DownloadCleanupPolicy.fromServerValue`) and `episodeSort`
    /// (`EpisodeSortOrder`, whose raw values are the wire words). `fromServerPayload` reads such a word as
    /// unset (an unknown `episodeSort` word is banked in `serverExtras` for the round trip), so it is never applied here, and a pull
    /// that finds it where this device had pushed a word of its own forgets the pushed record
    /// (`PodcastManager.applyPerPodcastOverridesFromServer`), so that no push sends it back or deletes it with a `null`.
    static func isOutOfVocabulary(_ value: AnyCodableValue?, forWireKey key: String) -> Bool {
        guard case .string(let raw)? = value else { return false }
        switch key {
        case "autopilot": return AutoQueueMode.fromServerValue(raw) == nil
        case "downloadCleanup": return DownloadCleanupPolicy.fromServerValue(raw) == nil
        case "episodeSort": return EpisodeSortOrder(rawValue: raw) == nil
        default: return false
        }
    }

    /// Create a PodcastSettings from a server payload dictionary.
    /// Known keys are mapped to local properties; unknown keys are stored in `serverExtras`.
    static func fromServerPayload(_ payload: [String: AnyCodableValue]) -> PodcastSettings {
        var settings = PodcastSettings()
        
        // Skip intro/outro: accept both .int and .double (server may send 15 or 15.0, or a web fraction like 15.6)
        if let raw = payload["skipIntroSec"], let v = Self.skipSeconds(from: raw) { settings.skipIntroSeconds = v }
        if let raw = payload["skipOutroSec"], let v = Self.skipSeconds(from: raw) { settings.skipOutroSeconds = v }
        if case .string(let v) = payload["autopilot"] { settings.autoQueueMode = AutoQueueMode.fromServerValue(v) }
        // Playback speed: accept both .double and .int (server may send 2 or 2.0)
        if case .double(let v) = payload["playbackSpeed"] { settings.playbackSpeed = v }
        else if case .int(let v) = payload["playbackSpeed"] { settings.playbackSpeed = Double(v) }
        if case .bool(let v) = payload["autoDownload"] { settings.autoDownloadNewEpisodes = v }
        if case .string(let v) = payload["downloadCleanup"] { settings.downloadCleanupPolicy = DownloadCleanupPolicy.fromServerValue(v) }
        if case .int(let v) = payload["autoDownloadEpisodeLimit"] { settings.autoDownloadEpisodeLimit = v }
        if case .bool(let v) = payload["archiveOnComplete"] { settings.archiveOnComplete = v }
        if case .bool(let v) = payload["privacyMode"] { settings.privacyMode = v }
        if case .bool(let v) = payload["notifications"] { settings.notificationsEnabled = v }
        if case .int(let v) = payload["autoHideUnplayedDays"] { settings.autoHideUnplayedDays = v }
        // Boolean on the wire (verified against prod). The numeric branches exist
        // so an unexpected shape degrades to a sane value instead of being
        // dropped — a client that hard-fails on a surprising JSON type is a bad
        // client. They are NOT evidence that the wire is numeric.
        settings.trimSilence = Self.decodeFlag(payload["trimSilence"])
        settings.volumeBoost = Self.decodeFlag(payload["volumeBoost"])
        settings.voiceBoost = Self.decodeFlag(payload["voiceBoost"])
        settings.normalizeLoudness = Self.decodeFlag(payload["normalizeLoudness"])
        // Any string, unknown ones included: stored raw and re-emitted unchanged, never coerced.
        // Absent, null or non-string reads as unset. Both keys are in `syncedWireKeys`, so the trailing
        // loop below does not bank them in `serverExtras` as well.
        if case .string(let v) = payload["ultraTranscriptSource"] { settings.ultraTranscriptSource = v }
        if case .string(let v) = payload["ultraChaptersSource"] { settings.ultraChaptersSource = v }
        // Only a valid skip distance is read. Both keys are in `syncedWireKeys`, so an invalid value is not banked below either: it is absent.
        settings.skipForwardSeconds = skipDistance(from: payload["skipForwardSec"])
        settings.skipBackwardSeconds = skipDistance(from: payload["skipBackwardSec"])
        // An order this build does not know must not decode into a bogus case,
        // and must not be dropped either — the device that set it would lose
        // its choice on the next round-trip through this one. `episodeSort` is
        // in `knownKeys`, so the loop below will not also bank it.
        if case .string(let v) = payload["episodeSort"] {
            if let order = EpisodeSortOrder(rawValue: v) {
                settings.episodeSortOrder = order
            } else {
                settings.serverExtras["episodeSort"] = .string(v)
            }
        }
        
        // Preserve unknown keys for round-tripping
        for (key, value) in payload where !Self.syncedWireKeys.contains(key) {
            settings.serverExtras[key] = value
        }
        
        return settings
    }
    
    // MARK: - Field-Level Merge
    
    /// Merge server settings with local settings at the field level.
    /// Local non-nil fields take priority (they were just pushed to the server).
    /// Server values fill in fields that are nil locally (cross-device adoption).
    /// Server extras are merged with local extras taking priority.
    func merging(serverSettings: PodcastSettings) -> PodcastSettings {
        var result = self
        
        // For each field: keep local if non-nil, otherwise adopt server value
        if result.autoQueueMode == nil { result.autoQueueMode = serverSettings.autoQueueMode }
        if result.skipIntroSeconds == nil { result.skipIntroSeconds = serverSettings.skipIntroSeconds }
        if result.skipOutroSeconds == nil { result.skipOutroSeconds = serverSettings.skipOutroSeconds }
        if result.archiveOnComplete == nil { result.archiveOnComplete = serverSettings.archiveOnComplete }
        if result.playbackSpeed == nil { result.playbackSpeed = serverSettings.playbackSpeed }
        if result.autoDownloadNewEpisodes == nil { result.autoDownloadNewEpisodes = serverSettings.autoDownloadNewEpisodes }
        if result.downloadCleanupPolicy == nil { result.downloadCleanupPolicy = serverSettings.downloadCleanupPolicy }
        if result.autoDownloadEpisodeLimit == nil { result.autoDownloadEpisodeLimit = serverSettings.autoDownloadEpisodeLimit }
        if result.privacyMode == nil { result.privacyMode = serverSettings.privacyMode }
        if result.notificationsEnabled == nil { result.notificationsEnabled = serverSettings.notificationsEnabled }
        if result.autoHideUnplayedDays == nil { result.autoHideUnplayedDays = serverSettings.autoHideUnplayedDays }
        if result.episodeSortOrder == nil { result.episodeSortOrder = serverSettings.episodeSortOrder }
        if result.trimSilence == nil { result.trimSilence = serverSettings.trimSilence }
        if result.volumeBoost == nil { result.volumeBoost = serverSettings.volumeBoost }
        if result.voiceBoost == nil { result.voiceBoost = serverSettings.voiceBoost }
        if result.normalizeLoudness == nil { result.normalizeLoudness = serverSettings.normalizeLoudness }
        if result.ultraTranscriptSource == nil { result.ultraTranscriptSource = serverSettings.ultraTranscriptSource }
        if result.ultraChaptersSource == nil { result.ultraChaptersSource = serverSettings.ultraChaptersSource }
        if result.skipForwardSeconds == nil { result.skipForwardSeconds = serverSettings.skipForwardSeconds }
        if result.skipBackwardSeconds == nil { result.skipBackwardSeconds = serverSettings.skipBackwardSeconds }
        // markedPlayedBefore is local-only (not synced) — don't merge
        
        // Merge server extras: server values fill gaps, local extras take priority
        for (key, value) in serverSettings.serverExtras where result.serverExtras[key] == nil {
            result.serverExtras[key] = value
        }
        
        return result
    }
}

/// Which audio effects play for one episode.
struct AudioEffectSelection: Equatable {
    var trimSilence = false
    var volumeBoost = false
    var voiceBoost = false
    var normalizeLoudness = false

    /// Per-podcast override over global default, for every effect: a podcast's
    /// explicit `true`/`false` wins, and `nil` inherits the global (absent
    /// is *inherit*, never *off*). One resolver for all four, so
    /// the precedence cannot drift between an old effect and a new one.
    static func resolve(podcast: PodcastSettings, global: AudioEffectSelection) -> AudioEffectSelection {
        AudioEffectSelection(trimSilence: podcast.trimSilence ?? global.trimSilence,
                             volumeBoost: podcast.volumeBoost ?? global.volumeBoost,
                             voiceBoost: podcast.voiceBoost ?? global.voiceBoost,
                             normalizeLoudness: podcast.normalizeLoudness ?? global.normalizeLoudness)
    }
}
