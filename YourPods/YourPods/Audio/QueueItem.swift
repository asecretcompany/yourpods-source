import Foundation

enum LocalAudioResolutionPolicy: String, Codable, Sendable {
    case legacyGUID, verifiedSource
}

// MARK: - Feed URL secrecy

/// Whether a feed URL is itself a credential, judged from the URL alone.
///
/// A private feed does not always carry a username: Buzzsprout, Supercast, Memberful, Patreon and
/// Substack-style feeds put the subscriber's secret in the PATH (`/private/<token>.rss`), so there is
/// no userinfo, no query and no stored credential to find, and a classifier that looks only for those
/// calls the feed public. This is the single test for that shape. `QueueItem.canPublishSystemFeedIdentity`
/// (Now Playing entity IDs, relevance, media-intent donations), the OS 27 schema queries and the
/// podcast-side classification (`PodcastManager.refreshFeedPrivacy`, `AudioManager`) all call it, so the
/// system surfaces cannot disagree about one feed.
///
/// The error is deliberately lopsided. A false "private" only costs the feed its Siri/Now Playing
/// reachability; a false "public" hands a secret to a system service. Private means any of:
/// - userinfo, a query, or no usable host (these were already private);
/// - a path segment containing a membership word (`private`, `premium`, `member(s)`, `subscriber(s)`,
///   `patron(s)`, `supporter(s)`, `token`, `secret`) at the start of any alphanumeric run, so
///   `members-only` and `privatefeed` match and `remember` does not;
/// - a path segment that contains a UUID anywhere (eight-four-four-four-twelve hex groups, either case, whatever
///   precedes or follows it or delimits it: `/`, `\`, `;`, an encoded or Unicode separator), or that holds an
///   alphanumeric run of 32+ characters with a digit (every 32+
///   hex string, whatever it is joined to: `my-show-<40 hex>`, `12345_<64 hex>`, each part of a JWT), or a piece of
///   20+ characters mixing upper case, lower case and digits, where a piece is the text between characters outside
///   `[A-Za-z0-9_-]` (so `Xk3_9aQ-LmZ8...` counts as one token, and a token joined by an encoded `/` is judged whole).
///
/// Known limits, all on the safe side except the last: public feeds on UUID paths (Omny `/d/playlist/<uuid>/...`,
/// some Megaphone ids) and long CamelCase slugs read as private. The same goes for a readable slug of 20+ characters
/// that mixes cases and contains a digit, hyphens and underscores included (`The-Joe-Rogan-Experience-2020-Edition`):
/// the rule cannot tell it from a token, and a false "private" only costs Siri reachability. A secret in the host, in
/// a lowercase token under 32 characters, or in a fragment still reads as public.
enum FeedURLPrivacy {
    private static let membershipWords = ["private", "premium", "member", "subscriber", "patron",
                                          "supporter", "token", "secret"]

    static func carriesSecret(_ feedURL: String) -> Bool {
        guard let components = URLComponents(string: feedURL),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil else { return true }
        // Split the ENCODED path, then decode each segment: an encoded `/` stays inside its segment, so a token joined
        // by one is judged whole instead of as two short halves.
        return components.percentEncodedPath.split(separator: "/").contains {
            isSecretSegment(String($0).removingPercentEncoding ?? String($0))
        }
    }

    private static func isAlphanumeric(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber)
    }

    private static func isSecretSegment(_ segment: String) -> Bool {
        var base = segment
        // `<token>.rss` / `<token>.xml`: judge the token, not the extension.
        if let dot = base.lastIndex(of: "."), base.distance(from: dot, to: base.endIndex) <= 6 {
            base = String(base[..<dot])
        }
        let runs = base.lowercased().split(whereSeparator: { !isAlphanumeric($0) })
        if runs.contains(where: { run in membershipWords.contains { run.hasPrefix($0) } }) { return true }
        // A UUID anywhere in the decoded segment, whatever delimits it. Servers disagree with Foundation about what
        // separates path parts (`\`, `;` parameters, an encoded slash, Unicode spaces), so the test does not rely on
        // any delimiter and has no boundary requirement.
        if containsUUID(segment) { return true }
        // Token shapes are judged on pieces of the segment, not on the whole of it: a token is often joined to other
        // text by `-`, `_` or `.` (`my-show-<40 hex>`, a JWT's three dotted parts). An encoded `/` joins pieces too.
        let joined = base.filter { $0 != "/" }
        for run in joined.split(whereSeparator: { !isAlphanumeric($0) }) where run.count >= 32 && run.contains(where: \.isNumber) {
            return true
        }
        for piece in joined.split(whereSeparator: { !(isAlphanumeric($0) || $0 == "_" || $0 == "-") })
        where piece.count >= 20 && piece.contains(where: \.isNumber) && piece.contains(where: \.isUppercase)
            && piece.contains(where: \.isLowercase) {
            return true
        }
        return false
    }

    /// Whether `text` contains eight-four-four-four-twelve hex groups joined by `-`, in either case, anywhere.
    private static func containsUUID(_ text: String) -> Bool {
        let chars = Array(text)
        guard chars.count >= 36 else { return false }
        for start in 0...(chars.count - 36) {
            var matches = true
            for offset in 0..<36 {
                let char = chars[start + offset]
                if [8, 13, 18, 23].contains(offset) { if char != "-" { matches = false; break } }
                else if !char.isHexDigit || !char.isASCII { matches = false; break }
            }
            if matches { return true }
        }
        return false
    }
}

// MARK: - Queue Item

/// Lightweight value type representing an item in the playback queue.
/// Separate from the SwiftData Episode model to avoid threading issues with AVFoundation.
struct QueueItem: Identifiable, Equatable, Codable, Sendable {
    /// The episode GUID, or the clip id on a clip row. Settable only inside this type (`episodeOfClip`).
    private(set) var id: String
    let title: String
    let podcastTitle: String
    let audioUrl: String
    let artworkUrl: String?
    /// Podcast logo used as Now Playing artwork fallback when the episode
    /// image can't be loaded (offline with a cold cache). The logo is far more
    /// likely to be disk-cached — it's the thumbnail shown across the app.
    var fallbackArtworkUrl: String? = nil
    /// The artwork the app shows for this item: the episode's own, else the podcast logo — the same order the lock
    /// screen tries (`AudioManager.artworkCandidates`). An item rebuilt from a server row with no art has only the logo.
    var displayArtworkUrl: String? {
        [artworkUrl, fallbackArtworkUrl].lazy.compactMap { $0 }.first { !$0.isEmpty }
    }
    let durationSeconds: Int?
    var positionSeconds: Int = 0
    let podcastUrl: String

    /// The same queue row and media source, independent of position or display metadata.
    func matchesExactSource(_ other: Self) -> Bool {
        id == other.id && podcastUrl == other.podcastUrl && audioUrl == other.audioUrl
    }
    let pubDate: Date?
    var podcastAuthor: String? = nil
    var chaptersUrl: String? = nil
    var transcriptUrl: String? = nil
    /// MIME type declared by the feed for `transcriptUrl`.
    var transcriptType: String? = nil
    var episodeDescription: String? = nil
    var chaptersJSON: String? = nil

    // Per-episode playback settings (resolved at enqueue time)
    var skipIntroSeconds: Int = 0
    var skipOutroSeconds: Int = 0
    var playbackSpeed: Float = 1.0
    
    /// P3 — Privacy Preserving Playback. When true, tracking/DAI prefixes are
    /// stripped from audioUrl before playback. Resolved at enqueue time from
    /// per-podcast settings with global fallback.
    var privacyMode: Bool = false
    
    /// Whether this episode has been marked as played (runtime-only, not serialized).
    /// Used by AudioManager.playEpisode(preserveCurrent:) to skip re-queuing played episodes.
    var isPlayed: Bool = false
    
    /// Local file URL for downloaded episodes (not serialized — device-specific).
    /// When set, AudioManager skips URL resolution and plays directly from disk.
    var localFileUrl: URL? = nil {
        // Attaching a path is proof the file existed: remember it (see `knownDownloaded`).
        didSet { if localFileUrl != nil { knownDownloaded = true } }
    }

    /// Whether this episode's audio was on this device's disk the last time the device resolved it.
    ///
    /// Persisted, unlike `localFileUrl` (device-local paths are never written, see
    /// `QueueItemLocalAudioResolutionPolicyTests`), because it answers one question a cold start
    /// cannot otherwise answer: the download store finishes its repair after launch, so for a short
    /// window the resolver that finds a downloaded file does not exist yet, and a restored item has
    /// no path. `AudioManager.playEpisode` waits a bounded moment for the resolver only for an item
    /// that carries this hint, and streams otherwise. A hint, never authority: playback still needs
    /// the resolved file to exist, and the flag is cleared when the resolver says there is none.
    /// Local persistence only; the Watch and Pro payloads are explicit and never carry it.
    var knownDownloaded: Bool = false

    /// Local queue safety only; explicit Watch and Pro payloads never carry this field.
    var localAudioResolutionPolicy: LocalAudioResolutionPolicy = .legacyGUID
    
    /// Auth headers for protected feeds (not serialized)
    var authHeaders: [String: String]? = nil

    /// Non-secret local classification. nil means unresolved and suppresses system IDs.
    /// A persisted public value must be revalidated on cold restore. Never transported.
    var isPrivateFeed: Bool? = nil

    /// Pure eligibility shared by system metadata and explicit playback suggestions.
    /// The local classification is resolved outside metadata publication.
    var canPublishSystemFeedIdentity: Bool {
        guard isPrivateFeed == false, authHeaders?.isEmpty != false,
              !FeedURLPrivacy.carriesSecret(podcastUrl),
              !id.isEmpty, !podcastUrl.isEmpty,
              startSec == nil, endSec == nil, !isClipRow,
              !id.hasPrefix(Self.playlistSegmentIdPrefix) else { return false }
        return true
    }

    /// A timestamp range of the episode's audio, in whole seconds — set only on a segment
    /// (a bounded moment), which plays `startSec..<endSec` continuously against the
    /// ORIGINAL episode and then reports its end so the next segment can load.
    ///
    /// Optional and absent by default, so every queue persisted by an earlier build decodes
    /// unchanged, and an earlier build decoding one of these ignores the two keys
    /// (`JSONDecoder` skips unknown keys). The watch wire is an explicit dictionary
    /// (`WatchWireFormat`) and never carries them.
    var startSec: Int? = nil
    var endSec: Int? = nil

    /// Set only on a clip row: a moment or topic of an Ultra episode that sits in Up Next as its own row,
    /// keyed by its clip id (`QueueRowKey`). Optional and absent by default, so a queue persisted by an earlier
    /// build decodes unchanged, and an earlier build decoding one ignores the key. A clip row is neither a
    /// segment nor a run part: it has no `startSec`/`endSec`, and the run player builds the parts when it plays.
    var queueClip: QueueClip? = nil

    enum CodingKeys: String, CodingKey {
        case id, title, podcastTitle, audioUrl, artworkUrl, fallbackArtworkUrl, durationSeconds, positionSeconds, podcastUrl, pubDate, podcastAuthor, chaptersUrl, transcriptUrl, transcriptType, episodeDescription, chaptersJSON
        case skipIntroSeconds, skipOutroSeconds, playbackSpeed
        case privacyMode, isPrivateFeed, localAudioResolutionPolicy, knownDownloaded
        case startSec, endSec
        case queueClip
    }
    
    /// Custom decoder with backward-compatible defaults for new fields.
    /// Queues persisted before this change won't have skip/speed keys — they decode as 0/1.0.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        podcastTitle = try c.decode(String.self, forKey: .podcastTitle)
        audioUrl = try c.decode(String.self, forKey: .audioUrl)
        artworkUrl = try c.decodeIfPresent(String.self, forKey: .artworkUrl)
        fallbackArtworkUrl = try c.decodeIfPresent(String.self, forKey: .fallbackArtworkUrl)
        durationSeconds = try c.decodeIfPresent(Int.self, forKey: .durationSeconds)
        positionSeconds = try c.decodeIfPresent(Int.self, forKey: .positionSeconds) ?? 0
        podcastUrl = try c.decode(String.self, forKey: .podcastUrl)
        pubDate = try c.decodeIfPresent(Date.self, forKey: .pubDate)
        podcastAuthor = try c.decodeIfPresent(String.self, forKey: .podcastAuthor)
        chaptersUrl = try c.decodeIfPresent(String.self, forKey: .chaptersUrl)
        transcriptUrl = try c.decodeIfPresent(String.self, forKey: .transcriptUrl)
        transcriptType = try c.decodeIfPresent(String.self, forKey: .transcriptType)
        episodeDescription = try c.decodeIfPresent(String.self, forKey: .episodeDescription)
        chaptersJSON = try c.decodeIfPresent(String.self, forKey: .chaptersJSON)
        skipIntroSeconds = try c.decodeIfPresent(Int.self, forKey: .skipIntroSeconds) ?? 0
        skipOutroSeconds = try c.decodeIfPresent(Int.self, forKey: .skipOutroSeconds) ?? 0
        playbackSpeed = try c.decodeIfPresent(Float.self, forKey: .playbackSpeed) ?? 1.0
        privacyMode = try c.decodeIfPresent(Bool.self, forKey: .privacyMode) ?? false
        isPrivateFeed = try c.decodeIfPresent(Bool.self, forKey: .isPrivateFeed)
        localAudioResolutionPolicy = try c.decodeIfPresent(LocalAudioResolutionPolicy.self,
            forKey: .localAudioResolutionPolicy) ?? .legacyGUID
        knownDownloaded = try c.decodeIfPresent(Bool.self, forKey: .knownDownloaded) ?? false
        startSec = try c.decodeIfPresent(Int.self, forKey: .startSec)
        endSec = try c.decodeIfPresent(Int.self, forKey: .endSec)
        queueClip = try c.decodeIfPresent(QueueClip.self, forKey: .queueClip)
    }
    
    /// Memberwise init (used in code and tests)
    init(
        id: String,
        title: String,
        podcastTitle: String,
        audioUrl: String,
        artworkUrl: String?,
        durationSeconds: Int?,
        positionSeconds: Int = 0,
        podcastUrl: String,
        pubDate: Date?,
        podcastAuthor: String? = nil,
        chaptersUrl: String? = nil,
        transcriptUrl: String? = nil,
        transcriptType: String? = nil,
        episodeDescription: String? = nil,
        chaptersJSON: String? = nil,
        skipIntroSeconds: Int = 0,
        skipOutroSeconds: Int = 0,
        playbackSpeed: Float = 1.0,
        privacyMode: Bool = false,
        fallbackArtworkUrl: String? = nil,
        startSec: Int? = nil,
        endSec: Int? = nil,
        queueClip: QueueClip? = nil
    ) {
        self.id = id
        self.title = title
        self.podcastTitle = podcastTitle
        self.audioUrl = audioUrl
        self.artworkUrl = artworkUrl
        self.durationSeconds = durationSeconds
        self.positionSeconds = positionSeconds
        self.podcastUrl = podcastUrl
        self.pubDate = pubDate
        self.podcastAuthor = podcastAuthor
        self.chaptersUrl = chaptersUrl
        self.transcriptUrl = transcriptUrl
        self.transcriptType = transcriptType
        self.episodeDescription = episodeDescription
        self.chaptersJSON = chaptersJSON
        self.skipIntroSeconds = skipIntroSeconds
        self.skipOutroSeconds = skipOutroSeconds
        self.playbackSpeed = playbackSpeed
        self.privacyMode = privacyMode
        self.fallbackArtworkUrl = fallbackArtworkUrl
        self.startSec = startSec
        self.endSec = endSec
        self.queueClip = queueClip
    }

    // MARK: Clip rows

    /// True for a clip row (a moment or topic as its own Up Next row).
    var isClipRow: Bool { queueClip != nil }

    /// What Up Next shows as the row's title: the clip's, else the episode's.
    var upNextTitle: String { queueClip?.title ?? title }

    /// The episode behind a clip row, as an ordinary episode row; nil for an episode row. Its id is the clip's
    /// episode guid, or the audio URL when the clip never knew one, and it starts from 0 because the clip row's
    /// position belongs to the clip.
    var episodeOfClip: QueueItem? {
        guard let clip = queueClip else { return nil }
        var episode = self
        episode.id = clip.episodeGuid ?? audioUrl
        episode.queueClip = nil
        episode.positionSeconds = 0
        return episode
    }

    /// A clip as an Up Next row. Every episode field comes from `source`; the row has no `pubDate`, no P3
    /// stripping (the server measured the enclosure verbatim, as for a run part) and no segment window.
    static func clipRow(_ clip: QueueClip, source: UltraRunSource) -> QueueItem {
        QueueItem(
            id: clip.id,
            title: source.episodeTitle,
            podcastTitle: source.podcastTitle,
            audioUrl: source.audioUrl,
            artworkUrl: source.artworkUrl,
            durationSeconds: source.durationSeconds,
            podcastUrl: source.podcastUrl,
            pubDate: nil,
            privacyMode: false,
            queueClip: clip)
    }

    // MARK: Segments

    /// Namespace for a segment's `id`. A moment is NOT the library episode: every
    /// id-keyed store (SwiftData progress, the action outbox, Up Next, downloads by GUID,
    /// the watch) must miss it, so its playback can never move the episode's state.
    static let playlistSegmentIdPrefix = "playback-segment:"

    /// The bound a moment plays under — the clip bound, ending in a hand-off.
    var segmentRange: PlaybackClipRange? {
        guard let startSec, let endSec, endSec > startSec else { return nil }
        return PlaybackClipRange(startSec: startSec, endSec: endSec, onEnd: .handOff)
    }

    /// True for a segment (a bounded moment). The one predicate every "never for a moment"
    /// gate reads.
    var isPlaylistSegment: Bool { segmentRange != nil }
    
    // MARK: Ultra runs

    /// Namespaces of the server's ids for a moment and a topic. A part of a run is `<clip id>#<n>`.
    static let ultraMomentIdPrefix = "ultra-moment:"
    static let ultraTopicIdPrefix = "ultra-topic:"

    /// True for one part of an Ultra run (a moment or a topic): a segment whose id carries an Ultra prefix.
    var isUltraRunPart: Bool {
        isPlaylistSegment && (id.hasPrefix(Self.ultraMomentIdPrefix) || id.hasPrefix(Self.ultraTopicIdPrefix))
    }

    /// One part of an Ultra run as a segment item.
    ///
    /// The id is `run.partItemId(index)`, so every id-keyed store (SwiftData progress, the action outbox, Up Next,
    /// downloads by GUID, the watch) misses it and its playback can never move the episode's state. The window is the
    /// part's own, which makes `isPlaylistSegment` true: every "never for a clip" guard fires unchanged. The enclosure
    /// is written verbatim with `privacyMode` off: the server measured that exact address, a P3-stripped one can resolve
    /// to another copy, and URL pinning is the mitigation for dynamically inserted ads.
    ///
    /// - Parameters:
    ///   - index: The 0-based part. One outside the run reads the nearest part, so this never traps.
    ///   - fileSec: Where in the episode file the part starts playing; the part's own start when nil (a scrub into the
    ///     middle of a part passes it).
    ///   - localFile: The downloaded file, when the episode has one; a miss streams.
    static func ultraPart(run: UltraRun, index: Int, source: UltraRunSource, startAt fileSec: Int? = nil,
                          localFile: URL?) -> QueueItem {
        let i = min(max(index, 0), run.parts.count - 1)
        let part = run.parts[i]
        var item = QueueItem(
            id: run.partItemId(i),
            title: run.title.isEmpty ? source.episodeTitle : run.title,
            podcastTitle: source.podcastTitle,
            audioUrl: source.audioUrl,
            artworkUrl: source.artworkUrl,
            durationSeconds: source.durationSeconds,
            positionSeconds: fileSec ?? part.startSec,
            podcastUrl: source.podcastUrl,
            pubDate: nil,
            privacyMode: false,
            startSec: part.startSec,
            endSec: part.endSec)
        item.localFileUrl = localFile
        return item
    }

    /// Convert from SwiftData Episode model, resolving per-podcast settings.
    static func from(episode: Episode, positionSeconds: Int? = nil,
                     includeAuthHeaders: Bool = true) -> QueueItem? {
        guard let audioUrl = episode.audioUrl else { return nil }
        
        // Resolve per-podcast skip/speed settings
        let settings = episode.podcast?.effectiveSettings
        
        var item = QueueItem(
            id: episode.guid,
            title: episode.title,
            podcastTitle: episode.podcastTitle ?? "",
            audioUrl: audioUrl,
            artworkUrl: episode.imageUrl ?? episode.podcast?.logoUrl,
            durationSeconds: episode.durationSeconds,
            positionSeconds: positionSeconds ?? (episode.isPlayed ? 0 : episode.listenedSeconds),
            podcastUrl: episode.podcastUrl ?? "",
            pubDate: episode.pubDate,
            podcastAuthor: episode.podcast?.author,
            chaptersUrl: episode.chaptersUrl,
            transcriptUrl: episode.transcriptUrl,
            transcriptType: episode.transcriptType,
            episodeDescription: episode.episodeDescription,
            chaptersJSON: episode.chaptersJSON,
            skipIntroSeconds: settings?.skipIntroSeconds ?? 0,
            skipOutroSeconds: settings?.skipOutroSeconds ?? 0,
            // SEED ONLY — not the resolution chain. This type is in the model layer
            // and has no SettingsManager, so it cannot see the user's default speed.
            // Every caller (PlayerManager 529/576/779) overwrites this immediately via
            // `applyEffectiveSettings`, which does resolve the default. Do not read
            // this value as authoritative, and do not "fix" it by threading settings in.
            playbackSpeed: Float(settings?.playbackSpeed ?? 1.0)
        )
        // Podcast logo as Now Playing artwork fallback — episode-specific art
        // is rarely in the disk cache; the logo almost always is.
        item.fallbackArtworkUrl = episode.podcast?.logoUrl
        // Public requires an off-main credential-presence check. The model can
        // establish private immediately, including a saved username without headers.
        if let podcast = episode.podcast, podcast.requiresAuth || podcast.feedUsername != nil {
            item.isPrivateFeed = true
        }
        // Attach auth headers for protected feeds
        if includeAuthHeaders, let podcast = episode.podcast, podcast.requiresAuth,
           let header = KeychainHelper.shared.buildBasicAuthHeader(forPodcastUrl: podcast.url) {
            item.authHeaders = ["Authorization": header]
        }
        return item
    }
}

// MARK: - Feed Metadata Snapshot

/// The feed-sourced fields a persisted `QueueItem` can be missing.
///
/// `QueueItem` is a durable SNAPSHOT, not a view onto the library: it is
/// JSON-encoded into `UserDefaults` by `AudioManager.persistQueue()` and
/// decoded back verbatim at launch. Every other kind of per-item state has
/// something that re-resolves it — skip/speed via `applyEffectiveSettings`,
/// `localFileUrl` via `rehydrateLocalFileUrls`, `authHeaders` at play time —
/// but these five had nothing, so a snapshot that was taken while the fields
/// were unknown stayed empty for the life of the item.
///
/// That happens on the queue-sync and playback-adopt rebuild paths:
/// `PlayerManager.mergePreservingLocalFields` fills them from
/// `merged.x ?? localTwin?.x ?? episode?.x`, and with a server row for an
/// episode this device has no local `Episode` twin for yet, all three are nil.
/// The feed arrives minutes later and the `Episode` row gains the description
/// — the snapshot never hears about it.
///
/// Grouped as one type rather than five resolver closures deliberately: they
/// come from a single `Episode` lookup, and `PlayerManager.swift`'s own merge
/// already paid for splitting this kind of fill-in too narrowly once ("Scoping
/// this to the settings branch left `podcastAuthor` and `fallbackArtworkUrl`
/// nil with the values sitting in hand").
struct FeedMetadataSnapshot: Sendable, Equatable {
    var episodeDescription: String?
    var chaptersUrl: String?
    var chaptersJSON: String?
    var transcriptUrl: String?
    var transcriptType: String?
}
