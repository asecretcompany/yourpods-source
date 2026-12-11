import Foundation
import os

/// Apple's public show rankings. The chart carries show IDs; the directory lookup supplies the RSS URLs.
actor AppleTopShows {
    struct Chart: Sendable {
        let market: String
        let shows: [PodcastSearchResult]
    }

    static let shared: AppleTopShows = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForResource = 15
        return AppleTopShows(session: URLSession(configuration: configuration))
    }()

    private static let logger = Logger(subsystem: "com.yourpods", category: "TopShows")
    private static let fallbackMarket = "us"
    private static let chartSize = 25

    private let session: URLSession
    private let resolver: AppleShowResolver
    private struct Load {
        let id = UUID()
        let task: Task<Chart, Error>
        var consumers = 0
    }

    private var charts: [String: Chart] = [:]
    private var loads: [String: Load] = [:]

    init(session: URLSession) {
        self.session = session
        self.resolver = AppleShowResolver(session: session)
    }

    func load(region: String?) async throws -> Chart {
        try Task.checkCancellation()
        let market = Self.marketCode(region)
        if let chart = charts[market] { return chart }

        // The two surfaces share a load until the last visible consumer leaves.
        var load = loads[market] ?? Load(task: Task { try await fetchChart(market: market) })
        load.consumers += 1
        loads[market] = load
        let id = load.id
        let task = load.task
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            Task { await self.cancelConsumer(market: market, id: id) }
        }
        if loads[market]?.id == id {
            loads[market] = nil
            if case .success(let chart) = result { charts[market] = chart }
        }
        try Task.checkCancellation()
        return try result.get()
    }

    private func cancelConsumer(market: String, id: UUID) {
        guard var load = loads[market], load.id == id else { return }
        load.consumers -= 1
        if load.consumers == 0 {
            loads[market] = nil
            load.task.cancel()
        } else {
            loads[market] = load
        }
    }

    private func fetchChart(market requestedMarket: String) async throws -> Chart {
        let market: String
        let entries: [Entry]
        do {
            entries = try await fetchEntries(market: requestedMarket)
            market = requestedMarket
        } catch where requestedMarket != Self.fallbackMarket {
            try Task.checkCancellation()
            market = Self.fallbackMarket
            entries = try await fetchEntries(market: market)
        }

        var seenIDs = Set<Int>()
        let ranked = entries.prefix(Self.chartSize).compactMap { entry -> (id: Int, entry: Entry)? in
            guard let id = entry.id, id > 0, seenIDs.insert(id).inserted else { return nil }
            return (id, entry)
        }
        try Task.checkCancellation()
        let resolutions = await resolver.resolve(ranked.map(\.id), country: market)
        try Task.checkCancellation()
        if !ranked.isEmpty && resolutions.values.allSatisfy({ $0 == .unreachable }) {
            throw URLError(.badServerResponse)
        }

        var seenFeeds = Set<String>()
        let shows = ranked.compactMap { row -> PodcastSearchResult? in
            guard case .found(let show)? = resolutions[row.id],
                  let feed = show.feedUrl,
                  let title = row.entry.name ?? show.collectionName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, seenFeeds.insert(feed).inserted else { return nil }
            return PodcastSearchResult(title: title, feedUrl: feed,
                                       artworkUrl: Self.appleArtwork(show.artworkUrl600) ?? Self.appleArtwork(row.entry.artworkUrl100),
                                       author: row.entry.artistName ?? show.artistName,
                                       genre: nil, description: nil, websiteUrl: nil)
        }
        Self.logger.info("Loaded \(shows.count) Top Shows for \(market, privacy: .public)")
        return Chart(market: market, shows: shows)
    }

    private func fetchEntries(market: String) async throws -> [Entry] {
        let address = "https://rss.marketingtools.apple.com/api/v2/\(market)/podcasts/top/\(Self.chartSize)/podcasts.json"
        guard let url = URL(string: address) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.applyYourPodsUserAgent()
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(Response.self, from: data).feed.results
    }

    private static func marketCode(_ region: String?) -> String {
        guard let code = region?.lowercased(), code.utf8.count == 2,
              code.utf8.allSatisfy({ (97...122).contains($0) }) else { return fallbackMarket }
        return code
    }

    private static func appleArtwork(_ address: String?) -> String? {
        guard let address, let url = URL(string: address), url.scheme == "https",
              let host = url.host, host == "mzstatic.com" || host.hasSuffix(".mzstatic.com") else { return nil }
        return address
    }

    private struct Response: Decodable {
        struct Feed: Decodable { let results: [Entry] }
        let feed: Feed
    }

    private struct Entry: Decodable {
        let id: Int?
        let name: String?
        let artistName: String?
        let artworkUrl100: String?

        private enum CodingKeys: String, CodingKey { case id, name, artistName, artworkUrl100 }

        init(from decoder: Decoder) throws {
            let fields = try? decoder.container(keyedBy: CodingKeys.self)
            id = (try? fields?.decode(String.self, forKey: .id)).flatMap { Int($0) }
            let trimmedName = (try? fields?.decode(String.self, forKey: .name))?.trimmingCharacters(in: .whitespacesAndNewlines)
            name = trimmedName?.isEmpty == false ? trimmedName : nil
            artistName = try? fields?.decode(String.self, forKey: .artistName)
            artworkUrl100 = try? fields?.decode(String.self, forKey: .artworkUrl100)
        }
    }
}
