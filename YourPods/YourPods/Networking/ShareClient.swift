import Foundation
import os

enum ShareKind: String, Sendable { case episode, podcast }

struct ShareCreatePayload: Sendable {
    let kind: ShareKind
    let podcastUrl: String
    let episodeUrl: String?
    let episodeGuid: String?
    let startSec: Int?
    /// An Ultra moment or topic id (`ultra-moment:…` / `ultra-topic:…`). Only the Bearer request carries it.
    var clipId: String? = nil
    /// Asks that the link's page also show the episode's Ultra results (the Enhanced share
    /// bullet). Only the Bearer request carries it, and only the Enhanced share item sets it, so no other share spends a slot.
    var enhanced: Bool = false
}

/// What the share route answered, read defensively: every enhanced field is optional, and an absent one is unknown, never
/// `false`. An old server, or a share that did not ask, answers with `shareUrl` alone or with `enhanced: false`.
struct ShareCreateAnswer: Sendable, Equatable {
    let url: URL
    /// Whether the page will show the Ultra section. Nil when the answer has no `enhanced` boolean.
    let enhanced: Bool?
    /// Why an asked-for enhanced share went out plain: `limit_reached`, `not_unlocked`, `not_ready`, `not_ultra`, or a word this
    /// build does not know. Nil when absent or not a string.
    let enhancedReason: String?
    /// The episodes the account can still enhance this allowance period, after this request. Nil when absent or not a number.
    let enhancedLeft: Int?
}

enum ShareClientError: Error, Equatable, Sendable {
    case appCheckInvalid     // 401 — retry-able after token refresh
    case appNotAllowed       // 403 — not retry-able
    case rejected(Int)       // other non-2xx (400/429/5xx)
    /// 400 `{"error":"private_feed"}`: the server judged the feed private or paid. Not retry-able on any path.
    case privateFeed
    case badResponse
}

/// Creates share links; a protocol so callers can inject a fake.
protocol ShareCreating: Sendable {
    func createShare(_ payload: ShareCreatePayload, token: String) async throws -> URL
    /// Authenticated variant for Pro users — sends Bearer token instead of App Check.
    func createShareAuthenticated(_ payload: ShareCreatePayload, bearerToken: String) async throws -> URL
    /// The Enhanced share item's create: Bearer only (a request with the App Check header has no user, so it is never enhanced),
    /// and the whole answer, so the caller can tell the sharer whether the link went out plain.
    func createEnhancedShare(_ payload: ShareCreatePayload, bearerToken: String) async throws -> ShareCreateAnswer
}

extension ShareCreating {
    func createShareAuthenticated(_ payload: ShareCreatePayload, bearerToken: String) async throws -> URL {
        throw ShareClientError.badResponse
    }

    func createEnhancedShare(_ payload: ShareCreatePayload, bearerToken: String) async throws -> ShareCreateAnswer {
        throw ShareClientError.badResponse
    }
}

struct ShareClient: ShareCreating {
    private static let createURL = URL(string: "https://sync.yourpods.app/api/yourpods/share/create")
    private let session: URLSession
    private static let logger = Logger(subsystem: "com.yourpods", category: "share")

    /// The share endpoint. The literal above is a valid URL, so this never throws today; if it ever stops being
    /// one, the share fails with a logged `badResponse` instead of trapping.
    private static func createEndpoint() throws -> URL {
        guard let url = createURL else {
            logger.error("Share create endpoint is not a valid URL")
            throw ShareClientError.badResponse
        }
        return url
    }

    init(session: URLSession = .shared) { self.session = session }

    /// Pure, testable request builder.
    static func makeCreateRequest(token: String, payload: ShareCreatePayload) throws -> URLRequest {
        var req = URLRequest(url: try createEndpoint())
        req.httpMethod = "POST"
        req.applyYourPodsUserAgent()
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(token, forHTTPHeaderField: "X-Firebase-AppCheck")
        let body: [String: Any] = [
            "kind": payload.kind.rawValue,
            "podcastUrl": payload.podcastUrl,
            "episodeUrl": payload.episodeUrl ?? "",
            "episodeGuid": payload.episodeGuid ?? "",
            "startSec": payload.startSec ?? 0,
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return req
    }

    /// Pure, testable request builder — Bearer auth variant for Pro users.
    /// Uses `Authorization: Bearer` instead of `X-Firebase-AppCheck`.
    /// IMPORTANT: Must NOT set `X-Firebase-AppCheck` — the server middleware
    /// checks that header first and would route Pro users to the 5/day cap.
    static func makeCreateRequestAuthenticated(bearerToken: String, payload: ShareCreatePayload) throws -> URLRequest {
        var req = URLRequest(url: try createEndpoint())
        req.httpMethod = "POST"
        req.applyYourPodsUserAgent()
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        var body: [String: Any] = [
            "kind": payload.kind.rawValue,
            "podcastUrl": payload.podcastUrl,
            "episodeUrl": payload.episodeUrl ?? "",
            "episodeGuid": payload.episodeGuid ?? "",
            "startSec": payload.startSec ?? 0,
        ]
        // Only this request names a clip: the route refuses one that also carries the App Check header.
        if let clipId = payload.clipId { body["clipId"] = clipId }
        // Only the Enhanced share item asks, and only on this request: the App Check one has no user, so it is never enhanced.
        if payload.enhanced { body["enhanced"] = true }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return req
    }

    func createShare(_ payload: ShareCreatePayload, token: String) async throws -> URL {
        let (data, response) = try await session.data(for: Self.makeCreateRequest(token: token, payload: payload))
        return try Self.parseCreateResponse(data: data, response: response)
    }

    func createShareAuthenticated(_ payload: ShareCreatePayload, bearerToken: String) async throws -> URL {
        let (data, response) = try await session.data(for: Self.makeCreateRequestAuthenticated(bearerToken: bearerToken, payload: payload))
        return try Self.parseCreateResponse(data: data, response: response)
    }

    func createEnhancedShare(_ payload: ShareCreatePayload, bearerToken: String) async throws -> ShareCreateAnswer {
        let (data, response) = try await session.data(for: Self.makeCreateRequestAuthenticated(bearerToken: bearerToken, payload: payload))
        let url = try Self.parseCreateResponse(data: data, response: response)
        return Self.answer(url: url, data: data)
    }

    /// The enhanced fields of a created answer, each read on its own: a field that is absent or of the wrong type is nil (absent
    /// is not `false`), `enhanced` counts only as a JSON boolean, and a count below zero reads as none left.
    private static func answer(url: URL, data: Data) -> ShareCreateAnswer {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let enhanced = (object["enhanced"] as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil }
        let left = (object["enhancedLeft"] as? NSNumber).flatMap { number -> Int? in
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let value = number.doubleValue
            guard value.isFinite, abs(value) < 1e9 else { return nil }
            return max(0, Int(value.rounded(.down)))
        }
        return ShareCreateAnswer(url: url, enhanced: enhanced, enhancedReason: object["enhancedReason"] as? String, enhancedLeft: left)
    }

    /// The `error` string of a refusal body (`{"error":"private_feed"}`), or nil when the body has none.
    private static func errorCode(in data: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
    }

    private static func parseCreateResponse(data: Data, response: URLResponse) throws -> URL {
        guard let http = response as? HTTPURLResponse else { throw ShareClientError.badResponse }
        switch http.statusCode {
        case 200...299:
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let urlString = obj["shareUrl"] as? String, let url = URL(string: urlString)
            else { throw ShareClientError.badResponse }
            return url
        case 400 where errorCode(in: data) == "private_feed": throw ShareClientError.privateFeed
        case 401: throw ShareClientError.appCheckInvalid
        case 403: throw ShareClientError.appNotAllowed
        default:  throw ShareClientError.rejected(http.statusCode)
        }
    }
}
