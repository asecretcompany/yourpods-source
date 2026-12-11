import Foundation
import os

private let ultraPrivacyLogger = Logger(subsystem: "com.yourpods", category: "ultra")

/// The ten Ultra routes (the done mark; the showcase list), and the ratings route (`UltraVoteAPI`).
///
/// A protocol so `UltraStore` is tested against a fake actor. It is written beside the conformance, with
/// identical labels, and `UltraClientWireTests` calls every method through `any UltraAPI`. Callers pass the
/// feed URL already trimmed for the wire (`UltraFeedKey.wireValue(_:)`); the client does not re-trim.
protocol UltraAPI: Actor {
    /// `POST /api/yourpods/ultra/episodes`. `Retry-After` is carried in the answer.
    func unlock(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer
    /// `GET /api/yourpods/ultra/episodes?feedUrl=`
    func feedEpisodes(feedUrl: String) async throws -> UltraFeedEpisodes
    /// `GET /api/yourpods/ultra/episode?feedUrl=&guid=` and/or `&enclosureUrl=`; nil on `404 not_unlocked`.
    func episode(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer?
    /// `GET /api/yourpods/ultra/requests?limit=`. `Retry-After` is carried in the answer.
    func requests(limit: Int) async throws -> UltraRequestsAnswer
    /// `GET /api/yourpods/ultra/credits`
    func credits() async throws -> UltraCredits
    /// `GET /api/yourpods/ultra/follows`
    func follows() async throws -> [UltraFollow]
    /// `PUT /api/yourpods/ultra/follows`
    func follow(feedUrl: String) async throws -> UltraFollow
    /// `DELETE /api/yourpods/ultra/follows?feedUrl=`; the server's `removed` (false: nothing to remove).
    func unfollow(feedUrl: String) async throws -> Bool
    /// `POST /api/yourpods/ultra/clips/played` (topic form). `momentId` or `topicId` by the id's
    /// prefix; `clientUpdatedAt` is `at` as RFC 3339 UTC without fractional seconds. 204 → returns.
    func clipPlayed(clipId: String, at: Date) async throws
    /// `GET /api/yourpods/ultra/showcase`: the feeds the server shows ready Ultra results for to every
    /// YourPods account, with or without Ultra.
    func showcase() async throws -> [UltraShowcaseFeed]
}

/// `POST` / `DELETE /api/yourpods/ultra/feedback`. A protocol of its own, so the drain is tested against a fake
/// and only the clients that can take a vote conform.
protocol UltraVoteAPI: Actor {
    /// A vote with a rating is POSTed whole; one without is the dated clear, a DELETE whose keys ride the query. Answers the vote
    /// the server now holds for that target, which the caller adopts as it is.
    func submitVote(_ vote: UltraVote) async throws -> UltraFeedbackVote
}

/// `GET /account/ultra`, read for the in-app purchase. A protocol so the offer model can be tested against a fake.
protocol UltraAccountAPI: Sendable {
    /// What the account may buy or holds. The route sits under `/account`, not `/api/yourpods/ultra`.
    func accountUltra() async throws -> AccountUltraOffer
    /// `DELETE /account/ultra/history`: removes what the server holds that ties the account to Ultra episodes.
    /// Open to every tier, a lapsed account included. A `5xx` means nothing was removed.
    func deleteUltraHistory() async throws -> UltraHistoryPurgeAnswer
}

extension UltraAccountAPI {
    /// A stand-in that offers no purge (previews and fakes that only read the offer). The two real clients, `YourPodsProClient` and
    /// `UltraAccountClient`, implement the call.
    func deleteUltraHistory() async throws -> UltraHistoryPurgeAnswer {
        throw URLError(.unsupportedURL)
    }
}

extension YourPodsProClient: UltraAccountAPI {

    /// Sent through `ultraRequest` as `credits()` is, so it carries the same User-Agent and Bearer token and fails the same way.
    func accountUltra() async throws -> AccountUltraOffer {
        let (data, _) = try await ultraRequest(method: "GET", path: "/account/ultra")
        return try JSONDecoder().decode(AccountUltraOffer.self, from: data)
    }

    /// `DELETE /account/ultra/history`, no body. A `5xx` (or any failure) throws: nothing was removed, and the call may be sent again.
    func deleteUltraHistory() async throws -> UltraHistoryPurgeAnswer {
        let (data, _) = try await ultraRequest(method: "DELETE", path: "/account/ultra/history")
        return try JSONDecoder().decode(UltraHistoryPurgeAnswer.self, from: data)
    }
}

extension YourPodsProClient: UltraVoteAPI {

    /// The episode is addressed by its guid, else by its audio address, never both (the web keys a vote the same way). The stamp is
    /// the tap's time as whole-second RFC 3339, made here as `clipPlayed` makes its own: the server truncates a fraction, and
    /// `camelCaseEncoder()` would write one (when the listener tapped, not when this was sent). Both answers are the vote now
    /// stored, `{target:{kind}, rating?, comment?, clientUpdatedAt}`.
    func submitVote(_ vote: UltraVote) async throws -> UltraFeedbackVote {
        let target = vote.target
        let guid = Self.nonEmpty(target.guid)
        let enclosureUrl = guid == nil ? Self.nonEmpty(target.enclosureUrl) : nil
        let stamp = EpisodeAction.isoWithTZ.string(from: vote.updatedAt)
        let data: Data
        if let rating = vote.rating {
            let body = try Self.camelCaseEncoder().encode(
                UltraFeedbackBody(feedUrl: target.feedUrl, guid: guid, enclosureUrl: enclosureUrl, generation: target.generation,
                                  target: .init(kind: target.kind), rating: rating.rawValue,
                                  comment: vote.comment.flatMap(UltraVote.cleanedComment),
                                  locale: Self.feedbackLanguage(vote.locale),
                                  shownLanguage: Self.feedbackLanguage(vote.shownLanguage),
                                  clientUpdatedAt: stamp))
            (data, _) = try await ultraRequest(method: "POST", path: "/api/yourpods/ultra/feedback", body: body)
        } else {
            // A clear has no body: the keys ride the query, bare and camelCase (`kind`, never `target[kind]`).
            let query = try Self.ultraQuery([("feedUrl", target.feedUrl), ("guid", guid), ("enclosureUrl", enclosureUrl),
                                             ("generation", String(target.generation)), ("kind", target.kind.rawValue),
                                             ("clientUpdatedAt", stamp)])
            (data, _) = try await ultraRequest(method: "DELETE", path: "/api/yourpods/ultra/feedback?\(query)")
        }
        return try JSONDecoder().decode(UltraFeedbackVote.self, from: data)
    }
}

extension YourPodsProClient: UltraAPI {

    /// The listener's private and paid feeds never leave the device for Ultra. The feed read, the episode read,
    /// the unlock and the follow refuse one here with the server's own refusal (`400 private_feed`), before any request, whichever
    /// path asked. The unfollow is not refused: switching off must reach the server, which already holds that follow.
    private static func refusePrivate(feedUrl: String, enclosureUrl: String? = nil) throws {
        guard UltraFeedPrivacy.isPrivateFeed(feedUrl) || UltraFeedPrivacy.isPrivateAddress(enclosureUrl) else { return }
        ultraPrivacyLogger.info("⟦ULTRA⟧ a private or paid feed: refused on the device, nothing sent")
        throw UltraRefusal(status: 400, reason: "private_feed")
    }

    func unlock(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer {
        try Self.refusePrivate(feedUrl: feedUrl, enclosureUrl: enclosureUrl)
        // `camelCaseEncoder()`: these routes decode camelCase. A nil `guid` or `enclosureUrl` is omitted.
        let body = try Self.camelCaseEncoder().encode(
            UltraUnlockBody(feedUrl: feedUrl, guid: Self.nonEmpty(guid), enclosureUrl: enclosureUrl))
        let (data, http) = try await ultraRequest(method: "POST", path: "/api/yourpods/ultra/episodes", body: body)
        return try Self.episodeAnswer(data, http)
    }

    func feedEpisodes(feedUrl: String) async throws -> UltraFeedEpisodes {
        try Self.refusePrivate(feedUrl: feedUrl)
        let query = try Self.ultraQuery([("feedUrl", feedUrl)])
        let (data, _) = try await ultraRequest(method: "GET", path: "/api/yourpods/ultra/episodes?\(query)")
        return try JSONDecoder().decode(UltraFeedEpisodes.self, from: data)
    }

    func episode(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer? {
        try Self.refusePrivate(feedUrl: feedUrl, enclosureUrl: enclosureUrl)
        let query = try Self.ultraQuery([("feedUrl", feedUrl), ("guid", Self.nonEmpty(guid)), ("enclosureUrl", enclosureUrl)])
        do {
            let (data, http) = try await ultraRequest(method: "GET", path: "/api/yourpods/ultra/episode?\(query)")
            return try Self.episodeAnswer(data, http)
        } catch let refusal as UltraRefusal where refusal.status == 404 && refusal.reason == "not_unlocked" {
            return nil
        }
    }

    func requests(limit: Int) async throws -> UltraRequestsAnswer {
        let (data, http) = try await ultraRequest(method: "GET", path: "/api/yourpods/ultra/requests?limit=\(limit)")
        var answer = try JSONDecoder().decode(UltraRequestsAnswer.self, from: data)
        answer.retryAfterSec = Self.retryAfterSec(http)
        return answer
    }

    func credits() async throws -> UltraCredits {
        let (data, _) = try await ultraRequest(method: "GET", path: "/api/yourpods/ultra/credits")
        return try JSONDecoder().decode(UltraCredits.self, from: data)
    }

    func follows() async throws -> [UltraFollow] {
        let (data, _) = try await ultraRequest(method: "GET", path: "/api/yourpods/ultra/follows")
        // `UltraFollowsAnswer` decodes lossily: a bad element is dropped, never the list.
        return try JSONDecoder().decode(UltraFollowsAnswer.self, from: data).follows
    }

    func follow(feedUrl: String) async throws -> UltraFollow {
        try Self.refusePrivate(feedUrl: feedUrl)
        let body = try Self.camelCaseEncoder().encode(UltraFollowBody(feedUrl: feedUrl))
        let (data, _) = try await ultraRequest(method: "PUT", path: "/api/yourpods/ultra/follows", body: body)
        return try JSONDecoder().decode(UltraFollow.self, from: data)
    }

    func unfollow(feedUrl: String) async throws -> Bool {
        let query = try Self.ultraQuery([("feedUrl", feedUrl)])
        let (data, _) = try await ultraRequest(method: "DELETE", path: "/api/yourpods/ultra/follows?\(query)")
        return try JSONDecoder().decode(UltraRemovedEnvelope.self, from: data).removed
    }

    /// A moment's id goes as `momentId`, a topic's (`ultra-topic:` prefix) as `topicId`; an id with neither prefix goes as
    /// `momentId`, and the server refuses a malformed one with a 4xx the outbox drops. `clientUpdatedAt` is a string made here,
    /// not a `Date` through `camelCaseEncoder()`, whose fractional seconds the fixture's whole-second RFC 3339 form does not
    /// have (when the end was reached, not when this was sent). The answer is a bare 204.
    func clipPlayed(clipId: String, at: Date) async throws {
        let isTopic = clipId.hasPrefix(QueueItem.ultraTopicIdPrefix)
        let body = try Self.camelCaseEncoder().encode(
            UltraClipPlayedBody(momentId: isTopic ? nil : clipId,
                                topicId: isTopic ? clipId : nil,
                                clientUpdatedAt: EpisodeAction.isoWithTZ.string(from: at)))
        _ = try await ultraRequest(method: "POST", path: "/api/yourpods/ultra/clips/played", body: body)
    }

    func showcase() async throws -> [UltraShowcaseFeed] {
        let (data, _) = try await ultraRequest(method: "GET", path: "/api/yourpods/ultra/showcase")
        // `UltraShowcaseAnswer` decodes lossily: a bad element is dropped, never the list.
        return try JSONDecoder().decode(UltraShowcaseAnswer.self, from: data).feeds
    }

    // MARK: - Helpers

    private static func episodeAnswer(_ data: Data, _ http: HTTPURLResponse) throws -> UltraEpisodeAnswer {
        UltraEpisodeAnswer(state: try JSONDecoder().decode(UltraEpisodeState.self, from: data),
                           retryAfterSec: retryAfterSec(http))
    }

    /// A guid goes on the wire only when it has characters.
    private static func nonEmpty(_ guid: String?) -> String? {
        guard let guid, !guid.isEmpty else { return nil }
        return guid
    }

    /// A language tag as the server takes it: up to 35 UTF-8 bytes and no U+0000. Anything else would be a
    /// `400 feedback_invalid` that costs the vote, so it is left out, as an empty one is.
    private static func feedbackLanguage(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, !raw.unicodeScalars.contains("\u{0}"), raw.utf8.count <= 35 else { return nil }
        return raw
    }

    /// `name=value&…` over the pairs whose value is non-nil, each value through `encodedQueryValue(_:)`.
    /// A value that cannot be encoded throws `.invalidURL`.
    private static func ultraQuery(_ pairs: [(name: String, value: String?)]) throws -> String {
        try pairs.compactMap { pair -> String? in
            guard let value = pair.value else { return nil }
            guard let encoded = encodedQueryValue(value) else { throw YourPodsProError.invalidURL }
            return "\(pair.name)=\(encoded)"
        }.joined(separator: "&")
    }

    /// `Retry-After` as whole seconds: digits only (RFC 9110 delta-seconds), so an absent, empty, signed,
    /// fractional or HTTP-date value is nil. Read from the response, never from a body.
    static func retryAfterSec(_ http: HTTPURLResponse) -> Int? {
        guard let raw = http.value(forHTTPHeaderField: "Retry-After")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        return Int(raw)
    }
}

// MARK: - Request bodies and envelopes

private struct UltraUnlockBody: Encodable {
    let feedUrl: String
    let guid: String?
    let enclosureUrl: String?
}

private struct UltraFollowBody: Encodable {
    let feedUrl: String
}

/// `POST /ultra/clips/played`: one of `momentId` and `topicId` (the other is omitted, not null), and the time.
private struct UltraClipPlayedBody: Encodable {
    let momentId: String?
    let topicId: String?
    let clientUpdatedAt: String
}

/// `POST /ultra/feedback`: one of `guid` and `enclosureUrl`, the section as `target.kind`, and every optional omitted, not null.
/// `generation` stays an integer, as the fixture writes it.
private struct UltraFeedbackBody: Encodable {
    struct Target: Encodable {
        let kind: UltraRatingKind
    }

    let feedUrl: String
    let guid: String?
    let enclosureUrl: String?
    let generation: Int
    let target: Target
    let rating: String
    let comment: String?
    let locale: String?
    let shownLanguage: String?
    let clientUpdatedAt: String
}

/// `DELETE /ultra/follows` answer: `{"removed": true|false}`.
private struct UltraRemovedEnvelope: Decodable {
    let removed: Bool
}
