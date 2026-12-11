// YourPods/YourPods/Services/Import/AppleShowResolver.swift
import Foundation
import os

/// One show in Apple's catalog, as its public lookup describes it.
struct AppleShow: Sendable, Equatable {
    let id: Int
    let feedUrl: String?
    let collectionName: String?
    let artistName: String?
    let artworkUrl600: String?
}

/// What Apple's lookup said about one show ID.
enum AppleShowResolution: Sendable, Equatable {
    /// Apple has an addable feed address for it.
    case found(AppleShow)
    /// Apple answered without an address. The entry is Apple's when Apple returned one (it keeps the row's name for
    /// Search, P18); nil when Apple's answer left the ID out (delisted, region-locked).
    case notFound(AppleShow?)
    /// The request failed: offline, timed out, or not a 2xx. Try Again can help.
    case unreachable
}

protocol AppleShowResolving: Sendable {
    func resolve(_ ids: [Int]) async -> [Int: AppleShowResolution]
}

/// Apple show IDs to feed addresses through `itunes.apple.com/lookup`. Only the IDs are sent: never a
/// feed address, never a listener's library. Apple is the only lookup in this release; the Podcast Index fallback
/// through our server is 26.10.1 work (P5).
final class AppleShowResolver: AppleShowResolving {
    static let chunkSize = 100
    private static let logger = Logger(subsystem: "com.yourpods", category: "import")
    /// Ephemeral unless a caller hands one in: `URLSession.shared` keeps cookies and a cache between requests, and anything
    /// Apple set there could link one lookup to the next.
    let session: URLSession

    init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
    }

    func resolve(_ ids: [Int]) async -> [Int: AppleShowResolution] {
        await resolve(ids, country: nil)
    }

    /// Discovery uses the chart’s storefront. Import keeps its existing country-independent request.
    func resolve(_ ids: [Int], country: String?) async -> [Int: AppleShowResolution] {
        var seen: Set<Int> = []
        let unique = ids.filter { $0 > 0 && seen.insert($0).inserted }
        var resolved: [Int: AppleShowResolution] = [:]
        for start in stride(from: 0, to: unique.count, by: Self.chunkSize) {
            let chunk = Array(unique[start..<min(start + Self.chunkSize, unique.count)])
            guard let shows = await lookup(chunk, country: country) else {
                for id in chunk { resolved[id] = .unreachable }
                continue
            }
            for id in chunk {
                if let show = shows[id], let feed = show.feedUrl.flatMap(FeedAddress.normalize)?.address,
                   FeedAddress.isAddable(feed) {
                    resolved[id] = .found(AppleShow(id: id, feedUrl: feed, collectionName: show.collectionName,
                                                    artistName: show.artistName, artworkUrl600: show.artworkUrl600))
                } else {
                    resolved[id] = .notFound(shows[id])
                }
            }
        }
        return resolved
    }

    /// One lookup of at most 100 IDs. Nil when the request failed.
    private func lookup(_ ids: [Int], country: String?) async -> [Int: AppleShow]? {
        var components = URLComponents(string: "https://itunes.apple.com/lookup")
        components?.queryItems = [
            URLQueryItem(name: "id", value: ids.map(String.init).joined(separator: ",")),
            URLQueryItem(name: "entity", value: "podcast"),
        ]
        if let country {
            components?.queryItems?.append(URLQueryItem(name: "country", value: country))
        }
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: RSSService.requestTimeout)
        request.applyYourPodsUserAgent()
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                Self.logger.error("Apple lookup answered a non-2xx for \(ids.count) show(s)")
                return nil
            }
            let decoded = try JSONDecoder().decode(LookupResponse.self, from: data)
            var shows: [Int: AppleShow] = [:]
            for entry in decoded.results {
                guard let id = entry.collectionId else { continue }
                shows[id] = AppleShow(id: id, feedUrl: entry.feedUrl, collectionName: entry.collectionName,
                                      artistName: entry.artistName, artworkUrl600: entry.artworkUrl600)
            }
            return shows
        } catch {
            Self.logger.error("Apple lookup failed for \(ids.count) show(s): \(error.localizedDescription)")
            return nil
        }
    }

    private struct LookupResponse: Decodable {
        let results: [Entry]

        struct Entry: Decodable {
            let collectionId: Int?
            let feedUrl: String?
            let collectionName: String?
            let artistName: String?
            let artworkUrl600: String?

            private enum CodingKeys: String, CodingKey {
                case collectionId, feedUrl, collectionName, artistName, artworkUrl600
            }

            // A bad row must not discard the other shows in a batched lookup.
            init(from decoder: Decoder) throws {
                let fields = try? decoder.container(keyedBy: CodingKeys.self)
                collectionId = try? fields?.decode(Int.self, forKey: .collectionId)
                feedUrl = try? fields?.decode(String.self, forKey: .feedUrl)
                collectionName = try? fields?.decode(String.self, forKey: .collectionName)
                artistName = try? fields?.decode(String.self, forKey: .artistName)
                artworkUrl600 = try? fields?.decode(String.self, forKey: .artworkUrl600)
            }
        }
    }
}
