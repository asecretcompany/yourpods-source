import Foundation
import os
import CryptoKit

/// Fetches and caches Podcasting 2.0 chapters from external JSON URLs.
actor ChapterService {
    static let shared = ChapterService()
    private let logger = Logger(subsystem: "com.yourpods", category: "ChapterService")
    
    private var memoryCache: [String: (chapters: [Chapter], fetchedAt: Date)] = [:]
    /// Ultra's chapters by URL. The URL is a content hash, so an entry never goes stale and has no timestamp.
    private var ultraMemo: [String: [Chapter]] = [:]
    private let session: URLSession
    private let now: @Sendable () -> Date
    /// How long a publisher's saved chapters are used before they are fetched again (Settings › Advanced › Cache Duration). Read once
    /// per fetch. Ultra's chapters never expire and never read it.
    private let lifetimeSource: OSAllocatedUnfairLock<@Sendable () -> TimeInterval>
    /// How long a chapters URL that answered 2xx with something other than a chapters file is not asked again. A captive portal or a
    /// misconfigured server answers the same way for minutes, and each item visit and empty retry would otherwise ask once more.
    static let notChaptersRetryInterval: TimeInterval = 10 * 60
    /// When each publisher URL that last answered 2xx with something other than a chapters file may be asked again. Memory only:
    /// never written to disk, and it never replaces a saved copy.
    private var notChaptersUntil: [String: Date] = [:]

    init(session: URLSession = .shared, now: @escaping @Sendable () -> Date = { Date() },
         lifetime: @escaping @Sendable () -> TimeInterval = { FeedCacheLifetime.defaultSeconds }) {
        self.session = session
        self.now = now
        self.lifetimeSource = OSAllocatedUnfairLock(initialState: lifetime)
    }

    /// Points the saved copies' lifetime at `lifetime`, read once per fetch: the app's Settings, at launch (`YourPodsApp.init`).
    nonisolated func setLifetime(_ lifetime: @escaping @Sendable () -> TimeInterval) {
        lifetimeSource.withLock { $0 = lifetime }
    }
    
    /// Fetches all chapters, trying URL first, then inline JSON, then description parsing.
    func fetchAllChapters(chaptersUrl: String?, chaptersJSON: String? = nil, description: String?) async -> [Chapter] {
        if let url = chaptersUrl, !url.isEmpty {
            let fetched = await fetchChapters(url: url)
            if !fetched.isEmpty {
                return fetched
            }
        }
        
        // Podlove inline chapters (serialized as JSON from RSS)
        if let json = chaptersJSON, !json.isEmpty {
            let inline = Self.parseInlineChaptersJSON(json)
            if !inline.isEmpty {
                return inline
            }
        }
        
        if let text = description, !text.isEmpty {
            return Self.parseChaptersFromDescription(text)
        }
        
        return []
    }
    
    /// Decode inline Podlove chapters from a persisted JSON string.
    /// The JSON format matches what `mapParsedEpisodeMetadata` encodes:
    /// `[{"startTime": 0.0, "title": "Intro", "img": null, "url": null}, ...]`
    static func parseInlineChaptersJSON(_ json: String) -> [Chapter] {
        struct InlineChapterData: Codable {
            let startTime: Double
            let title: String
            let img: String?
            let url: String?
        }
        
        guard let data = json.data(using: .utf8),
              let items = try? JSONDecoder().decode([InlineChapterData].self, from: data) else {
            return []
        }
        
        return items.map { Chapter(startTime: $0.startTime, title: $0.title, img: $0.img, url: $0.url) }
            .sorted { $0.startTime < $1.startTime }
    }
    
    /// Fetch chapters from a Podcasting 2.0 chapters JSON URL.
    ///
    /// A saved copy younger than the lifetime (Settings › Advanced › Cache Duration) is served without a request. An older one is
    /// fetched again, and a good answer replaces it, including a chapters file with no chapters in it. When that fetch fails (no
    /// network, a non-2xx answer, a body that is not a chapters file, such as a captive portal's page) the saved copy is served at
    /// any age, so chapters stay available offline; it is not stamped fresh, so the next read asks again, except after a 2xx answer
    /// that is not a chapters file: that URL is not asked again for `notChaptersRetryInterval`.
    func fetchChapters(url: String) async -> [Chapter] {
        let lifetime = lifetimeSource.withLock { $0 }()

        // 1. Memory cache
        if let cached = memoryCache[url], now().timeIntervalSince(cached.fetchedAt) < lifetime {
            return cached.chapters
        }
        
        // 2. Disk cache: dated by its file, so a copy read back from disk is no younger than when it was fetched.
        let cacheFile = getCacheFile(for: url)
        let savedAt = (try? FileManager.default.attributesOfItem(atPath: cacheFile.path))?[.modificationDate] as? Date
        if let savedAt, now().timeIntervalSince(savedAt) < lifetime,
           let data = try? Data(contentsOf: cacheFile) {
            let chapters = parseChaptersJSON(data)
            memoryCache[url] = (chapters, savedAt)
            return chapters
        }
        
        // 3. A URL that answered with something other than a chapters file moments ago is not asked again yet.
        if let until = notChaptersUntil[url] {
            if now() < until {
                logger.debug("Skipped chapters fetch for \(url): not a chapters file moments ago")
                return savedChapters(at: cacheFile, for: url)
            }
            notChaptersUntil[url] = nil
        }

        // 4. Network fetch
        guard let requestUrl = URL(string: url) else { return [] }
        
        do {
            var uaRequest = URLRequest(url: requestUrl)
            uaRequest.applyYourPodsUserAgent()
            let (data, response) = try await session.data(for: uaRequest)
            // An error page is not a chapters file. Cached, a 503 hid the chapters for a
            // day after the server recovered.
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                logger.error("Not caching chapters from \(url): HTTP \(http.statusCode)")
                return savedChapters(at: cacheFile, for: url)
            }
            // A captive portal answers 200 with its own page. Saved, it would replace the chapters with nothing.
            guard Self.isChaptersFile(data) else {
                logger.error("Not caching chapters from \(url): not a chapters file")
                notChaptersUntil[url] = now().addingTimeInterval(Self.notChaptersRetryInterval)
                return savedChapters(at: cacheFile, for: url)
            }
            // Atomic, because the saved copy is served at any age when a refetch fails, and a half-written one must never be.
            try? data.write(to: cacheFile, options: .atomic)
            
            let chapters = parseChaptersJSON(data)
            memoryCache[url] = (chapters, now())
            return chapters
        } catch {
            // A cancellation is the reader leaving, not a failure: nothing to report, and no saved copy for a reader who is gone.
            if TranscriptService.isCancellation(error) {
                logger.debug("Chapters fetch cancelled: \(url)")
            } else {
                logger.error("Failed to fetch chapters from \(url): \(error.localizedDescription)")
                return savedChapters(at: cacheFile, for: url)
            }
            return []
        }
    }

    /// The saved copy of a publisher's chapters at any age, for a fetch that failed; `[]` when there is none.
    private func savedChapters(at cacheFile: URL, for url: String) -> [Chapter] {
        guard let data = try? Data(contentsOf: cacheFile) else { return [] }
        logger.notice("Serving the saved chapters for \(url): the fetch failed")
        return parseChaptersJSON(data)
    }

    /// Whether `data` is a chapters file: a JSON object with a `chapters` array, empty or not.
    private static func isChaptersFile(_ data: Data) -> Bool {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["chapters"] is [Any]
    }
    
    /// Fetch Ultra's chapters from the JSON file behind `url`.
    ///
    /// The URL is a content hash, so the file never changes: a copy in memory or on disk is
    /// served at any age, and only a miss goes to the network. Nothing is cached unless it is the file: a non-2xx
    /// answer, or a 200 that is not a JSON object with a `chapters` array (a captive portal's page), yields `[]` and
    /// is refetched next time, because a cached copy would never leave. A file whose rows are all dropped is still
    /// the file and is cached. This never touches the publisher's chapters (`memoryCache`) or their persistence.
    func fetchUltraChapters(url: String) async -> [Chapter] {
        if let memo = ultraMemo[url] { return memo }

        let cacheFile = getCacheFile(for: url)
        if let data = try? Data(contentsOf: cacheFile), let chapters = parseUltraChaptersJSON(data) {
            ultraMemo[url] = chapters
            return chapters
        }

        guard let requestUrl = URL(string: url) else {
            logger.debug("Skipped Ultra chapters: not a URL: \(url)")
            return []
        }
        do {
            var uaRequest = URLRequest(url: requestUrl)
            uaRequest.applyYourPodsUserAgent()
            let (data, response) = try await session.data(for: uaRequest)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                logger.error("Not caching Ultra chapters from \(url): HTTP \(http.statusCode)")
                return []
            }
            guard let chapters = parseUltraChaptersJSON(data) else {
                logger.error("Not caching Ultra chapters from \(url): not a chapters file")
                return []
            }
            // Atomic, because the file is read at any age and a half-written one must never be mistaken for it.
            try? data.write(to: cacheFile, options: .atomic)
            ultraMemo[url] = chapters
            return chapters
        } catch {
            if TranscriptService.isCancellation(error) {
                logger.debug("Ultra chapters fetch cancelled: \(url)")
            } else {
                logger.error("Failed to fetch Ultra chapters from \(url): \(error.localizedDescription)")
            }
            return []
        }
    }

    /// Parse Ultra's chapters file, or nil when `data` is not that file (a JSON object with a `chapters` array).
    /// The file is model output, so a row is kept only with a finite `startTime` of 0 or more (a JSON number, never a
    /// boolean or text) and a title that is text with something in it. A row whose `toc` is the JSON boolean `false`
    /// is dropped, as the web's `ultraFiles.ts` does (`c.toc !== false`), so a hidden chapter is
    /// never listed. Any other `toc` keeps the row. The rest of the row (`img`, `url`, `endTime`) is never read.
    /// Rows are ordered by time, equal times in declared order.
    private func parseUltraChaptersJSON(_ data: Data) -> [Chapter]? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rows = json["chapters"] as? [Any] else {
            return nil
        }
        let kept = rows.compactMap { row -> Chapter? in
            guard let dict = row as? [String: Any],
                  let number = dict["startTime"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0,
                  (dict["toc"] as? NSNumber).map({ CFGetTypeID($0) == CFBooleanGetTypeID() && !$0.boolValue }) != true,
                  let rawTitle = dict["title"] as? String else { return nil }
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            return Chapter(startTime: number.doubleValue, title: title)
        }
        if kept.count < rows.count {
            logger.debug("Ultra chapters: kept \(kept.count) of \(rows.count) rows")
        }
        // `sort` is not documented as stable, so the declared position breaks a tie.
        return kept.enumerated()
            .sorted { $0.element.startTime != $1.element.startTime ? $0.element.startTime < $1.element.startTime : $0.offset < $1.offset }
            .map(\.element)
    }

    private func parseChaptersJSON(_ data: Data) -> [Chapter] {
        do {
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let chaptersArray = json["chapters"] as? [[String: Any]] else {
                return []
            }
            
            return chaptersArray.compactMap { dict -> Chapter? in
                guard let startTime = dict["startTime"] as? Double else { return nil }
                return Chapter(
                    startTime: startTime,
                    title: (dict["title"] as? String) ?? "",
                    img: dict["img"] as? String,
                    url: dict["url"] as? String
                )
            }.sorted { $0.startTime < $1.startTime }
        } catch {
            logger.error("Error parsing chapters JSON: \(error.localizedDescription)")
            return []
        }
    }
    
    private func getCacheFile(for url: String) -> URL {
        let hash = SHA256.hash(data: Data(url.utf8)).compactMap { String(format: "%02x", $0) }.joined()
        let tempDir = FileManager.default.temporaryDirectory
        return tempDir.appendingPathComponent("chapters_\(hash).json")
    }
    
    
    // MARK: - Description-based Chapter Parsing
    
    /// Extract chapters from timestamp patterns embedded in an episode description.
    ///
    /// Supports a wide range of formats podcasters use in show notes:
    ///
    /// **Delimiter styles:**
    ///   - `(00:00) Title`        — parenthesized
    ///   - `[00:00] Title`        — bracketed (Tim Ferriss Show)
    ///   - `00:00 Title`          — bare timestamp
    ///
    /// **Separator styles:**
    ///   - `00:00 - Title`        — dash
    ///   - `00:00 — Title`        — em-dash
    ///   - `00:00: Title`         — colon
    ///   - `00:00 | Title`        — pipe
    ///
    /// **List-prefix styles:**
    ///   - `• 00:00 Title`        — bullet
    ///   - `- 00:00 Title`        — dash list marker
    ///   - `* 00:00 Title`        — asterisk list marker
    ///   - `1. 00:00 Title`       — numbered list
    ///
    /// **Combinations:**
    ///   - `• [00:00] - Title`    — prefix + delimiter + separator
    ///   - `1. (1:02:30) Title`   — numbered + paren + HH:MM:SS
    ///
    /// Returns an empty array if fewer than 2 timestamps are found (a single timestamp isn't useful as chapters).
    static func parseChaptersFromDescription(_ description: String) -> [Chapter] {
        // Strip HTML tags — convert block elements to newlines first, then remove remaining tags
        let cleaned = description
            .replacingOccurrences(of: "<br[^>]*>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "</p>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "</div>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "</li>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
        
        // Match timestamps in various formats:
        //   Optional list prefix: bullet (•·), dash, asterisk, or numbered (1. / 2))
        //   Optional delimiters:  ( ) or [ ]
        //   Timestamp:            HH:MM:SS or MM:SS
        //   Optional separator:   - – — : |
        //   Title:                rest of the line
        let pattern = #"(?:^|\n)\s*(?:[-•·*]\s+|\d+[.)]\s+)?[\[\(]?(\d{1,2}:\d{2}:\d{2}|\d{1,2}:\d{2})[\]\)]?\s*[-–—:|]?\s*(.+?)(?:\n|$)"#
        
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else {
            return []
        }
        
        let nsString = cleaned as NSString
        let matches = regex.matches(in: cleaned, range: NSRange(location: 0, length: nsString.length))
        
        let chapters: [Chapter] = matches.compactMap { match in
            guard match.numberOfRanges >= 3 else { return nil }
            
            let timestampStr = nsString.substring(with: match.range(at: 1))
            let title = nsString.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
            
            // Skip URLs and non-chapter lines
            guard !title.hasPrefix("http"), !title.isEmpty else { return nil }
            
            let seconds = parseTimestamp(timestampStr)
            return Chapter(startTime: seconds, title: title, img: nil, url: nil)
        }
        
        // Need at least 2 timestamps to be useful as chapters
        return chapters.count >= 2 ? chapters : []
    }
    
    /// Convert "HH:MM:SS" or "MM:SS" to total seconds
    private static func parseTimestamp(_ str: String) -> Double {
        let parts = str.split(separator: ":").compactMap { Int($0) }
        switch parts.count {
        case 3: return Double(parts[0] * 3600 + parts[1] * 60 + parts[2])
        case 2: return Double(parts[0] * 60 + parts[1])
        default: return 0
        }
    }
    
    func clearCache() {
        memoryCache.removeAll()
        ultraMemo.removeAll()
    }

    /// Forgets Ultra's chapters held in memory, and nothing else: the publishers' chapters in memory stay. What a sign-out drops
    /// (`UltraDeviceState`); the copies on disk are not Ultra-only (they share `chapters_<hash>.json` with the publishers').
    func clearUltraMemo() {
        ultraMemo.removeAll()
    }
}
