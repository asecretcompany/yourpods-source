// YourPods/YourPods/Services/Import/ImportCandidate.swift
import Foundation

/// Where a candidate came from.
enum ImportOrigin: Sendable, Equatable {
    case file(name: String)
    case link
    case shortcut
}

/// A link the app recognises but cannot import.
enum UnsupportedLinkKind: Sendable, Equatable, Hashable {
    case spotify
    case shortLink
}

/// Why a show can't be added. It is also the error a feed check fails with.
enum ImportProblem: Error, Sendable, Equatable, Hashable {
    case needsPassword
    case unreachable
    case notFound
    case notAPodcast
    case unsupportedLink(UnsupportedLinkKind)

    /// Maps a fetch failure to the problem the user sees. `httpStatus` overrides the
    /// status carried by an `RSSError.httpError`.
    static func classify(_ error: Error, httpStatus: Int? = nil) -> ImportProblem {
        if let status = httpStatus ?? status(of: error) {
            switch status {
            case 401, 403: return .needsPassword
            case 429: return .unreachable       // rate limited: worth trying again
            case 400..<500: return .notFound    // 404, 410 and every other 4xx: the address is wrong
            default: return .unreachable        // 5xx and anything else: worth trying again
            }
        }
        if let rss = error as? RSSError {
            switch rss {
            case .authRequired: return .needsPassword
            case .invalidURL: return .notFound
            case .parseFailed, .emptyFeed: return .notAPodcast
            case .httpError: return .unreachable    // handled by the status branch above
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cannotFindHost, .dnsLookupFailed, .badURL, .unsupportedURL: return .notFound
            case .userAuthenticationRequired: return .needsPassword
            default: return .unreachable
            }
        }
        return .unreachable
    }

    private static func status(of error: Error) -> Int? {
        if let rss = error as? RSSError, case .httpError(let code) = rss { return code }
        return nil
    }
}

/// One show an import found: the common currency between the readers, the resolver and the importer.
struct ImportCandidate: Identifiable, Sendable, Equatable {
    let id: UUID
    /// After trimming, scheme mapping and credential removal.
    var feedURL: String?
    /// From an Apple or Overcast link; resolved by `AppleShowResolver`.
    var appleID: Int?
    var title: String?
    var publisher: String?
    var artworkURL: String?
    /// Innermost folder name.
    var folder: String?
    /// From the `yourpods:` namespace in our own exports.
    var settings: PodcastSettings?
    var credentials: FeedCredentials?
    var origin: ImportOrigin
    /// Set by a reader when the input can't become a feed.
    var problem: ImportProblem?

    init(id: UUID = UUID(), feedURL: String? = nil, appleID: Int? = nil, title: String? = nil,
         publisher: String? = nil, artworkURL: String? = nil, folder: String? = nil,
         settings: PodcastSettings? = nil, credentials: FeedCredentials? = nil,
         origin: ImportOrigin, problem: ImportProblem? = nil) {
        self.id = id
        self.feedURL = feedURL
        self.appleID = appleID
        self.title = title
        self.publisher = publisher
        self.artworkURL = artworkURL
        self.folder = folder
        self.settings = settings
        self.credentials = credentials
        self.origin = origin
        self.problem = problem
    }

    /// What a row shows before its feed arrives: the name from the file or Apple, else the address.
    var displayTitle: String {
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return title }
        if let feedURL { return feedURL }
        if let appleID { return "id\(appleID)" }
        return ""
    }
}
