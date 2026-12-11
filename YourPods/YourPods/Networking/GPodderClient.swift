import Foundation
import os

/// gPodder-compatible REST API client for Nextcloud gPodder Sync and gpodder.net.
/// Handles subscription management and episode action sync.
actor GPodderClient {
    private let logger = Logger(subsystem: "com.yourpods", category: "GPodderClient")
    
    /// Distinguishes API path construction between Nextcloud and gpodder.net.
    enum ServerFlavor: String {
        /// Nextcloud gPodder Sync app — uses `/index.php/apps/gpoddersync/...` paths.
        case nextcloud
        /// gpodder.net — uses `/api/2/...` paths for subscriptions and episode actions.
        case gpodderNet
    }
    
    let baseUrl: String
    let username: String
    private let password: String
    private let authHeader: String
    private let session: URLSession
    let flavor: ServerFlavor
    
    /// Session cookie from `POST /api/2/auth/{user}/login.json` (nil if not authenticated, if the server doesn't support it, or after the server rejected the cookie: `send` drops it).
    private var sessionCookie: String?
    /// Whether session auth has been attempted and failed (avoids retrying on NC gPodder).
    private var sessionAuthFailed = false
    /// Whether ensureAuthenticated() has completed successfully (login + device registration for gpodder.net).
    private var isSessionReady = false
    /// The deviceId to register during ensureAuthenticated(). Set on first API call.
    private var registeredDeviceId: String?

    /// The profile's own device id, supplied at init.
    ///
    /// Required, and deliberately not defaulted: `ensureAuthenticated()` is reached
    /// from call sites that have no device id of their own to pass (the episode-action
    /// endpoints are not device-scoped), so without this the client had nothing but a
    /// placeholder to register. Making it a parameter every construction site must
    /// answer is the only enumeration that cannot miss one.
    ///
    /// Normalised to nil when blank, so an empty profile id is treated as "none"
    /// rather than registering a device with an empty name.
    private let configuredDeviceId: String?

    /// Last-resort registration id, used only when nothing else is available.
    /// Kept as-is because accounts registered by earlier builds carry it.
    static let fallbackDeviceId = "yourpods-ios"

    init(baseUrl: String, username: String, password: String, deviceId: String, flavor: ServerFlavor = .nextcloud, session: URLSession = .shared) {
        self.baseUrl = URLSanitizer.sanitize(baseUrl)
        self.username = username
        self.password = password
        self.flavor = flavor
        self.session = session
        let trimmedDeviceId = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.configuredDeviceId = trimmedDeviceId.isEmpty ? nil : trimmedDeviceId
        
        let credentials = "\(username):\(password)"
        let data = Data(credentials.utf8)
        self.authHeader = "Basic \(data.base64EncodedString())"
    }
    
    // MARK: - Session Auth (gpodder.net API v2)
    
    /// Ensures the client is ready to make API requests.
    /// For gpodder.net: calls login() for session auth, then registerDevice() to
    /// prevent 404 errors on subscription endpoints.
    /// For Nextcloud: no-op (Basic auth + no device registration needed).
    ///
    /// Session auth runs once per session, and again after the server rejects the
    /// session cookie (`send` drops it). Device registration is tracked
    /// separately, by the id it registered — the two used to share one `isSessionReady`
    /// latch, and that is what made this fail. The episode-action endpoints are not
    /// device-scoped, so they call this with no id; before the client carried the
    /// profile's id they reached here with nothing but a placeholder to register, and
    /// latched. Any launch where playback pushed an action before the first
    /// subscription sync therefore registered `yourpods-ios` and never the profile's
    /// own device — and `/api/2/subscriptions/{user}/{device}.json` 404s for a device
    /// the server has not been told about, so subscriptions stopped syncing for the
    /// rest of that app session.
    func ensureAuthenticated(deviceId: String? = nil) async throws {
        guard flavor == .gpodderNet else { return }

        // Step 1: Establish session auth — once per session (again after the server rejects the cookie).
        if !isSessionReady {
            try await login()
            isSessionReady = true
        }

        // Step 2: Register the device so subscription endpoints don't 404.
        // An id the caller names wins; otherwise the profile's own, captured at init.
        let effectiveDeviceId = deviceId ?? configuredDeviceId ?? Self.fallbackDeviceId
        if deviceId == nil && configuredDeviceId == nil {
            // Never silent: registering the placeholder means the account gains a device
            // that no request is ever scoped to, and the real one is still unregistered.
            logger.warning("No device id available — registering the placeholder \(Self.fallbackDeviceId, privacy: .public). The profile's own id will be registered by the first call that names one.")
        }
        guard registeredDeviceId != effectiveDeviceId else { return }

        // Recorded BEFORE the call so a re-entrant call on this actor — the awaits above
        // are suspension points — cannot register the same device twice. It has to be
        // undone if the call throws, or one timeout or 5xx at launch latches the failure
        // for the life of the client: nothing registers again, and every device-scoped
        // subscription request 404s for the rest of the session. That is the symptom
        // this whole path exists to prevent, reached by another door.
        registeredDeviceId = effectiveDeviceId
        do {
            try await registerDevice(
                deviceId: effectiveDeviceId,
                caption: "YourPods",
                type: "mobile"
            )
        } catch {
            registeredDeviceId = nil
            logger.error("Device registration failed for \(effectiveDeviceId, privacy: .public) — will retry on the next request: \(error.localizedDescription)")
            throw error
        }
    }
    
    /// Attempt session-based auth. Falls back to Basic auth if the server doesn't support it (e.g. NC gPodder).
    func login() async throws {
        guard !sessionAuthFailed else { return } // Don't retry if we already know it fails
        
        let encodedUsername = username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? username
        let url = "\(baseUrl)/api/2/auth/\(encodedUsername)/login.json"
        do {
            let (_, response) = try await performPOSTRaw(url: url, body: ["username": username, "password": password])
            
            // Extract session cookie from Set-Cookie header
            if let httpResponse = response as? HTTPURLResponse,
               let setCookie = httpResponse.value(forHTTPHeaderField: "Set-Cookie") {
                // Extract the session ID cookie (typically "sessionid=..." or similar)
                sessionCookie = setCookie.components(separatedBy: ";").first
                logger.info("Session auth succeeded")
            }
        } catch GPodderError.httpError(let code) where code == 404 || code == 405 {
            // Server doesn't support session auth (NC gPodder) — fall back silently
            sessionAuthFailed = true
            logger.info("Server does not support session auth (\(code)), using Basic auth")
        } catch GPodderError.unauthorized {
            // Credentials are wrong even for session auth
            throw GPodderError.unauthorized
        } catch {
            // Network error or other — fall back to Basic
            sessionAuthFailed = true
            logger.warning("Session auth failed: \(error.localizedDescription). Falling back to Basic.")
        }
    }
    
    /// Logout and invalidate session cookie.
    func logout() async {
        guard sessionCookie != nil else { return }
        let encodedUsername = username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? username
        let url = "\(baseUrl)/api/2/auth/\(encodedUsername)/logout.json"
        do {
            _ = try await performPOSTRaw(url: url, body: nil)
        } catch {
            logger.warning("Logout failed: \(error.localizedDescription)")
        }
        sessionCookie = nil
    }
    
    // MARK: - Subscriptions
    
    func getSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        try await ensureAuthenticated(deviceId: deviceId)
        
        let encodedUsername = username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? username
        let encodedDeviceId = deviceId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? deviceId
        let url: String
        switch flavor {
        case .nextcloud:
            url = "\(baseUrl)/index.php/apps/gpoddersync/subscriptions?since=\(since)"
        case .gpodderNet:
            url = "\(baseUrl)/api/2/subscriptions/\(encodedUsername)/\(encodedDeviceId).json?since=\(since)"
        }
        let data = try await performGET(url: url)
        
        // Server may return a dict with add/remove/timestamp or a flat list (full sync).
        //
        // The timestamp becomes the subscription cursor (persisted as
        // `lastSubscriptionSync_<profileId>`, sent back as `?since=`), so it must only ever
        // come from the server. A client-clock stamp makes the server skip changes this
        // device never received — permanently, since each sync moves the cursor past them.
        // `0` means "re-pull everything": the fail-safe direction, and already what
        // `UserDefaults.integer(forKey:)` yields for "never synced".
        if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let add = (dict["add"] as? [String]) ?? []
            let remove = (dict["remove"] as? [String]) ?? []
            // Shared with EpisodeAction.from() and YourPodsProClient: Int, then the ISO-8601
            // string shapes (a server may send a date rather than an epoch), then 0.
            // parseTimestamp logs both of its own fallbacks, so this branch is diagnosable.
            let timestamp = EpisodeAction.parseTimestamp(dict["timestamp"])
            return SubscriptionDelta(add: add, remove: remove, timestamp: timestamp)
        } else if let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            // Full-sync shapes: no server timestamp exists in the payload, so the cursor
            // cannot advance. Re-pulling the full list next cycle is idempotent —
            // PodcastManager filters it through filterNewSubscriptionUrls().
            let urls = list.compactMap { $0["url"] as? String }
            logger.info("Subscriptions returned a flat dict list (\(urls.count) URL(s)) — no server timestamp in this shape, cursor stays 0 (next sync re-pulls the full list)")
            return SubscriptionDelta(add: urls, remove: [], timestamp: 0)
        } else if let list = try? JSONSerialization.jsonObject(with: data) as? [String] {
            logger.info("Subscriptions returned a flat string list (\(list.count) URL(s)) — no server timestamp in this shape, cursor stays 0 (next sync re-pulls the full list)")
            return SubscriptionDelta(add: list, remove: [], timestamp: 0)
        }
        
        throw GPodderError.invalidResponse
    }
    
    /// Upload subscription changes and parse any `update_urls` from the response.
    func updateSubscriptions(deviceId: String, add: [String] = [], remove: [String] = []) async throws -> [URLRewrite] {
        try await ensureAuthenticated(deviceId: deviceId)
        
        let encodedUsername = username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? username
        let encodedDeviceId = deviceId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? deviceId
        let url: String
        switch flavor {
        case .nextcloud:
            url = "\(baseUrl)/index.php/apps/gpoddersync/subscription_change/create?deviceid=\(encodedDeviceId)"
        case .gpodderNet:
            url = "\(baseUrl)/api/2/subscriptions/\(encodedUsername)/\(encodedDeviceId).json"
        }
        let body: [String: Any] = ["add": add, "remove": remove]
        let responseData = try await performPOST(url: url, body: body)
        return parseUpdateUrls(from: responseData)
    }
    
    /// Get the full subscription list for a device (used for initial sync / re-install recovery).
    func getSubscriptions(deviceId: String) async throws -> [String] {
        // Try OPML first (gpodder.net), fall back to JSON delta with since=0 (NC gPodder)
        let delta = try await getSubscriptionChanges(deviceId: deviceId, since: 0)
        return delta.add
    }
    
    // MARK: - Devices
    
    /// Register or update a device on the server.
    func registerDevice(deviceId: String, caption: String, type: String = "mobile") async throws {
        let encodedUsername = username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? username
        let encodedDeviceId = deviceId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? deviceId
        let url = "\(baseUrl)/api/2/devices/\(encodedUsername)/\(encodedDeviceId).json"
        let body: [String: Any] = ["caption": caption, "type": type]
        do {
            _ = try await performPOST(url: url, body: body)
            logger.info("Registered device: \(deviceId)")
        } catch GPodderError.httpError(let code) where code == 404 {
            // NC gPodder doesn't support device registration — that's fine
            logger.info("Server does not support device registration (404)")
        }
    }
    
    /// List devices registered on the server.
    func listDevices() async throws -> [[String: Any]] {
        let encodedUsername = username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? username
        let url = "\(baseUrl)/api/2/devices/\(encodedUsername).json"
        do {
            let data = try await performGET(url: url)
            return (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
        } catch GPodderError.httpError(let code) where code == 404 {
            // NC gPodder doesn't support device listing
            return []
        }
    }
    
    // MARK: - Episode Actions
    
    /// Upload episode actions and parse any `update_urls` from the response.
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        guard !actions.isEmpty else { return [] }
        try await ensureAuthenticated()
        
        let encodedUsername = username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? username
        let url: String
        switch flavor {
        case .nextcloud:
            url = "\(baseUrl)/index.php/apps/gpoddersync/episode_action/create"
        case .gpodderNet:
            url = "\(baseUrl)/api/2/episodes/\(encodedUsername).json"
        }
        let body = actions.map { $0.toUploadJSON() }
        let jsonData = try JSONSerialization.data(withJSONObject: body)
        let responseData = try await performPOST(url: url, bodyData: jsonData)
        return parseUpdateUrls(from: responseData)
    }
    
    /// Fetch episode actions together with the server's own `timestamp` — the value both
    /// gPodder APIs define as the `since` for the next request.
    ///
    /// That value is the episode-action cursor: `EpisodeActionSyncService` persists it to
    /// `lastEpisodeActionSync_<profileId>` and sends it straight back as `?since=`, and both
    /// flavours genuinely honour it. Deriving it instead from the actions' own timestamps —
    /// which are *client event* times, stamped by whichever device recorded the action — lets
    /// one device with a fast clock push the cursor past rows the server has not sent yet.
    /// The old advancement was monotonic (`max(since, newest)`), so it could never come back:
    /// those rows were skipped on every incremental pull from then on. On a server that
    /// filters `since` against the timestamp the action itself carries, the reverse case bites
    /// too — a device uploading playback it did offline supplies *older* event times, and a
    /// cursor already past them never asks for them.
    ///
    /// Parsing goes through `EpisodeAction.parseTimestamp`, the chain the actions themselves,
    /// `getSubscriptionChanges` and the YourPods Cloud client all use. A bare `as? Int` would
    /// miss the ISO-8601 string shapes — the timezone-less PHP
    /// `format("Y-m-d\TH:i:s")` is real for Nextcloud gpoddersync — and a missed cast falls
    /// straight back to the client-clock advancement this exists to stop.
    ///
    /// `0` — no `timestamp` in the payload, an unparseable one, or the bare-array shape that
    /// carries no wrapper at all — means "re-pull from the beginning": the fail-safe
    /// direction, the same call `getSubscriptionChanges` makes, and what the repo's
    /// "unparseable sorts oldest, never now" rule requires. That cost is not merely "a bit
    /// heavier": a cursor pinned at 0 re-reads full action history every cycle, and a
    /// sustained `since=0` loop is a *recorded* device failure mode — repeated since=0
    /// re-persists were traced to a disk-write blowup that cancelled the cycle before the
    /// cursor could save, starving feed refresh. The trade is still taken, because
    /// losing rows outright is worse than re-reading them and both shipping gPodder backends
    /// always send a `timestamp` — but every branch that pins the cursor now logs, because a
    /// silently-pinned cursor is precisely what that stall looked like from the outside.
    /// `nil` is left to the `SyncClient` default extension, i.e. backends with no cursor
    /// concept at all.
    ///
    /// Two preconditions come with the gPodder contract and this client cannot check either:
    /// that the response is **complete**, and that the returned `timestamp` is a delivery
    /// watermark in the same domain the server filters `since` against. A backend that caps a
    /// newest-first result set breaks the first — the sibling Pro `/playback/recent` *did*
    /// exactly that (`ORDER BY updated_at DESC LIMIT 500`) until a server fix; before it,
    /// advancing to the newest value permanently stranded every row below the cap with no
    /// client-side remedy. It is cited here as the worked example of the hazard, **not** as
    /// current behaviour: that endpoint is now `ORDER BY updated_at ASC` and parks its cursor
    /// on the last row actually delivered, which is what makes an un-looped pull safe there.
    /// A backend that filters on the action's own event time breaks the second, and a server
    /// watermark is *more* exposed there than the old max-event-time cursor was, because it
    /// sits at or above it. Neither shipping gPodder backend is known to cap this endpoint,
    /// though that has not been verified against their source.
    ///
    /// Signature matches the `SyncClient` requirement exactly — no extra or defaulted
    /// parameters, or it would stop witnessing and silently fall back to that default.
    func getEpisodeActionsPage(since: Int) async throws -> EpisodeActionsPage {
        // Don't filter by device — we want actions from ALL devices
        // (other clients, etc.)
        try await ensureAuthenticated()

        let encodedUsername = username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? username
        let url: String
        switch flavor {
        case .nextcloud:
            url = "\(baseUrl)/index.php/apps/gpoddersync/episode_action?since=\(since)"
        case .gpodderNet:
            url = "\(baseUrl)/api/2/episodes/\(encodedUsername).json?since=\(since)"
        }
        let data = try await performGET(url: url)

        let parsed = try JSONSerialization.jsonObject(with: data)

        var list: [[String: Any]] = []
        var serverTimestamp = 0
        if let array = parsed as? [[String: Any]] {
            list = array
            logger.info("Episode actions returned a bare array (\(array.count) action(s)) — no server timestamp in this shape, cursor stays 0 (next sync re-pulls full history)")
        } else if let dict = parsed as? [String: Any] {
            if let actions = dict["actions"] as? [[String: Any]] {
                list = actions
            } else if let dataList = dict["data"] as? [[String: Any]] {
                list = dataList
            } else {
                // Never silent: an envelope we can't read is indistinguishable from a genuinely
                // empty one, and that is how a stalled sync stays invisible. The cursor is still
                // taken from `timestamp` — an envelope carrying a valid watermark and no action
                // key most plausibly means "nothing new", and pinning the cursor at 0 here would
                // buy a permanent full-history loop against a shape no known backend sends.
                logger.warning("Episode actions envelope had neither `actions` nor `data` (keys: \(dict.keys.sorted().joined(separator: ","), privacy: .public)) — no actions read from this response")
            }
            // parseTimestamp logs both of its own fallbacks, so a 0 from here is diagnosable.
            serverTimestamp = EpisodeAction.parseTimestamp(dict["timestamp"])
        } else {
            logger.warning("Episode actions response was neither an array nor an object (\(data.count) bytes) — dropping it, cursor stays 0 (next sync re-pulls full history)")
        }

        return EpisodeActionsPage(
            actions: list.compactMap { EpisodeAction.from(json: $0) },
            serverTimestamp: serverTimestamp
        )
    }

    func getEpisodeActions(since: Int = 0) async throws -> [EpisodeAction] {
        try await getEpisodeActionsPage(since: since).actions
    }
    
    // MARK: - Private HTTP Helpers
    
    private func performGET(url urlString: String) async throws -> Data {
        guard let url = URL(string: urlString) else { throw GPodderError.invalidURL }
        
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.applyYourPodsUserAgent()
        
        return try await send(request).data
    }
    
    @discardableResult
    private func performPOST(url urlString: String, body: Any? = nil, bodyData: Data? = nil) async throws -> Data {
        guard let url = URL(string: urlString) else { throw GPodderError.invalidURL }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.applyYourPodsUserAgent()
        
        if let bodyData {
            request.httpBody = bodyData
        } else if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        
        return try await send(request).data
    }
    
    /// Raw POST that returns both data and response (for session auth cookie extraction).
    private func performPOSTRaw(url urlString: String, body: Any?) async throws -> (Data, URLResponse) {
        guard let url = URL(string: urlString) else { throw GPodderError.invalidURL }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.applyYourPodsUserAgent()
        
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        
        return try await send(request)
    }
    
    /// Authenticates `request`, sends it and validates the response — the one path every
    /// call takes, so the session-expiry recovery below cannot be skipped by a new caller.
    ///
    /// A gpodder.net session cookie can stop being honoured while the client still holds
    /// it (it expires, or the account's password changed). Nothing but `logout()` cleared it, so
    /// every call used to fail with `.unauthorized` until the app restarted: login ran
    /// once per client. A request that carried the cookie and was answered 401/403 now
    /// drops the cookie, marks the session for a fresh login on the next call, and is
    /// resent once, which authenticates with Basic.
    ///
    /// Exactly one retry per call, by construction (a second send, not a recursive call):
    /// a retry that is rejected too throws. A request that carried no cookie — every
    /// Nextcloud request, and a gpodder.net one on a server without session auth — is a
    /// genuine refusal and is never retried.
    private func send(_ request: URLRequest) async throws -> (data: Data, response: URLResponse) {
        var authenticated = request
        applyAuth(to: &authenticated)
        let carriedCookie = sessionCookie
        let first = try await session.data(for: authenticated)

        guard carriedCookie != nil, Self.isAuthRejection(first.1) else {
            try validateResponse(first.1)
            return first
        }

        // Drop the cookie only if it is still the one this request carried: calls on this
        // actor interleave at the await above, and another may already have dropped it and
        // logged in again, in which case the newer session is not this request's to discard.
        if sessionCookie == carriedCookie {
            sessionCookie = nil
            isSessionReady = false
        }
        logger.warning("gpodder.net session rejected — retrying once with Basic auth")

        var retry = request
        applyAuth(to: &retry)
        // Clearing `sessionCookie` is not enough on its own: the default session is
        // `URLSession.shared`, whose cookie jar stored the rejected `sessionid` from
        // login.json and re-attaches it to every request to the host while
        // `httpShouldHandleCookies` is true. The retry must carry Basic alone.
        retry.httpShouldHandleCookies = false
        let second = try await session.data(for: retry)
        try validateResponse(second.1)
        return second
    }
    
    private static func isAuthRejection(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 401 || http.statusCode == 403
    }
    
    /// Apply session cookie if available, otherwise Basic auth.
    private func applyAuth(to request: inout URLRequest) {
        if let cookie = sessionCookie {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        } else {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }
    }
    
    private func validateResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw GPodderError.invalidResponse }
        switch http.statusCode {
        case 200...299: return
        case 401, 403: throw GPodderError.unauthorized
        case 500...599: throw GPodderError.serverError(http.statusCode)
        default: throw GPodderError.httpError(http.statusCode)
        }
    }
    
    // MARK: - update_urls Parsing
    
    /// Parse `update_urls` from a gPodder API response.
    /// The response may contain `{"update_urls": [["old_url", "new_url"], ...]}` indicating server-side URL rewrites.
    private func parseUpdateUrls(from data: Data) -> [URLRewrite] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let updates = json["update_urls"] as? [[String]] else {
            return []
        }
        return updates.compactMap { pair in
            guard pair.count == 2 else { return nil }
            logger.info("Server rewrote URL: \(pair[0]) → \(pair[1])")
            return URLRewrite(oldUrl: pair[0], newUrl: pair[1])
        }
    }
}

// MARK: - SyncClient Conformance

extension GPodderClient: SyncClient {
    
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }
    
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] {
        try await updateSubscriptions(deviceId: deviceId, add: add, remove: remove)
    }
    
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        try await getSubscriptionChanges(deviceId: deviceId, since: since)
    }
    
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        // Guard: gPodder does not support queue sync
        logger.debug("syncQueue called on GPodderClient — gPodder does not support queue sync, ignoring.")
        return QueueSyncResult(items: [], droppedItems: [])
    }
    
    func getQueue() async throws -> [QueueSyncItem] {
        // Guard: gPodder does not support queue sync
        logger.debug("getQueue called on GPodderClient — gPodder does not support queue sync, returning empty.")
        return []
    }
}

// MARK: - URL Rewrite

/// Represents a feed URL rewrite from the server's `update_urls` response.
struct URLRewrite: Equatable {
    let oldUrl: String
    let newUrl: String
}

// MARK: - Errors

enum GPodderError: LocalizedError, Equatable {
    case invalidURL
    case invalidResponse
    case unauthorized
    case serverError(Int)
    case httpError(Int)
    
    var errorDescription: String? {
        switch self {
        case .invalidURL: return SyncErrorCopy.invalidServerURL
        case .invalidResponse: return SyncErrorCopy.invalidResponse
        case .unauthorized: return NetworkErrorCopy.gpodderInvalidCredentials
        case .serverError(let code): return SyncErrorCopy.serverError(String(code))
        case .httpError(let code): return SyncErrorCopy.requestFailed(String(code))
        }
    }
}
