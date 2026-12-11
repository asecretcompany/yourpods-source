import Foundation
import os
import CryptoKit
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Transcript data model
struct Transcript: Sendable {
    let items: [TranscriptItem]
    let type: String
}

/// The transcript formats we can parse.
///
/// The raw value is the canonical MIME type, and also the `Transcript.type` we report
/// back — except `.srt`, which reports `application/srt` for historical reasons.
enum TranscriptFormat: String, Sendable, CaseIterable {
    case plainText = "text/plain"
    case html = "text/html"
    case json = "application/json"
    case vtt = "text/vtt"
    case srt = "application/x-subrip"
    case markdown = "text/markdown"
    case rtf = "application/rtf"

    /// Match a feed's `type="..."`, tolerating MIME parameters and casing.
    static func forMimeType(_ raw: String?) -> TranscriptFormat? {
        guard let raw else { return nil }
        // "text/plain; charset=utf-8" -> "text/plain"
        let mime = raw.components(separatedBy: ";")[0]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !mime.isEmpty else { return nil }
        switch mime {
        case "text/plain", "text/txt": return .plainText
        case "text/html", "application/xhtml+xml": return .html
        case "application/json": return .json
        case "text/vtt", "text/webvtt": return .vtt
        case "application/x-subrip", "application/srt", "text/srt": return .srt
        case "text/markdown", "text/x-markdown": return .markdown
        case "application/rtf", "text/rtf": return .rtf
        default: return nil
        }
    }

    /// Match a URL's path extension, ignoring query strings, fragments, and casing.
    ///
    /// Presigned CDN transcript URLs (`…/t.txt?token=…`) and extension-less REST
    /// endpoints are both routine, so this must never see the raw URL string.
    static func forURL(_ url: String) -> TranscriptFormat? {
        var path = url
        if var comps = URLComponents(string: url) {
            comps.query = nil
            comps.fragment = nil
            path = comps.path.isEmpty ? (comps.string ?? url) : comps.path
        } else if let cut = url.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            path = String(url[url.startIndex..<cut])
        }
        switch (path as NSString).pathExtension.lowercased() {
        case "txt", "text": return .plainText
        case "html", "htm", "xhtml": return .html
        case "json": return .json
        case "vtt": return .vtt
        case "srt": return .srt
        case "md", "markdown", "mdown": return .markdown
        case "rtf": return .rtf
        default: return nil
        }
    }

    /// Last resort when the feed declares nothing and the URL carries no extension.
    ///
    /// Defaults to `.plainText` rather than `.srt`: prose parsed as SRT yields zero
    /// items, and a zero-item transcript makes the Transcript button disappear.
    static func sniffing(_ content: String) -> TranscriptFormat {
        let head = content.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1024)
        if head.hasPrefix(#"{\rtf"#) { return .rtf }
        if head.hasPrefix("{") { return .json }
        if content.contains("WEBVTT") { return .vtt }
        if head.hasPrefix("<") || head.localizedCaseInsensitiveContains("<html") || head.contains("<p>") { return .html }
        if content.contains("-->") { return .srt }
        return .plainText
    }

    /// Resolution order: the feed's declared type, then the URL, then the bytes.
    static func detect(declaredType: String?, url: String, content: String) -> TranscriptFormat {
        forMimeType(declaredType) ?? forURL(url) ?? sniffing(content)
    }

    /// Whether a zero-item parse is worth retrying as plain text.
    ///
    /// True for the grammar-based formats: prose mislabelled as SubRip/WebVTT/JSON is
    /// still readable, so showing it beats showing nothing. False for the markup formats
    /// — they already terminate in the plain-text parser, so zero items there means there
    /// was genuinely no text, and retrying would present raw markup *as* the transcript.
    /// RTF sits between: retry only when the bytes aren't really RTF, so a corrupt-but-real
    /// RTF never spills control words.
    func retriesAsPlainText(given content: String) -> Bool {
        switch self {
        case .srt, .vtt, .json:
            return true
        case .rtf:
            return !content.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(#"{\rtf"#)
        case .plainText, .html, .markdown:
            return false
        }
    }
}

extension TranscriptFormat {
    /// The extension a saved copy of the podcast's own file gets.
    var fileExtension: String {
        switch self {
        case .plainText: "txt"
        case .html: "html"
        case .json: "json"
        case .vtt: "vtt"
        case .srt: "srt"
        case .markdown: "md"
        case .rtf: "rtf"
        }
    }
}

/// The podcast's transcript file as its host serves it, for Save Podcast's Transcript File.
struct TranscriptOriginalFile: Sendable {
    let data: Data
    let format: TranscriptFormat
}

struct TranscriptItem: Identifiable, Sendable {
    let id = UUID()
    let text: String
    let start: TimeInterval
    let duration: TimeInterval
    /// Who is talking, when the transcript says so. nil for a line with no speaker.
    var speaker: String? = nil
    
    var end: TimeInterval { start + duration }
}

/// Which transcript lines print a speaker's name above them: the first line, and each line whose speaker differs
/// from the line above. The web's `speakerLabel` (`transcriptSearch.ts`), ported so both players read a
/// conversation the same way. A speaker name is for reading only: it is never exported and never searched.
enum TranscriptSpeakerLabels {
    /// The name to print above `item`, or nil when it would repeat the line above or the line has no speaker.
    /// `previous` is the line drawn directly above `item`, which under a search filter is not the previous line in the file.
    static func label(for item: TranscriptItem, previous: TranscriptItem?) -> String? {
        guard let speaker = item.speaker, !speaker.isEmpty else { return nil }
        return previous?.speaker == speaker ? nil : speaker
    }

    /// The label of every line of `items` that has one, keyed by item ID, with each line judged against the line above it.
    static func labels(for items: [TranscriptItem]) -> [UUID: String] {
        var labels: [UUID: String] = [:]
        var previous: TranscriptItem?
        for item in items {
            if let name = label(for: item, previous: previous) { labels[item.id] = name }
            previous = item
        }
        return labels
    }
}

/// Fetches and parses transcripts in SRT, VTT, JSON, plain text, and HTML formats.
actor TranscriptService {
    static let shared = TranscriptService()
    private let logger = Logger(subsystem: "com.yourpods", category: "TranscriptService")
    
    /// A parsed transcript is a UUID per cue plus the full text, 1-3 MB for a long episode, so the cache
    /// is bounded and each entry ages out on the same clock as the disk cache.
    private struct CachedTranscript {
        let transcript: Transcript
        /// When the bytes behind it were fetched: the network time, or the disk file's modification time.
        let fetchedAt: Date
    }
    private var memoryCache: [String: CachedTranscript] = [:]
    /// Least recently used first.
    private var memoryCacheOrder: [String] = []
    /// The URLs fetched with `immutable: true` (Ultra's) since this process started, so `removeCachedUltraTranscripts()` finds their
    /// memory copies. Their disk copies live in `ultraDirectory`.
    private var ultraURLs: Set<String> = []
    /// Moves on every `removeCachedUltraTranscripts()`. A fetch that was on the wire when it ran writes nothing afterwards: it began for
    /// an account that is gone.
    private var ultraGeneration = 0
    private let session: URLSession
    private let now: @Sendable () -> Date
    private let memoryCacheLimit: Int
    /// How long a publisher's saved copy is used before it is fetched again (Settings › Advanced › Cache Duration). Read once per
    /// fetch. Ultra's copies (`immutable`) never expire and never read it.
    private let lifetimeSource: OSAllocatedUnfairLock<@Sendable () -> TimeInterval>

    init(session: URLSession = .shared, now: @escaping @Sendable () -> Date = { Date() }, memoryCacheLimit: Int = 8,
         lifetime: @escaping @Sendable () -> TimeInterval = { FeedCacheLifetime.defaultSeconds }) {
        self.session = session
        self.now = now
        self.memoryCacheLimit = memoryCacheLimit
        self.lifetimeSource = OSAllocatedUnfairLock(initialState: lifetime)
    }

    /// Points the lifetime of a publisher's saved copy at `lifetime`, read once per fetch: the app's Settings, at launch
    /// (`YourPodsApp.init`). Ultra's copies (`immutable`) never expire and never read it.
    nonisolated func setLifetime(_ lifetime: @escaping @Sendable () -> TimeInterval) {
        lifetimeSource.withLock { $0 = lifetime }
    }

    /// The URLs whose parsed transcript is held in memory, least recently used first. A test seam.
    var memoryCachedURLs: [String] { memoryCacheOrder }

    private func memoryHit(for url: String, immutable: Bool, lifetime: TimeInterval) -> Transcript? {
        guard let entry = memoryCache[url] else { return nil }
        guard immutable || now().timeIntervalSince(entry.fetchedAt) < lifetime else {
            forget(url)
            return nil
        }
        markUsed(url)
        return entry.transcript
    }

    private func remember(_ transcript: Transcript, for url: String, fetchedAt: Date) {
        memoryCache[url] = CachedTranscript(transcript: transcript, fetchedAt: fetchedAt)
        markUsed(url)
        while memoryCacheOrder.count > max(memoryCacheLimit, 1) {
            forget(memoryCacheOrder[0])
        }
    }

    private func markUsed(_ url: String) {
        memoryCacheOrder.removeAll { $0 == url }
        memoryCacheOrder.append(url)
    }

    private func forget(_ url: String) {
        memoryCache.removeValue(forKey: url)
        memoryCacheOrder.removeAll { $0 == url }
    }
    
    /// A transcript's location and its declared format.
    struct Source: Equatable, Sendable {
        let url: String
        let type: String?
    }

    /// Picks the transcript to load, preferring the live `Episode` over a `QueueItem`'s
    /// enqueue-time snapshot.
    ///
    /// `QueueItem` freezes `transcriptUrl` when the episode is queued, but feeds routinely
    /// publish a transcript days after the episode itself. Trusting the snapshot means an
    /// episode queued before its transcript existed never shows one — no refresh fixes it,
    /// because the snapshot is what the player reads.
    nonisolated static func resolveSource(
        snapshotUrl: String?, snapshotType: String?,
        liveUrl: String?, liveType: String?
    ) -> Source? {
        if let liveUrl, !liveUrl.isEmpty {
            return Source(url: liveUrl, type: liveType)
        }
        if let snapshotUrl, !snapshotUrl.isEmpty {
            return Source(url: snapshotUrl, type: snapshotType)
        }
        return nil
    }

    /// Synchronous entry point for unit tests.
    static func parseContentSync(_ content: String, url: String, type: String?) -> Transcript {
        let instance = TranscriptService()
        // Actors require async context, but parsing is pure/sync — call the static helpers directly
        return instance.parseContentDirect(content, url: url, type: type)
    }
    
    /// Whether `error` is a task or a request being cancelled: the reader abandoned the fetch (its task was re-keyed or closed), which
    /// is the app doing what it meant to and not a failure to report.
    static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// A transcript body as text: UTF-16 by its byte-order mark; else a body with NUL bytes is UTF-16 without a mark when
    /// its NULs are dense and all on one side of the byte pairs (ASCII UTF-16 is valid UTF-8 laced with NULs, so this runs
    /// before the UTF-8 read), else UTF-8 when it reads as UTF-8 (a stray NUL in a UTF-8 file stays UTF-8), and binary
    /// otherwise; a body with no NUL is UTF-8 without its mark, else Latin-1, as `OPMLReader.decodedText` reads.
    /// nil for a binary or empty body, which is never cached.
    private nonisolated static func decodedTranscriptText(_ data: Data) -> String? {
        let head = [UInt8](data.prefix(2))
        let hasUTF16BOM = head == [0xFF, 0xFE] || head == [0xFE, 0xFF]
        if !hasUTF16BOM, data.contains(0x00) {
            if let encoding = markLessUTF16Encoding(data), let text = String(data: data, encoding: encoding), !text.isEmpty,
               !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control && !"\t\n\r".unicodeScalars.contains($0) }) {
                return text
            }
            guard let utf8 = String(data: data, encoding: .utf8), !utf8.isEmpty else { return nil }
            return utf8
        }
        let text = OPMLReader.decodedText(data)
        return text.isEmpty ? nil : text
    }

    /// UTF-16 without a byte-order mark, told by where the NULs of its ASCII characters fall: every NUL on the odd byte of
    /// each pair is little-endian, every one on the even byte big-endian. nil when the length is odd, the NULs fall on
    /// both sides, or they sit in fewer than a quarter of the pairs (a stray NUL in UTF-8 text, not UTF-16). The caller
    /// also refuses a decode holding control characters.
    private nonisolated static func markLessUTF16Encoding(_ data: Data) -> String.Encoding? {
        guard data.count % 2 == 0 else { return nil }
        var evenNULs = 0, oddNULs = 0
        for (offset, byte) in data.enumerated() where byte == 0 {
            if offset % 2 == 0 { evenNULs += 1 } else { oddNULs += 1 }
        }
        guard (evenNULs + oddNULs) * 4 >= data.count / 2 else { return nil }
        if evenNULs == 0, oddNULs > 0 { return .utf16LittleEndian }
        if oddNULs == 0, evenNULs > 0 { return .utf16BigEndian }
        return nil
    }

    /// Fetch and parse the transcript at `url`.
    ///
    /// `immutable` is for a file whose URL is a content hash (Ultra's): the bytes behind it never change, so a copy
    /// in memory or on disk is served at any age. The default expires a copy after the lifetime (Settings › Advanced ›
    /// Cache Duration), because a publisher can correct a file at the same address; when the fetch that follows fails
    /// (no network, a non-2xx answer, a body that is not text, has no cues, or is an HTML page where the feed declared another
    /// format, such as a captive portal's) the publisher's saved copy is served at any age, so a
    /// transcript stays available offline. Either way an entry counts in the memory cache's bound, and a non-2xx
    /// answer is never cached.
    func fetchTranscript(url: String, type: String? = nil, immutable: Bool = false) async -> Transcript? {
        if immutable { ultraURLs.insert(url) }
        let generation = ultraGeneration
        let lifetime = lifetimeSource.withLock { $0 }()

        // Memory cache
        if let cached = memoryHit(for: url, immutable: immutable, lifetime: lifetime) { return cached }
        
        // Disk cache
        let cacheFile = getCacheFile(for: url, immutable: immutable)
        if let transcript = diskHit(cacheFile, url: url, type: type, immutable: immutable, lifetime: lifetime) { return transcript }
        // An Ultra copy an earlier build wrote under the old name: moved into the directory on this first miss and served, so an
        // Ultra listener neither refetches it nor finds it gone offline. Only on a miss: a read that finds its copy stats nothing more.
        if immutable, adoptEarlierBuildsCopy(of: url, into: cacheFile),
           let transcript = diskHit(cacheFile, url: url, type: type, immutable: immutable, lifetime: lifetime) {
            return transcript
        }
        
        // Network
        guard let requestUrl = URL(string: url) else {
            logger.debug("Transcript URL is not a URL: \(url)")
            return nil
        }
        do {
            var uaRequest = URLRequest(url: requestUrl)
            uaRequest.applyYourPodsUserAgent()
            let (data, response) = try await session.data(for: uaRequest)
            // An error page is not a transcript. It parsed as plain text ("Not Found") and
            // was cached for a day, hiding the real transcript after the server recovered.
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                logger.error("Not caching transcript from \(url): HTTP \(http.statusCode)")
                return savedCopy(cacheFile, url: url, type: type, immutable: immutable)
            }
            guard let content = Self.decodedTranscriptText(data) else {
                logger.error("Not caching transcript from \(url): unreadable or binary body")
                return savedCopy(cacheFile, url: url, type: type, immutable: immutable)
            }
            // Ultra's file is JSON, and a copy of it never expires. A plain-text parse can't tell it from a captive
            // portal's HTML (it would make cues of it), so the immutable path caches only a body that parses as JSON.
            if immutable, (try? JSONSerialization.jsonObject(with: data)) == nil {
                logger.error("Not caching Ultra transcript from \(url): not JSON")
                return nil
            }
            let transcript = parseContentDirect(content, url: url, type: type)
            // A publisher's answer that is not their transcript is a failure: saved, it would replace the transcript for its whole
            // lifetime and then be the copy served offline.
            if !immutable, let reason = Self.notATranscript(transcript, content: content, url: url, type: type) {
                logger.error("Not caching transcript from \(url): \(reason, privacy: .public)")
                return savedCopy(cacheFile, url: url, type: type, immutable: immutable)
            }
            // Ultra's copies were removed while this fetch was on the wire: the caller gets the file, and nothing is kept.
            guard !immutable || generation == ultraGeneration else {
                logger.notice("⟦ULTRA⟧ transcript fetched during a removal: not cached")
                return transcript
            }
            if immutable {
                do {
                    try FileManager.default.createDirectory(at: Self.ultraDirectory, withIntermediateDirectories: true)
                } catch {
                    logger.error("⟦ULTRA⟧ Ultra transcript directory not created: \(error.localizedDescription)")
                }
            }
            try? content.write(to: cacheFile, atomically: true, encoding: .utf8)
            remember(transcript, for: url, fetchedAt: now())
            return transcript
        } catch {
            if Self.isCancellation(error) {
                logger.debug("Transcript fetch cancelled: \(url)")
            } else {
                logger.error("Failed to fetch transcript: \(error.localizedDescription)")
                return savedCopy(cacheFile, url: url, type: type, immutable: immutable)
            }
            return nil
        }
    }

    /// Why a publisher's 2xx body is not their transcript, or nil when it is: a parse with no cues, or an HTML page (a captive portal's
    /// sign-in) where the feed declared another format. A feed that declares HTML, by its type or, when it declares none, by the URL's
    /// extension, keeps its HTML transcript.
    private nonisolated static func notATranscript(_ transcript: Transcript, content: String, url: String, type: String?) -> String? {
        if transcript.items.isEmpty { return "no cues" }
        let declared = TranscriptFormat.forMimeType(type) ?? TranscriptFormat.forURL(url)
        if declared != .html, TranscriptFormat.sniffing(content) == .html { return "an HTML page where the feed declared no HTML" }
        return nil
    }

    /// A publisher's saved copy at any age, for a fetch that failed; nil when there is none. Never an Ultra copy (`immutable`): one
    /// never expires, so the disk read above already served any there is. Not remembered in memory, so the next read asks again.
    private func savedCopy(_ cacheFile: URL, url: String, type: String?, immutable: Bool) -> Transcript? {
        guard !immutable, let content = try? String(contentsOf: cacheFile, encoding: .utf8) else { return nil }
        logger.notice("Serving the saved transcript for \(url): the fetch failed")
        return parseContentDirect(content, url: url, type: type)
    }
    
    /// Removes every transcript copy fetched with `immutable: true` (Ultra's), from memory and from disk, whichever launch fetched it:
    /// the Ultra account is leaving this device. A publisher's copy is not Ultra's and stays.
    ///
    /// Ultra's disk copies live in their own directory of the temporary directory (`ultraDirectory`), so removing it removes them all
    /// and nothing else; a read costs no more than before. A copy an earlier build wrote beside the publishers' is moved into the
    /// directory the first time it is read (`adoptEarlierBuildsCopy`), and goes with it from then on; one never read again is left to
    /// the system's cleaning of the temporary directory.
    /// A fetch that is on the wire now writes nothing when it returns (`ultraGeneration`).
    func removeCachedUltraTranscripts() async {
        ultraGeneration &+= 1
        for url in ultraURLs { forget(url) }
        ultraURLs.removeAll()
        do {
            try FileManager.default.removeItem(at: Self.ultraDirectory)
            logger.notice("⟦ULTRA⟧ removed the cached Ultra transcripts")
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            logger.debug("⟦ULTRA⟧ no cached Ultra transcripts on disk")
        } catch {
            logger.error("Ultra transcripts not removed from disk: \(error.localizedDescription)")
        }
    }

    /// The podcast's own transcript file, fetched fresh, with the format it is in. `nil` when the host
    /// answers with an error or nothing arrives.
    func originalFile(url: String, type: String?) async -> TranscriptOriginalFile? {
        guard let requestUrl = URL(string: url) else { return nil }
        do {
            var request = URLRequest(url: requestUrl)
            request.applyYourPodsUserAgent()
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                logger.error("Not saving transcript file from \(url): HTTP \(http.statusCode)")
                return nil
            }
            guard !data.isEmpty else { return nil }
            let format = TranscriptFormat.detect(declaredType: type, url: url,
                                                 content: String(decoding: data.prefix(4096), as: UTF8.self))
            return TranscriptOriginalFile(data: data, format: format)
        } catch {
            logger.error("Failed to fetch transcript file: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Parsing
    
    /// Core routing — determines format and dispatches to the right parser.
    /// `nonisolated` so it can be called from the static test helper without async.
    nonisolated func parseContentDirect(_ content: String, url: String, type: String?) -> Transcript {
        let format = TranscriptFormat.detect(declaredType: type, url: url, content: content)
        let transcript = parse(content, as: format)
        guard transcript.items.isEmpty, format.retriesAsPlainText(given: content) else { return transcript }

        // Backstop: a detection miss otherwise ends as a zero-item transcript, and the UI
        // gates the Transcript button on items.count > 0 — so a wrong guess makes the
        // button silently vanish. Showing readable text beats showing nothing.
        let fallback = parsePlainText(content)
        guard !fallback.items.isEmpty else { return transcript }
        logger.debug("Transcript parsed as \(format.rawValue, privacy: .public) yielded no items — falling back to plain text")
        return fallback
    }

    nonisolated private func parse(_ content: String, as format: TranscriptFormat) -> Transcript {
        switch format {
        case .json: return parseJSON(content)
        case .vtt: return parseVTT(content)
        case .plainText: return parsePlainText(content)
        case .html: return parseHTML(content)
        case .markdown: return parseMarkdown(content)
        case .rtf: return parseRTF(content)
        case .srt: return parseSRT(content)
        }
    }
    
    // MARK: - Plain Text Parser
    
    /// Parses plain text transcripts with optional `[HH:MM:SS]` timestamps.
    /// Segments are separated by blank lines. Each segment's timestamp comes from
    /// the first `[HH:MM:SS]` marker on its first line.
    /// If no timestamps are found, the entire text becomes a single item at 0:00.
    nonisolated func parsePlainText(_ rawContent: String) -> Transcript {
        let content = Self.normalizingLineEndings(rawContent)
        let timestampPattern = /\[(\d{1,2}:\d{2}:\d{2})\]/
        
        // Split into segments on blank lines
        let rawSegments = content.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        
        // Check if any segment has a timestamp
        let hasTimestamps = rawSegments.contains { $0.contains(timestampPattern) }
        
        guard hasTimestamps else {
            // No timestamps — single item with all text
            let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return Transcript(items: [], type: "text/plain") }
            return Transcript(
                items: [TranscriptItem(text: text, start: 0, duration: 0)],
                type: "text/plain"
            )
        }
        
        // Parse each segment
        var items: [TranscriptItem] = []
        for segment in rawSegments {
            // Find the first timestamp in this segment
            guard let match = segment.firstMatch(of: timestampPattern) else { continue }
            let timeStr = String(match.1)
            let start = parseTimestamp(timeStr)
            
            // Clean the text: remove the leading [HH:MM:SS] but preserve inline ones and speaker labels
            let text = segment
                .replacing(/^\[(\d{1,2}:\d{2}:\d{2})\]\s*/, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            
            guard !text.isEmpty else { continue }
            items.append(TranscriptItem(text: text, start: start, duration: 0))
        }
        
        // Calculate durations from the gap between consecutive timestamps
        for i in 0..<items.count {
            if i + 1 < items.count {
                let duration = items[i + 1].start - items[i].start
                items[i] = TranscriptItem(text: items[i].text, start: items[i].start, duration: duration)
            } else {
                // Last item — default 30s duration
                items[i] = TranscriptItem(text: items[i].text, start: items[i].start, duration: 30)
            }
        }
        
        return Transcript(items: items, type: "text/plain")
    }
    
    // MARK: - HTML Parser
    
    /// Strips HTML markup, preserving paragraph boundaries as blank lines, then parses
    /// as plain text.
    ///
    /// Entities are decoded *after* tags are stripped. Decoding first would turn a
    /// literal `&lt;p&gt;` into `<p>` and then strip it as if it were real markup.
    nonisolated func parseHTML(_ content: String) -> Transcript {
        var result = content

        // Drop non-content elements wholesale. Stripping only their tags leaves the
        // <title>/CSS/JS *text* behind, which then reads as transcript body.
        for tag in ["head", "script", "style"] {
            result = Self.replacingMatches(
                in: result,
                pattern: "<\(tag)\\b[^>]*>.*?</\(tag)>",
                with: "",
                options: [.caseInsensitive, .dotMatchesLineSeparators]
            )
        }

        // Block-level closes become segment boundaries; <br> becomes a line break.
        result = Self.replacingMatches(in: result, pattern: "</(?:p|div|li|h[1-6])>", with: "\n\n", options: .caseInsensitive)
        result = Self.replacingMatches(in: result, pattern: "<br\\s*/?>", with: "\n", options: .caseInsensitive)
        result = Self.replacingMatches(in: result, pattern: "<[^>]+>", with: "", options: [])

        let parsed = parsePlainText(Self.decodingHTMLEntities(result))
        // Preserve the HTML type marker
        return Transcript(items: parsed.items, type: "text/html")
    }

    // MARK: - Markdown Parser

    /// Strips Markdown syntax and parses the remainder as plain text.
    ///
    /// Deliberately not a full Markdown parser — transcripts only ever use a thin
    /// slice of it (headings, emphasis, links), and the timestamps are what matter.
    nonisolated func parseMarkdown(_ content: String) -> Transcript {
        var result = content
        // Links and images: [text](url) -> text. Before emphasis, since link text may carry it.
        result = Self.replacingMatches(in: result, pattern: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: [])
        // Fenced code blocks: drop the fences, keep the contents.
        result = Self.replacingMatches(in: result, pattern: "```[a-zA-Z0-9]*", with: "", options: [])
        // Headings and blockquote markers at line start.
        result = Self.replacingMatches(in: result, pattern: "^[ \\t]{0,3}#{1,6}[ \\t]*", with: "", options: .anchorsMatchLines)
        result = Self.replacingMatches(in: result, pattern: "^[ \\t]{0,3}>[ \\t]?", with: "", options: .anchorsMatchLines)
        // Emphasis. Paired-delimiter patterns so snake_case words survive.
        for pattern in [#"\*\*\*([^*]+)\*\*\*"#, #"\*\*([^*]+)\*\*"#, #"\*([^*\n]+)\*"#,
                        "___([^_]+)___", "__([^_]+)__", "_([^_\n]+)_"] {
            result = Self.replacingMatches(in: result, pattern: pattern, with: "$1", options: [])
        }
        result = result.replacingOccurrences(of: "`", with: "")

        let parsed = parsePlainText(result)
        return Transcript(items: parsed.items, type: TranscriptFormat.markdown.rawValue)
    }

    // MARK: - RTF Parser

    /// Decodes RTF to plain text via the system text importer, then parses it.
    ///
    /// Safe off the main thread: the RTF importer is the Cocoa text system, not the
    /// WebKit-backed HTML importer that Apple restricts to the main thread.
    nonisolated func parseRTF(_ content: String) -> Transcript {
        let rtfType = TranscriptFormat.rtf.rawValue
        guard let data = content.data(using: .utf8) else { return Transcript(items: [], type: rtfType) }
        let options: [NSAttributedString.DocumentReadingOptionKey: Any] = [
            .documentType: NSAttributedString.DocumentType.rtf
        ]
        guard let decoded = try? NSAttributedString(data: data, options: options, documentAttributes: nil) else {
            logger.error("Failed to decode RTF transcript")
            return Transcript(items: [], type: rtfType)
        }
        let parsed = parsePlainText(decoded.string)
        return Transcript(items: parsed.items, type: rtfType)
    }

    // MARK: - Text Helpers

    /// CRLF and lone CR become LF. The line-based parsers split on newlines, and `CharacterSet.newlines`
    /// counts the CR and the LF of one CRLF as two separators, which leaves an empty "line" between
    /// every two real ones: a cue's text loop then stops at the empty string and stores no text. The
    /// plain-text parser's blank-line split is `"\n\n"`, which a CRLF paragraph break never matches.
    nonisolated static func normalizingLineEndings(_ string: String) -> String {
        // Bytes, not Characters: Swift reads a CRLF as one Character that is not "\r".
        guard string.utf8.contains(13) else { return string }
        return string.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    nonisolated private static func replacingMatches(
        in string: String, pattern: String, with template: String,
        options: NSRegularExpression.Options
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return string }
        return regex.stringByReplacingMatches(
            in: string, range: NSRange(string.startIndex..., in: string), withTemplate: template
        )
    }

    /// Decodes named and numeric HTML entities.
    ///
    /// `&amp;` is decoded last: doing it first turns `&amp;lt;` into `&lt;` and then
    /// into `<`, corrupting text that legitimately shows escaped markup.
    nonisolated static func decodingHTMLEntities(_ string: String) -> String {
        var result = string
        let named: [(String, String)] = [
            ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&nbsp;", " "),
            ("&hellip;", "\u{2026}"), ("&mdash;", "\u{2014}"), ("&ndash;", "\u{2013}"),
            ("&lsquo;", "\u{2018}"), ("&rsquo;", "\u{2019}"),
            ("&ldquo;", "\u{201C}"), ("&rdquo;", "\u{201D}")
        ]
        for (entity, replacement) in named {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        result = decodingNumericEntities(result)
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }

    /// Decodes `&#8217;` and `&#x2014;` style entities. Malformed ones are left alone.
    nonisolated private static func decodingNumericEntities(_ string: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "&#([xX]?)([0-9a-fA-F]+);") else { return string }
        let source = string as NSString
        let matches = regex.matches(in: string, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return string }

        var result = ""
        var cursor = 0
        for match in matches {
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let isHex = !source.substring(with: match.range(at: 1)).isEmpty
            let digits = source.substring(with: match.range(at: 2))
            if let code = UInt32(digits, radix: isHex ? 16 : 10), let scalar = Unicode.Scalar(code) {
                result.append(Character(scalar))
            } else {
                result += source.substring(with: match.range)
            }
            cursor = match.range.location + match.range.length
        }
        result += source.substring(from: cursor)
        return result
    }
    
    /// A JSON segment's `speaker` as a name: trimmed, and nil unless it is a string with something left in it.
    private nonisolated static func speakerName(_ value: Any?) -> String? {
        guard let name = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name
    }

    private nonisolated func parseJSON(_ content: String) -> Transcript {
        guard let data = content.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let segments = json["segments"] as? [[String: Any]] else {
            return Transcript(items: [], type: "application/json")
        }
        
        let items = segments.compactMap { seg -> TranscriptItem? in
            guard let body = seg["body"] as? String,
                  let start = seg["startTime"] as? Double,
                  let end = seg["endTime"] as? Double else { return nil }
            return TranscriptItem(text: body, start: start, duration: end - start, speaker: Self.speakerName(seg["speaker"]))
        }
        return Transcript(items: items, type: "application/json")
    }
    
    private nonisolated func parseSRT(_ content: String) -> Transcript {
        var items: [TranscriptItem] = []
        let lines = Self.normalizingLineEndings(content).components(separatedBy: .newlines)
        var i = 0
        while i < lines.count {
            if Int(lines[i]) != nil { i += 1; continue }
            if lines[i].contains("-->") {
                let parts = lines[i].components(separatedBy: "-->")
                let start = parseTimestamp(parts[0].trimmingCharacters(in: .whitespaces))
                // The end time is the first token: cue coordinates (`X1:100 X2:200 …`) may follow it, as `parseVTT` reads.
                let end = parseTimestamp(parts[1].split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "")
                i += 1
                var text = ""
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    text += (text.isEmpty ? "" : "\n") + lines[i]
                    i += 1
                }
                items.append(TranscriptItem(text: text, start: start, duration: end - start))
            } else {
                i += 1
            }
        }
        return Transcript(items: items, type: "application/srt")
    }
    
    /// A WebVTT cue's speaker and display text, as the web's `parseVTT` reads them (`transcriptParse.ts`): the speaker is the first
    /// `<v Name>` or `<v.class Name>` voice tag (case-insensitive, trimmed, blank read as none), and the text is the cue with every
    /// `<...>` tag removed, then trimmed.
    ///
    /// Web-parity limits, kept on purpose so the two platforms read a file the same way: a cue with several voices is attributed to the
    /// first speaker, a `<rt>` reading is joined onto its base text, and an unescaped `<` swallows the text up to the next `>`. Change
    /// them on the web and here together.
    nonisolated static func vttVoice(in text: String) -> (speaker: String?, text: String) {
        var speaker: String?
        if let match = text.range(of: #"<v(?:\.[^\s>]*)?\s+([^>]+)>"#, options: [.regularExpression, .caseInsensitive]) {
            let tag = String(text[match])
            if let nameStart = tag.firstIndex(where: { $0.isWhitespace }) {
                let name = tag[nameStart...].dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
                speaker = name.isEmpty ? nil : name
            }
        }
        let stripped = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return (speaker, stripped.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private nonisolated func parseVTT(_ content: String) -> Transcript {
        var items: [TranscriptItem] = []
        let lines = Self.normalizingLineEndings(content).components(separatedBy: .newlines)
        var i = 0
        while i < lines.count {
            if lines[i] == "WEBVTT" || lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                i += 1; continue
            }
            if lines[i].contains("-->") {
                let parts = lines[i].components(separatedBy: "-->")
                let start = parseTimestamp(parts[0].trimmingCharacters(in: .whitespaces))
                // Cue settings follow the end time after any whitespace (a space or a tab), as the web splits on `/\s/`.
                let endStr = parts[1].split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
                let end = parseTimestamp(endStr)
                i += 1
                var text = ""
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    text += (text.isEmpty ? "" : "\n") + lines[i]
                    i += 1
                }
                let voice = Self.vttVoice(in: text)
                // A cue that was only markup has no line to show.
                if !voice.text.isEmpty {
                    items.append(TranscriptItem(text: voice.text, start: start, duration: end - start, speaker: voice.speaker))
                }
            } else {
                i += 1
            }
        }
        return Transcript(items: items, type: "text/vtt")
    }
    
    private nonisolated func parseTimestamp(_ ts: String) -> TimeInterval {
        let cleaned = ts.replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.components(separatedBy: ":")
        switch parts.count {
        case 3:
            let h = Double(parts[0]) ?? 0
            let m = Double(parts[1]) ?? 0
            let s = Double(parts[2]) ?? 0
            return h * 3600 + m * 60 + s
        case 2:
            let m = Double(parts[0]) ?? 0
            let s = Double(parts[1]) ?? 0
            return m * 60 + s
        default:
            return 0
        }
    }
    
    /// The directory of the temporary directory that holds Ultra's transcript copies, and nothing else.
    private static var ultraDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ultra-transcripts", isDirectory: true)
    }

    /// The transcript in the disk copy `file`, remembered in memory, when it exists and is younger than `lifetime` (any age for
    /// `immutable`).
    private func diskHit(_ file: URL, url: String, type: String?, immutable: Bool, lifetime: TimeInterval) -> Transcript? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modDate = attrs[.modificationDate] as? Date,
              immutable || now().timeIntervalSince(modDate) < lifetime,
              let content = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let transcript = parseContentDirect(content, url: url, type: type)
        remember(transcript, for: url, fetchedAt: modDate)
        return transcript
    }

    /// Moves the copy of Ultra's `url` that an earlier build wrote beside the publishers' (the old name, in the temporary directory
    /// itself) to `destination` in `ultraDirectory`. True when it moved. Nothing there, false; a move that fails is logged and false,
    /// and the read goes to the network as before. Called only for an `immutable` read that missed in the directory.
    private func adoptEarlierBuildsCopy(of url: String, into destination: URL) -> Bool {
        let earlier = getCacheFile(for: url, immutable: false)
        guard FileManager.default.fileExists(atPath: earlier.path) else { return false }
        do {
            try FileManager.default.createDirectory(at: Self.ultraDirectory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: earlier, to: destination)
            logger.notice("⟦ULTRA⟧ moved an earlier build's Ultra transcript copy into its directory")
            return true
        } catch {
            logger.error("⟦ULTRA⟧ an earlier build's Ultra transcript copy was not moved: \(error.localizedDescription)")
            return false
        }
    }

    /// The disk copy for `url`: in `ultraDirectory` when it is Ultra's (`immutable`), else beside the publishers' in the temporary directory.
    private func getCacheFile(for url: String, immutable: Bool = false) -> URL {
        let hash = SHA256.hash(data: Data(url.utf8)).compactMap { String(format: "%02x", $0) }.joined()
        let directory = immutable ? Self.ultraDirectory : FileManager.default.temporaryDirectory
        return directory.appendingPathComponent("transcript_\(hash).cache")
    }
}
