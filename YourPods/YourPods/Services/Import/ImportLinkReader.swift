// YourPods/YourPods/Services/Import/ImportLinkReader.swift
import Foundation

/// Turns pasted text, or the Shortcut's list, into candidates. Pure.
enum ImportLinkReader {
    private enum Link: Equatable {
        case apple(Int)
        case feed(FeedAddress.Normalized)
        /// The kind, and the address without any `user:password@`: what the row is named, never the raw token.
        case unsupported(UnsupportedLinkKind, address: String)
        case ignored
    }

    private static let trimmed = CharacterSet(charactersIn: "<>()[]\"',.")

    static func read(_ text: String, origin: ImportOrigin) -> [ImportCandidate] {
        let data = Data(text.utf8)
        if ImportFileReader.looksLikeOPML(data) {
            return ImportCandidate.candidates(from: OPMLReader.read(data), origin: origin)
        }
        var seenApple: Set<Int> = []
        var seenFeeds: Set<String> = []
        var candidates: [ImportCandidate] = []
        for token in text.split(whereSeparator: { $0.isWhitespace }) {
            let link = token.trimmingCharacters(in: trimmed)
            switch classify(link) {
            case .apple(let id):
                if seenApple.insert(id).inserted {
                    candidates.append(ImportCandidate(appleID: id, origin: origin))
                }
            case .feed(let normalized):
                if seenFeeds.insert(normalized.address).inserted {
                    candidates.append(ImportCandidate(
                        feedURL: normalized.address, credentials: normalized.credentials, origin: origin,
                        problem: FeedAddress.isAddable(normalized.address) ? nil : .notFound))
                }
            case .unsupported(let kind, let address):
                candidates.append(ImportCandidate(title: address, origin: origin, problem: .unsupportedLink(kind)))
            case .ignored:
                continue
            }
        }
        return candidates
    }

    private static func classify(_ link: String) -> Link {
        guard let normalized = FeedAddress.normalize(link) else { return .ignored }
        let lower = normalized.address.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://"),
              let components = URLComponents(string: normalized.address),
              let rawHost = components.host?.lowercased(), !rawHost.isEmpty else { return .ignored }
        let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        let path = components.path
        switch host {
        case "podcasts.apple.com", "itunes.apple.com":
            return appleID(in: path, matching: /\/id(\d+)/).map(Link.apple) ?? .ignored
        case "overcast.fm":
            if let id = appleID(in: path, matching: /^\/itunes(\d+)/) { return .apple(id) }
            return path.hasPrefix("/+") ? .unsupported(.shortLink, address: normalized.address) : .ignored
        case "open.spotify.com":
            return path.hasPrefix("/show/") || path.hasPrefix("/episode/") ? .unsupported(.spotify, address: normalized.address) : .ignored
        case "pca.st", "castro.fm":
            return .unsupported(.shortLink, address: normalized.address)
        default:
            return .feed(normalized)
        }
    }

    private static func appleID(in path: String, matching pattern: Regex<(Substring, Substring)>) -> Int? {
        guard let match = path.firstMatch(of: pattern), let id = Int(match.output.1), id > 0 else { return nil }
        return id
    }
}
