import Foundation
import OSLog

/// The two files the app may download from yourpods.app.
enum AnnouncementFile: String, CaseIterable, Sendable {
    case whatsNew = "whats-new"
    case news
}

/// Where What's New and News are fetched from and how the request looks.
///
/// The only file that names the URLs, so `OwnHostCallSiteGuardTests` lists it as a request to our host. Every request it builds is
/// gated by `AnnouncementFetchPolicy.mayFetch`, asked by `AnnouncementStore.refreshIfDue()` before each refresh;
/// `AnnouncementStoreTests.test_wheneverTheIsolationNoteShows_andOptInIsOff_refreshMakesNoRequest` pins that no request is made
/// wherever the Get Started isolation note shows and the opt-in is off.
///
/// The request carries nothing that identifies the listener or the build: a plain GET of a public file, no query, no cookies, no
/// credentials, no `Authorization` even when signed in, no conditional headers, and the frozen third-party User-Agent. The server
/// still sees the IP address, that User-Agent, the language in the path (repeated in `Accept-Language`) and the time. URLSession
/// adds its own `Accept` and `Accept-Encoding` below the request, as it does for every request the app makes.
enum AnnouncementRequests {
    /// The largest body accepted. These files are a few kilobytes; anything larger is refused like any other bad answer, and the
    /// production transport stops the download once it is passed (`URLSessionAnnouncementTransport`).
    static let maximumBodyBytes = 256 * 1024

    /// The site's root; each file sits at `<root><segment>/<file>.json`, English with no segment.
    private static let siteRoot = "https://yourpods.app/"

    /// The site's path segment for an app language: `de` → `de-de`; `fr`, `it`, `es`, `nl` as themselves; nil (English) for English
    /// and for any language the site does not publish. Only the language part of `code` counts (`fr-CA` is `fr`), compared
    /// case-insensitively.
    static func segment(forLanguage code: String) -> String? {
        let language = code.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        switch language {
        case "de": return "de-de"
        case "fr", "it", "es", "nl": return language
        default: return nil
        }
    }

    /// The address of `file` for the app language `languageCode`.
    static func url(for file: AnnouncementFile, languageCode: String) -> URL? {
        url(for: file, segment: segment(forLanguage: languageCode))
    }

    /// Whether `response` came from exactly `requested`: https, host `yourpods.app`, the default port and the same path. A redirect
    /// is refused by the session (`AnnouncementRedirectRefusal`); this checks the answer as well, whatever delivered it.
    static func isAnswer(_ response: URLResponse, to requested: URL) -> Bool {
        guard let final = response.url,
              let parts = URLComponents(url: final, resolvingAgainstBaseURL: false),
              let asked = URLComponents(url: requested, resolvingAgainstBaseURL: false) else { return false }
        return parts.scheme?.lowercased() == "https" && parts.host?.lowercased() == AnnouncementLinkPolicy.webHost
            && (parts.port == nil || parts.port == 443) && parts.user == nil && parts.password == nil && parts.path == asked.path
    }

    static func url(for file: AnnouncementFile, segment: String?) -> URL? {
        URL(string: siteRoot + (segment.map { "\($0)/" } ?? "") + file.rawValue + ".json")
    }

    /// The one language a site segment's files are in: `en` for English (no segment), `de` for `de-de`, otherwise the segment.
    static func language(ofSegment segment: String?) -> String {
        guard let segment else { return "en" }
        return segment.split(separator: "-").first.map(String.init) ?? segment
    }

    /// A plain GET of `url` whose only headers are `User-Agent` and `Accept-Language`.
    ///
    /// The User-Agent is `HTTPUserAgent.thirdParty`, the string frozen at 1.0, deliberately not `HTTPUserAgent.forURL`, which gives
    /// yourpods.app the versioned first-party string: this request must not reveal which build is asking. `Accept-Language` is the
    /// single language of the file asked for (`language(ofSegment:)`), set so that URLSession does not add the device's whole
    /// preferred-language list: the header says nothing the path does not.
    static func request(for url: URL, segment: String?) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(HTTPUserAgent.thirdParty, forHTTPHeaderField: "User-Agent")
        request.setValue(language(ofSegment: segment), forHTTPHeaderField: "Accept-Language")
        return request
    }

    /// A dedicated ephemeral session configuration: no cookie storage, no credential storage, no URL cache, no session-wide headers.
    /// Never the app's shared sessions or the sync clients, so nothing attaches a token.
    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpAdditionalHeaders = nil
        configuration.timeoutIntervalForRequest = 30
        // The whole exchange, not just the gap between packets: an answer trickled in byte by byte cannot keep a refresh running
        // (and the next ones waiting on it) for the default seven days.
        configuration.timeoutIntervalForResource = 60
        return configuration
    }

    /// The language the app runs in (its first resolved localization), as the translation disclosure reads it; never
    /// `Locale.preferredLanguages`, which can name a language the app does not ship.
    static var appLanguageCode: String {
        TranslationDisclosurePolicy.resolvedLocalization()
    }
}

/// The production session's delegate: it refuses every redirect, to any host or path, by completing it with nil, so the 3xx itself
/// is the answer (not a 200, so a failure like any other, with the usual back-off). The app allows arbitrary loads, so a followed
/// redirect could otherwise reach any host, even over http. Stateless, so Sendable.
final class AnnouncementRedirectRefusal: NSObject, URLSessionTaskDelegate, Sendable {
    private static let logger = Logger(subsystem: "com.yourpods", category: "announcements")

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        Self.logger.notice("⟦ANNOUNCE⟧ a redirect (HTTP \(response.statusCode, privacy: .public)) was refused")
        completionHandler(nil)
    }
}

/// What the fetcher sends requests through. `URLSessionAnnouncementTransport` in the app; tests record the requests.
protocol AnnouncementTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

/// A body over `AnnouncementRequests.maximumBodyBytes`: the download was stopped. A failure like any other (not a cancellation).
/// Only ever logged (`AnnouncementStore.fetch` writes its own reason), so it carries no description of its own.
struct AnnouncementBodyTooLarge: Error {
    let bytes: Int64
}

/// The production transport: its own session, built from `AnnouncementRequests.sessionConfiguration()`, which refuses redirects.
///
/// The body cap stops the download, not only the answer: an answer declaring a `Content-Length` over the cap is cancelled as soon
/// as its headers arrive, and a body with no length is read as it comes and cancelled once the cap is passed, so a large or endless
/// answer never holds the refresh (or its memory) until the session times out.
struct URLSessionAnnouncementTransport: AnnouncementTransport {
    let session: URLSession

    /// - Parameter configuration: the production one by default; a test adds a `URLProtocol` to it and changes nothing else.
    init(configuration: URLSessionConfiguration = AnnouncementRequests.sessionConfiguration()) {
        session = URLSession(configuration: configuration, delegate: AnnouncementRedirectRefusal(), delegateQueue: nil)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let limit = AnnouncementRequests.maximumBodyBytes
        let (bytes, response) = try await session.bytes(for: request)
        // -1 when the answer declares no length.
        guard response.expectedContentLength <= Int64(limit) else {
            bytes.task.cancel()
            throw AnnouncementBodyTooLarge(bytes: response.expectedContentLength)
        }
        var body = Data()
        for try await byte in bytes {
            body.append(byte)
            if body.count > limit {
                bytes.task.cancel()
                throw AnnouncementBodyTooLarge(bytes: Int64(body.count))
            }
        }
        return (body, response)
    }
}
