/// GPodder.net API & Auth Tests
import XCTest
@testable import YourPods

// MARK: - From GPodderNetAPITests.swift

/// Tests for Bug 2: gpodder.net returns 403 because GPodderClient uses Nextcloud paths.
///
/// Verifies that:
///   - GPodderClient with `.gpodderNet` flavor constructs v2 API paths
///   - GPodderClient with `.nextcloud` flavor still uses NC paths (regression safety)
///   - ProfileType has a `.gpodderNet` case
///   - Response parsing works for gpodder.net format
final class GPodderNetAPITests: XCTestCase {

    // MARK: - ProfileType

    /// ProfileType must include `.gpodderNet` as a distinct case from `.gpodder`.
    func test_profileType_hasGpodderNetCase() {
        let type = ProfileType.gpodderNet
        XCTAssertEqual(type.rawValue, "gpodderNet",
                       "ProfileType.gpodderNet should have rawValue 'gpodderNet'")
        XCTAssertNotEqual(type, ProfileType.gpodder,
                          ".gpodderNet must be distinct from .gpodder")
    }

    /// ProfileType.gpodderNet should survive Codable round-trip.
    func test_profileType_gpodderNet_codableRoundTrip() throws {
        let profile = ServerProfile(
            name: "gpodder.net Account",
            baseUrl: "https://gpodder.net",
            username: "testuser",
            deviceId: "yourpods-ios",
            profileType: .gpodderNet
        )
        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(ServerProfile.self, from: data)
        XCTAssertEqual(decoded.profileType, .gpodderNet,
                       ".gpodderNet must survive encode/decode round-trip")
    }

    // MARK: - GPodderClient URL Construction

    /// gpodder.net flavor must use `/api/2/subscriptions/{user}/{device}.json`
    /// for subscription pull, NOT the Nextcloud path.
    func test_gpodderNetFlavor_usesV2SubscriptionPaths() async throws {
        let recorder = RequestRecorder.install()
        defer { RequestRecorder.uninstall() }
        
        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .gpodderNet,
            session: recorder.session
        )

        // Attempt to pull subscriptions — will fail but we check the URL
        do {
            _ = try await client.getSubscriptionChanges(deviceId: "yourpods-ios", since: 100)
        } catch {
            // Expected — no real server
        }

        // Verify the URL used v2 path format (may have auth requests before it)
        let matchingUrl = recorder.allRequestedURLs.first(where: {
            $0.contains("/api/2/subscriptions/testuser/yourpods-ios.json")
        })
        XCTAssertNotNil(matchingUrl,
                       "gpodder.net flavor must use /api/2/subscriptions/{user}/{device}.json. All URLs: \(recorder.allRequestedURLs)")
        XCTAssertFalse(matchingUrl!.contains("/index.php/apps/gpoddersync"),
                       "gpodder.net flavor must NOT use Nextcloud paths")
    }

    /// gpodder.net flavor must use `/api/2/episodes/{user}.json`
    /// for episode action pull, NOT the Nextcloud path.
    func test_gpodderNetFlavor_usesV2EpisodeActionPaths() async throws {
        let recorder = RequestRecorder.install()
        defer { RequestRecorder.uninstall() }
        
        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .gpodderNet,
            session: recorder.session
        )

        do {
            _ = try await client.getEpisodeActions(since: 100)
        } catch {
            // Expected
        }

        let matchingUrl = recorder.allRequestedURLs.first(where: {
            $0.contains("/api/2/episodes/testuser.json")
        })
        XCTAssertNotNil(matchingUrl,
                       "gpodder.net flavor must use /api/2/episodes/{user}.json. All URLs: \(recorder.allRequestedURLs)")
    }

    /// Nextcloud flavor must still use the existing paths — regression safety net.
    func test_nextcloudFlavor_usesNCPaths_unchanged() async throws {
        let recorder = RequestRecorder.install()
        defer { RequestRecorder.uninstall() }
        
        let client = GPodderClient(
            baseUrl: "https://cloud.example.com",
            username: "admin",
            password: "pass",
            deviceId: "yourpods-ios",
            flavor: .nextcloud,
            session: recorder.session
        )

        do {
            _ = try await client.getSubscriptionChanges(deviceId: "yourpods-ios", since: 0)
        } catch {
            // Expected
        }

        let matchingUrl = recorder.allRequestedURLs.first(where: {
            $0.contains("/index.php/apps/gpoddersync/subscriptions")
        })
        XCTAssertNotNil(matchingUrl,
                       "Nextcloud flavor must still use NC paths. All URLs: \(recorder.allRequestedURLs)")
    }

    /// gpodder.net subscription push should use POST with add/remove delta body
    /// to `/api/2/subscriptions/{user}/{device}.json`.
    func test_gpodderNetFlavor_subscriptionPush_usesV2Path() async throws {
        let recorder = RequestRecorder.install()
        defer { RequestRecorder.uninstall() }
        
        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .gpodderNet,
            session: recorder.session
        )

        do {
            _ = try await client.updateSubscriptions(
                deviceId: "yourpods-ios",
                add: ["https://example.com/feed.rss"],
                remove: []
            )
        } catch {
            // Expected
        }

        let matchingUrl = recorder.allRequestedURLs.first(where: {
            $0.contains("/api/2/subscriptions/testuser/yourpods-ios.json")
        })
        XCTAssertNotNil(matchingUrl,
                       "Subscription push must use v2 path for gpodder.net. All URLs: \(recorder.allRequestedURLs)")
    }

    /// gpodder.net episode action upload should use POST to
    /// `/api/2/episodes/{user}.json`.
    func test_gpodderNetFlavor_episodeActionUpload_usesV2Path() async throws {
        let recorder = RequestRecorder.install()
        defer { RequestRecorder.uninstall() }
        
        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .gpodderNet,
            session: recorder.session
        )

        let action = EpisodeAction(
            podcast: "https://example.com/feed",
            episode: "https://example.com/ep1.mp3",
            guid: "ep-1",
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 120,
            started: 0,
            total: 3600,
            device: "yourpods-ios"
        )

        do {
            _ = try await client.uploadEpisodeActions([action])
        } catch {
            // Expected
        }

        let matchingUrl = recorder.allRequestedURLs.first(where: {
            $0.contains("/api/2/episodes/testuser.json")
        })
        XCTAssertNotNil(matchingUrl,
                       "Episode action upload must use v2 path for gpodder.net. All URLs: \(recorder.allRequestedURLs)")
    }
}

// MARK: - RequestRecorder

/// Thread-safe request URL recorder using URLProtocol.
/// Captures all requested URLs for assertion.
final class RequestRecorder {
    /// All URLs that were requested through this recorder's session.
    private(set) var allRequestedURLs: [String] = []
    let session: URLSession
    
    private init(session: URLSession) {
        self.session = session
    }
    
    /// Install the recorder and return the instance. Caller must call `uninstall()` when done.
    static func install() -> RequestRecorder {
        RecordingProtocol.recorder = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingProtocol.self]
        let session = URLSession(configuration: config)
        let recorder = RequestRecorder(session: session)
        RecordingProtocol.recorder = recorder
        return recorder
    }
    
    /// Remove the recorder reference.
    static func uninstall() {
        RecordingProtocol.recorder = nil
    }
    
    fileprivate func record(_ url: String) {
        allRequestedURLs.append(url)
    }
}

/// URLProtocol that captures request URLs and returns mock 200 responses.
/// Returns appropriate mock responses to allow ensureAuthenticated() to complete.
final class RecordingProtocol: URLProtocol {
    /// Shared recorder instance — set before creating the URLSession.
    nonisolated(unsafe) static var recorder: RequestRecorder?
    
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    
    override func startLoading() {
        if let url = request.url?.absoluteString {
            Self.recorder?.record(url)
        }
        
        let urlString = request.url?.absoluteString ?? ""
        let method = request.httpMethod ?? "GET"
        
        // Return appropriate mock responses
        let (data, statusCode, headers) = Self.mockResponse(for: urlString, method: method)
        
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    
    override func stopLoading() {}
    
    private static func mockResponse(for url: String, method: String) -> (Data, Int, [String: String]?) {
        // Login — return 200 with session cookie
        if url.contains("/auth/") && url.contains("/login.json") {
            return (Data("{}".utf8), 200, ["Set-Cookie": "sessionid=mock; Path=/"])
        }
        // Device registration — return 200
        if url.contains("/devices/") && method == "POST" {
            return (Data("".utf8), 200, nil)
        }
        // Subscriptions
        if url.contains("/subscriptions/") && method == "GET" {
            return (Data(#"{"add":[],"remove":[],"timestamp":0}"#.utf8), 200, nil)
        }
        if url.contains("/subscriptions/") && method == "POST" {
            return (Data(#"{"timestamp":1234,"update_urls":[]}"#.utf8), 200, nil)
        }
        // Episode actions
        if url.contains("/episodes/") && method == "GET" {
            return (Data(#"{"actions":[],"timestamp":0}"#.utf8), 200, nil)
        }
        if url.contains("/episodes/") && method == "POST" {
            return (Data(#"{"timestamp":1234,"update_urls":[]}"#.utf8), 200, nil)
        }
        // Nextcloud
        if url.contains("/gpoddersync/subscriptions") {
            return (Data(#"{"add":[],"remove":[],"timestamp":0}"#.utf8), 200, nil)
        }
        if url.contains("/gpoddersync/episode_action") && method == "GET" {
            return (Data("[]".utf8), 200, nil)
        }
        if url.contains("/gpoddersync/") {
            return (Data(#"{"timestamp":1234,"update_urls":[]}"#.utf8), 200, nil)
        }
        // Default
        return (Data("{}".utf8), 200, nil)
    }
}

// MARK: - From GPodderNetAuthBugTests.swift

/// Regression tests for gpodder.net authentication and connection bugs.
///
/// Bug report: Users with gpodder.net accounts receive 404 errors during sign-in.
///
/// Root causes identified and fixed:
///   1. `login()` was never called — gpodder.net session auth was not established
///   2. Device was never registered — gpodder.net returns 404 for unknown deviceId
///   3. Username/deviceId were not URL-encoded — special chars broke URL construction
///   4. `ensureAuthenticated()` now runs login + device registration once per session
final class GPodderNetAuthBugTests: XCTestCase {

    // MARK: - Bug 1: ensureAuthenticated calls login() for gpodder.net

    /// gpodder.net flavor must call login() via ensureAuthenticated() before
    /// the first API request. Without this, session auth is never established.
    func test_gpodderNetFlavor_callsLoginBeforeFirstRequest() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }

        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .gpodderNet,
            session: recorder.session
        )

        // Attempt a subscription pull — should trigger ensureAuthenticated first
        do {
            _ = try await client.getSubscriptionChanges(deviceId: "yourpods-ios", since: 0)
        } catch {
            // Expected — mock server returns minimal responses
        }

        // Verify login was attempted BEFORE the subscription request
        let urls = recorder.requestedURLs
        XCTAssertGreaterThanOrEqual(urls.count, 2,
            "Should have made at least 2 requests (login + device reg or subscription). Got \(urls.count): \(urls)")
        XCTAssertTrue(urls[0].contains("/api/2/auth/testuser/login.json"),
            "First request must be the login endpoint, got: \(urls[0])")
    }

    /// Nextcloud flavor must NOT call login() — it doesn't support session auth.
    func test_nextcloudFlavor_doesNotCallLogin() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }

        let client = GPodderClient(
            baseUrl: "https://cloud.example.com",
            username: "admin",
            password: "pass",
            deviceId: "yourpods-ios",
            flavor: .nextcloud,
            session: recorder.session
        )

        do {
            _ = try await client.getSubscriptionChanges(deviceId: "yourpods-ios", since: 0)
        } catch {
            // Expected
        }

        // Verify no login attempt was made
        let urls = recorder.requestedURLs
        XCTAssertFalse(urls.contains(where: { $0.contains("/login.json") }),
            "Nextcloud flavor must NOT attempt session auth login. Requests: \(urls)")
    }

    /// After ensureAuthenticated completes, login should NOT be called again
    /// on subsequent API calls (idempotent).
    func test_gpodderNetFlavor_loginCalledOnlyOnce() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }

        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .gpodderNet,
            session: recorder.session
        )

        // Make two API calls
        do {
            _ = try await client.getSubscriptionChanges(deviceId: "yourpods-ios", since: 0)
        } catch {}
        do {
            _ = try await client.getEpisodeActions(since: 0)
        } catch {}

        // Login should only be called once (not before every request)
        let loginUrls = recorder.requestedURLs.filter { $0.contains("/login.json") }
        XCTAssertEqual(loginUrls.count, 1,
            "Login should be called exactly once, not before every request. Got \(loginUrls.count)")
    }

    // MARK: - Bug 2: Device not registered

    /// gpodder.net flavor must attempt device registration during
    /// ensureAuthenticated() so that subscription endpoints don't 404.
    func test_gpodderNetFlavor_registersDeviceDuringAuth() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }

        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .gpodderNet,
            session: recorder.session
        )

        // Trigger auth flow
        do {
            _ = try await client.getSubscriptionChanges(deviceId: "yourpods-ios", since: 0)
        } catch {}

        // Verify device registration was attempted
        let urls = recorder.requestedURLs
        let deviceRegUrl = urls.first(where: {
            $0.contains("/api/2/devices/testuser/yourpods-ios.json")
        })
        XCTAssertNotNil(deviceRegUrl,
            "gpodder.net flavor must register the device during auth setup. Requests: \(urls)")
    }

    /// The request order must be: login → device registration → actual API call.
    func test_gpodderNetFlavor_correctRequestOrder() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }

        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .gpodderNet,
            session: recorder.session
        )

        do {
            _ = try await client.getSubscriptionChanges(deviceId: "yourpods-ios", since: 0)
        } catch {}

        let urls = recorder.requestedURLs
        XCTAssertGreaterThanOrEqual(urls.count, 3,
            "Expected at least 3 requests: login, device reg, subscription pull. Got \(urls.count): \(urls)")

        // 1. Login
        XCTAssertTrue(urls[0].contains("/auth/testuser/login.json"),
            "Request #1 must be login. Got: \(urls[0])")
        // 2. Device registration
        XCTAssertTrue(urls[1].contains("/devices/testuser/yourpods-ios.json"),
            "Request #2 must be device registration. Got: \(urls[1])")
        // 3. Actual subscription request
        XCTAssertTrue(urls[2].contains("/subscriptions/testuser/yourpods-ios.json"),
            "Request #3 must be subscription pull. Got: \(urls[2])")
    }

    /// Nextcloud flavor must NOT attempt device registration.
    func test_nextcloudFlavor_doesNotRegisterDevice() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }

        let client = GPodderClient(
            baseUrl: "https://cloud.example.com",
            username: "admin",
            password: "pass",
            deviceId: "yourpods-ios",
            flavor: .nextcloud,
            session: recorder.session
        )

        do {
            _ = try await client.getSubscriptionChanges(deviceId: "yourpods-ios", since: 0)
        } catch {}

        let urls = recorder.requestedURLs
        XCTAssertFalse(urls.contains(where: { $0.contains("/devices/") }),
            "Nextcloud flavor must NOT attempt device registration. Requests: \(urls)")
    }

    // MARK: - Bug 3: URL encoding

    /// Username with special characters must be properly URL-encoded in the path.
    func test_gpodderNetFlavor_urlEncodesUsernameInPath() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }

        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "user with spaces",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .gpodderNet,
            session: recorder.session
        )

        do {
            _ = try await client.getSubscriptionChanges(deviceId: "mydevice", since: 0)
        } catch {}

        // Check that ALL URLs with the username have encoded spaces
        let urlsWithUsername = recorder.requestedURLs.filter {
            $0.contains("user") && !$0.contains("User-Agent")
        }
        for url in urlsWithUsername {
            XCTAssertFalse(url.contains("user with spaces"),
                "URL must not contain unencoded spaces in username: \(url)")
            XCTAssertTrue(url.contains("user%20with%20spaces"),
                "Username must be percent-encoded in path: \(url)")
        }
    }

    /// DeviceId with special characters must be URL-encoded.
    func test_gpodderNetFlavor_urlEncodesDeviceIdInPath() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }

        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .gpodderNet,
            session: recorder.session
        )

        do {
            _ = try await client.getSubscriptionChanges(deviceId: "my iPhone", since: 0)
        } catch {}

        let subscriptionUrls = recorder.requestedURLs.filter { $0.contains("/subscriptions/") }
        XCTAssertFalse(subscriptionUrls.isEmpty, "Should have made a subscription request")
        for url in subscriptionUrls {
            XCTAssertFalse(url.contains("my iPhone"),
                "DeviceId must not contain unencoded spaces: \(url)")
            XCTAssertTrue(url.contains("my%20iPhone"),
                "DeviceId spaces must be percent-encoded in path: \(url)")
        }
    }

    // MARK: - Episode action sync

    /// Episode actions must also trigger ensureAuthenticated for gpodder.net.
    func test_gpodderNetFlavor_ensureAuthBeforeEpisodeActions() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }

        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .gpodderNet,
            session: recorder.session
        )

        do {
            _ = try await client.getEpisodeActions(since: 0)
        } catch {}

        let urls = recorder.requestedURLs
        // First request should be login, not the episode action fetch
        XCTAssertGreaterThanOrEqual(urls.count, 2,
            "Should have login + at least one API call. Got: \(urls)")
        XCTAssertTrue(urls[0].contains("/login.json"),
            "First request must be login for gpodder.net. Got: \(urls[0])")
    }

    /// Episode action upload must also trigger ensureAuthenticated.
    func test_gpodderNetFlavor_ensureAuthBeforeUploadEpisodeActions() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }

        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .gpodderNet,
            session: recorder.session
        )

        let action = EpisodeAction(
            podcast: "https://example.com/feed.rss",
            episode: "https://example.com/ep1.mp3",
            guid: nil,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 120,
            started: 0,
            total: 600,
            device: "yourpods-ios"
        )

        do {
            _ = try await client.uploadEpisodeActions([action])
        } catch {}

        let urls = recorder.requestedURLs
        XCTAssertTrue(urls[0].contains("/login.json"),
            "First request must be login. Got: \(urls[0])")
    }

    // MARK: - Subscription upload

    /// Subscription upload must also trigger ensureAuthenticated.
    func test_gpodderNetFlavor_ensureAuthBeforeSubscriptionUpload() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }

        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .gpodderNet,
            session: recorder.session
        )

        do {
            _ = try await client.updateSubscriptions(
                deviceId: "yourpods-ios",
                add: ["https://example.com/feed.rss"],
                remove: []
            )
        } catch {}

        let urls = recorder.requestedURLs
        XCTAssertTrue(urls[0].contains("/login.json"),
            "First request must be login. Got: \(urls[0])")
    }

    // MARK: - Bug 3: the registered device is the profile's, not a placeholder

    /// The episode-action endpoints are not device-scoped, so they call
    /// `ensureAuthenticated()` with no device id. When playback pushes an action
    /// before the first subscription sync — which is the ordinary case on launch —
    /// that is the call that performs device registration. It must register the
    /// profile's own device id.
    ///
    /// Table-driven over both no-argument entry points: a fix applied to one of them
    /// only would leave the other reproducing the bug.
    func test_actionPathAuth_registersTheProfileDeviceId_notThePlaceholder() async throws {
        let cases: [(name: String, call: (GPodderClient) async throws -> Void)] = [
            ("uploadEpisodeActions", { client in
                let action = EpisodeAction(
                    podcast: "https://example.com/feed.rss",
                    episode: "https://example.com/ep1.mp3",
                    guid: "ep-1",
                    action: "play",
                    timestamp: Int(Date().timeIntervalSince1970),
                    position: 120,
                    started: 0,
                    total: 3600,
                    device: "my-phone"
                )
                _ = try await client.uploadEpisodeActions([action])
            }),
            ("getEpisodeActionsPage", { client in
                _ = try await client.getEpisodeActionsPage(since: 0)
            }),
        ]

        for testCase in cases {
            let recorder = GPodderRequestRecorder()
            let client = GPodderClient(
                baseUrl: "https://gpodder.net",
                username: "testuser",
                password: "testpass",
                deviceId: "my-phone",
                flavor: .gpodderNet,
                session: recorder.session
            )

            do { try await testCase.call(client) } catch {}
            recorder.tearDown()

            let urls = recorder.requestedURLs
            XCTAssertTrue(
                urls.contains(where: { $0.contains("/api/2/devices/testuser/my-phone.json") }),
                "\(testCase.name): the profile's device id must be the one registered. URLs: \(urls)")
            // Absence matters as much as presence: registering the placeholder *as well*
            // still leaves a phantom device on the account, and latches the wrong id.
            XCTAssertFalse(
                urls.contains(where: { $0.contains(GPodderClient.fallbackDeviceId) }),
                "\(testCase.name): no request may carry the placeholder device id. URLs: \(urls)")
        }
    }

    /// The consequence, and the reason this is not cosmetic: gpodder.net's
    /// subscription endpoints are device-scoped and 404 for a device the server has
    /// never been told about. When an episode-action push registered a placeholder
    /// and latched the session, the profile's own device was never registered, so
    /// every subscription request for the rest of that app session hit an unknown
    /// device.
    func test_subscriptionPullAfterAnActionPush_isPrecededByTheProfileDeviceRegistration() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }

        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "my-phone",
            flavor: .gpodderNet,
            session: recorder.session
        )

        // Playback pushes an action first — this is the call that authenticates.
        do { _ = try await client.getEpisodeActionsPage(since: 0) } catch {}
        // Then the ordinary subscription sync runs.
        do { _ = try await client.getSubscriptionChanges(deviceId: "my-phone", since: 0) } catch {}

        let urls = recorder.requestedURLs
        guard let subscriptionIndex = urls.firstIndex(where: {
            $0.contains("/api/2/subscriptions/testuser/my-phone.json")
        }) else {
            return XCTFail("Expected a device-scoped subscription request. URLs: \(urls)")
        }
        let registrationIndex = urls.firstIndex(where: {
            $0.contains("/api/2/devices/testuser/my-phone.json")
        })
        XCTAssertNotNil(registrationIndex,
            "The device the subscription request is scoped to must be registered. URLs: \(urls)")
        XCTAssertLessThan(registrationIndex ?? Int.max, subscriptionIndex,
            "Registration must happen before the subscription request it unblocks. URLs: \(urls)")
    }

    /// EDGE: a client with no usable device id has only the placeholder left to
    /// register — but must not latch on it. Session auth and device registration were
    /// one latch; splitting them is what lets the first call that names a real device
    /// still register it. This also pins the property that split risks: login still
    /// runs once, not once per registration.
    func test_blankDeviceId_registersThePlaceholder_butDoesNotLatchOnIt() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }

        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "   ",
            flavor: .gpodderNet,
            session: recorder.session
        )

        do { _ = try await client.getEpisodeActionsPage(since: 0) } catch {}
        do { _ = try await client.getSubscriptionChanges(deviceId: "my-phone", since: 0) } catch {}

        let urls = recorder.requestedURLs
        XCTAssertTrue(
            urls.contains(where: { $0.contains("/api/2/devices/testuser/\(GPodderClient.fallbackDeviceId).json") }),
            "With no device id to use, the placeholder is all that is left to register. URLs: \(urls)")
        XCTAssertTrue(
            urls.contains(where: { $0.contains("/api/2/devices/testuser/my-phone.json") }),
            "A placeholder registration must not latch — the named device must still register. URLs: \(urls)")
        XCTAssertEqual(
            urls.filter { $0.contains("/login.json") }.count, 1,
            "Session auth must still run once, not once per registration. URLs: \(urls)")
    }

    /// A device registration that fails transiently must be retried, not latched.
    ///
    /// `registeredDeviceId` is assigned *before* the throwing `registerDevice` call so a
    /// re-entrant call on this actor cannot double-register. That assignment has to be
    /// undone when the call throws — otherwise one timeout or 5xx at launch means the
    /// device is never registered again for the life of the client, and every
    /// device-scoped subscription request 404s for the rest of the session. That is the
    /// symptom this whole fix exists to remove, reached by another door.
    ///
    /// `registerDevice` swallows 404 (Nextcloud has no device endpoint), so the scripted
    /// failure is a 500.
    func test_transientlyFailedDeviceRegistration_isRetriedOnTheNextCall() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }
        GPodderMockProtocol.failNextDeviceRegistrations = 1

        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "my-phone",
            flavor: .gpodderNet,
            session: recorder.session
        )

        // First call: registration fails, and the failure propagates out.
        do {
            _ = try await client.getSubscriptionChanges(deviceId: "my-phone", since: 0)
            XCTFail("A failed device registration must not be swallowed")
        } catch {}

        // Second call: the client must try again rather than assume it is registered.
        do { _ = try await client.getSubscriptionChanges(deviceId: "my-phone", since: 0) } catch {}

        let urls = recorder.requestedURLs
        XCTAssertEqual(
            urls.filter { $0.contains("/api/2/devices/testuser/my-phone.json") }.count, 2,
            "A transiently failed registration must be retried on the next call. URLs: \(urls)")
        XCTAssertTrue(
            urls.contains(where: { $0.contains("/api/2/subscriptions/testuser/my-phone.json") }),
            "…and the device-scoped request it unblocks must then go out. URLs: \(urls)")
        XCTAssertEqual(
            urls.filter { $0.contains("/login.json") }.count, 1,
            "Retrying the registration must not re-run session auth. URLs: \(urls)")
    }

    // MARK: - Bug 4: a rejected session cookie

    private static let basicHeader = "Basic " + Data("testuser:testpass".utf8).base64EncodedString()

    /// A gpodder.net client that has logged in and registered its device, so the next
    /// request it makes carries the session cookie. The recorder is torn down with the test.
    private func makeSignedInClient() async throws -> (client: GPodderClient, recorder: GPodderRequestRecorder) {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }
        let client = GPodderClient(
            baseUrl: "https://gpodder.net",
            username: "testuser",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .gpodderNet,
            session: recorder.session
        )
        try await client.ensureAuthenticated(deviceId: "yourpods-ios")
        XCTAssertEqual(recorder.requests.last?.cookie, "sessionid=mock_session_id",
                       "Precondition: the signed-in client sends the session cookie")
        return (client, recorder)
    }

    private static let sampleAction = EpisodeAction(
        podcast: "https://example.com/feed.rss",
        episode: "https://example.com/ep1.mp3",
        guid: nil,
        action: "play",
        timestamp: 1_700_000_000,
        position: 120,
        started: 0,
        total: 600,
        device: "yourpods-ios"
    )

    /// A session the server no longer honours (expired, or revoked by a password change)
    /// must not fail every call until the app restarts: the request is resent once with
    /// Basic auth and no cookie. Table-driven over the three request shapes the client
    /// sends: a GET, a POST with a dictionary body, and a POST with pre-encoded data.
    func test_request_retriesWithBasicAuthOnce_whenSessionCookieIsRejected() async throws {
        let operations: [(name: String, run: (GPodderClient) async throws -> Void)] = [
            ("GET subscriptions", { client in
                _ = try await client.getSubscriptionChanges(deviceId: "yourpods-ios", since: 0)
            }),
            ("POST subscriptions", { client in
                _ = try await client.updateSubscriptions(
                    deviceId: "yourpods-ios", add: ["https://example.com/feed.rss"], remove: [])
            }),
            ("POST episode actions", { client in
                _ = try await client.uploadEpisodeActions([Self.sampleAction])
            }),
        ]

        // Collected and asserted once after the loop: XCTest here ends a test at the next
        // `await` after a recorded failure, so a per-row assertion would hide the later rows.
        var retriesThatLetTheJarAttachACookie: [String] = []
        for operation in operations {
            let (client, recorder) = try await makeSignedInClient()
            GPodderMockProtocol.rejectCookieRequests = 1
            let before = recorder.requests.count

            try await operation.run(client)

            let sent = Array(recorder.requests.dropFirst(before))
            XCTAssertEqual(sent.count, 2,
                "\(operation.name): a rejected cookie costs exactly one retry. Sent: \(sent)")
            guard sent.count == 2 else { continue }
            XCTAssertEqual(sent[0].cookie, "sessionid=mock_session_id",
                "\(operation.name): the first send carries the session cookie")
            XCTAssertNil(sent[0].authorization,
                "\(operation.name): the first send is cookie-authenticated, not Basic")
            XCTAssertNil(sent[1].cookie,
                "\(operation.name): the retry must not resend the rejected cookie")
            XCTAssertEqual(sent[1].authorization, Self.basicHeader,
                "\(operation.name): the retry authenticates with Basic")
            // The default session is URLSession.shared, whose cookie jar stored the rejected
            // `sessionid` from login.json and re-attaches it to every request to the host
            // unless the request opts out: the retry must not carry it from there either.
            XCTAssertTrue(sent[0].handlesCookies,
                "\(operation.name): only the retry opts out of the cookie jar, not the first send")
            if sent[1].handlesCookies { retriesThatLetTheJarAttachACookie.append(operation.name) }
            XCTAssertEqual(sent[1].url, sent[0].url,
                "\(operation.name): the retry is the same request")
            XCTAssertEqual(GPodderMockProtocol.rejectCookieRequests, 0,
                "\(operation.name): the scripted rejection was consumed by the first send")
        }
        XCTAssertEqual(retriesThatLetTheJarAttachACookie, [],
            "A retry that leaves httpShouldHandleCookies on lets the shared cookie jar re-attach the rejected session")
    }

    /// One retry per call, never a loop: when the Basic retry is rejected too, the call
    /// throws `.unauthorized` with exactly two sends. The server is scripted to reject
    /// far more than two, so a third send would be visible as a third request.
    func test_request_rejectedTwice_throwsUnauthorized_afterOneRetry() async throws {
        let (client, recorder) = try await makeSignedInClient()
        GPodderMockProtocol.rejectCookieRequests = 5
        GPodderMockProtocol.rejectBasicRequests = 5
        let before = recorder.requests.count

        do {
            _ = try await client.getSubscriptionChanges(deviceId: "yourpods-ios", since: 0)
            XCTFail("A session and a Basic retry both rejected must surface as an error")
        } catch {
            XCTAssertEqual(error as? GPodderError, .unauthorized)
        }

        let sent = Array(recorder.requests.dropFirst(before))
        XCTAssertEqual(sent.count, 2,
            "One cookie send and one Basic retry, never a third. Sent: \(sent)")
        XCTAssertEqual(sent.map { $0.cookie != nil }, [true, false],
            "Only the first send carries the cookie. Sent: \(sent)")
    }

    /// The rejected session is dropped, not just bypassed once: the next call logs in
    /// again (with Basic auth, no stale cookie) before it sends anything else.
    func test_aRejectedCookie_isNotSentAgain_andTheNextCallLogsInAgain() async throws {
        let (client, recorder) = try await makeSignedInClient()
        GPodderMockProtocol.rejectCookieRequests = 1
        _ = try await client.getSubscriptionChanges(deviceId: "yourpods-ios", since: 0)
        let before = recorder.requests.count

        _ = try await client.getSubscriptionChanges(deviceId: "yourpods-ios", since: 0)

        let sent = Array(recorder.requests.dropFirst(before))
        XCTAssertEqual(sent.count, 2,
            "The next call re-runs login.json, then makes its request. Sent: \(sent)")
        guard sent.count == 2 else { return }
        XCTAssertTrue(sent[0].url.contains("/api/2/auth/testuser/login.json"),
            "The next call must log in again first. Sent: \(sent)")
        XCTAssertNil(sent[0].cookie, "The login must not send the rejected cookie")
        XCTAssertEqual(sent[0].authorization, Self.basicHeader, "The login authenticates with Basic")
        XCTAssertTrue(sent[0].handlesCookies, "The login keeps the cookie jar: it is what stores the new session")
        XCTAssertTrue(sent[1].url.contains("/api/2/subscriptions/testuser/yourpods-ios.json"))
        XCTAssertEqual(sent[1].cookie, "sessionid=mock_session_id",
            "…and the request after it carries the fresh session")
        XCTAssertNil(sent[1].authorization)
    }

    /// Nextcloud never holds a session cookie, so its 401 is a real refusal: it is not
    /// retried, and the error surfaces after the one request.
    func test_nextcloud_401_isNotRetried() async throws {
        let recorder = GPodderRequestRecorder()
        addTeardownBlock { recorder.tearDown() }
        let client = GPodderClient(
            baseUrl: "https://cloud.example.com",
            username: "testuser",
            password: "testpass",
            deviceId: "yourpods-ios",
            flavor: .nextcloud,
            session: recorder.session
        )
        GPodderMockProtocol.rejectBasicRequests = 5

        do {
            _ = try await client.getSubscriptionChanges(deviceId: "yourpods-ios", since: 0)
            XCTFail("A refused Nextcloud request must surface as an error")
        } catch {
            XCTAssertEqual(error as? GPodderError, .unauthorized)
        }

        XCTAssertEqual(recorder.requests.count, 1,
            "A request that carried no cookie is never retried. Sent: \(recorder.requests)")
        XCTAssertEqual(recorder.requests.first?.authorization, Self.basicHeader)
        XCTAssertNil(recorder.requests.first?.cookie)
    }
}

// MARK: - GPodderRequestRecorder

/// URLProtocol-based recorder that captures ALL requested URLs in order.
/// Returns valid mock responses so ensureAuthenticated() can progress through
/// login → device registration → actual API call.
final class GPodderRequestRecorder: @unchecked Sendable {
    /// One request as the server saw it: its URL, the two headers that carry the client's auth,
    /// and whether URLSession was allowed to add cookies from its jar (`httpShouldHandleCookies`).
    struct Request {
        let url: String
        let cookie: String?
        let authorization: String?
        let handlesCookies: Bool
    }

    private(set) var requests: [Request] = []
    var requestedURLs: [String] { requests.map(\.url) }
    let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GPodderMockProtocol.self]
        self.session = URLSession(configuration: config)
        GPodderMockProtocol.recorder = self
        GPodderMockProtocol.failNextDeviceRegistrations = 0
        GPodderMockProtocol.rejectCookieRequests = 0
        GPodderMockProtocol.rejectBasicRequests = 0
    }

    /// Call after each test to safely clean up.
    func tearDown() {
        session.invalidateAndCancel()
        GPodderMockProtocol.recorder = nil
        GPodderMockProtocol.failNextDeviceRegistrations = 0
        GPodderMockProtocol.rejectCookieRequests = 0
        GPodderMockProtocol.rejectBasicRequests = 0
    }

    fileprivate func record(_ request: URLRequest) {
        requests.append(Request(
            url: request.url?.absoluteString ?? "",
            cookie: request.value(forHTTPHeaderField: "Cookie"),
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            handlesCookies: request.httpShouldHandleCookies))
    }
}

/// URLProtocol that captures request URLs and returns appropriate mock responses
/// based on the endpoint being hit.
final class GPodderMockProtocol: URLProtocol {
    // Use nonisolated(unsafe) to silence concurrency warnings — test-only code,
    // each test has its own URLSession configuration, no actual races.
    nonisolated(unsafe) static var recorder: GPodderRequestRecorder?

    /// Number of upcoming device-registration POSTs to answer with a 500.
    /// Decremented as they are consumed. Reset by `GPodderRequestRecorder`'s
    /// `init` and `tearDown`, so it cannot leak between tests.
    nonisolated(unsafe) static var failNextDeviceRegistrations = 0

    /// Number of upcoming requests that carry a `Cookie` header to answer with a 401 —
    /// an expired or revoked gpodder.net session. Decremented as they are consumed;
    /// reset like `failNextDeviceRegistrations`.
    nonisolated(unsafe) static var rejectCookieRequests = 0

    /// Number of upcoming requests that carry NO `Cookie` header (login excepted) to
    /// answer with a 401: a Basic-auth request the server refuses. Decremented as they
    /// are consumed; reset like `failNextDeviceRegistrations`.
    nonisolated(unsafe) static var rejectBasicRequests = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let urlString = request.url?.absoluteString ?? ""
        Self.recorder?.record(request)

        // A scripted rejection answers before the endpoint's own mock runs, so it cannot
        // consume a `failNextDeviceRegistrations` count meant for a request that was never served.
        let carriesCookie = request.value(forHTTPHeaderField: "Cookie") != nil
        let method = request.httpMethod ?? "GET"
        let (data, statusCode): (Data, Int) = {
            if carriesCookie, Self.rejectCookieRequests > 0 {
                Self.rejectCookieRequests -= 1
                return (Data(), 401)
            }
            if !carriesCookie, !urlString.contains("/login.json"), Self.rejectBasicRequests > 0 {
                Self.rejectBasicRequests -= 1
                return (Data(), 401)
            }
            // Return appropriate mock responses based on the endpoint
            return Self.mockResponse(for: urlString, method: method)
        }()

        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: urlString.contains("/login.json")
                ? ["Set-Cookie": "sessionid=mock_session_id; Path=/"]
                : nil
        )!

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// Generate appropriate mock responses for each gpodder.net endpoint.
    private static func mockResponse(for url: String, method: String) -> (Data, Int) {
        // Login endpoint — return 200 with session cookie
        if url.contains("/auth/") && url.contains("/login.json") {
            return (Data("{}".utf8), 200)
        }

        // Device registration — 200, unless a test has scripted a transient failure.
        // 500 (not 404): registerDevice deliberately swallows 404 for Nextcloud.
        if url.contains("/devices/") && method == "POST" {
            if failNextDeviceRegistrations > 0 {
                failNextDeviceRegistrations -= 1
                return (Data("".utf8), 500)
            }
            return (Data("".utf8), 200)
        }

        // Device list — return empty array
        if url.contains("/devices/") && method == "GET" {
            return (Data("[]".utf8), 200)
        }

        // Subscription changes — return empty delta
        if url.contains("/subscriptions/") && method == "GET" {
            let json = #"{"add":[],"remove":[],"timestamp":0}"#
            return (Data(json.utf8), 200)
        }

        // Subscription upload — return timestamp + empty update_urls
        if url.contains("/subscriptions/") && method == "POST" {
            let json = #"{"timestamp":1234,"update_urls":[]}"#
            return (Data(json.utf8), 200)
        }

        // Episode actions GET — return empty actions
        if url.contains("/episodes/") && method == "GET" {
            let json = #"{"actions":[],"timestamp":0}"#
            return (Data(json.utf8), 200)
        }

        // Episode actions POST — return timestamp
        if url.contains("/episodes/") && method == "POST" {
            let json = #"{"timestamp":1234,"update_urls":[]}"#
            return (Data(json.utf8), 200)
        }

        // Nextcloud endpoints
        if url.contains("/gpoddersync/subscriptions") {
            let json = #"{"add":[],"remove":[],"timestamp":0}"#
            return (Data(json.utf8), 200)
        }
        if url.contains("/gpoddersync/episode_action") && method == "GET" {
            return (Data("[]".utf8), 200)
        }
        if url.contains("/gpoddersync/subscription_change") {
            let json = #"{"timestamp":1234,"update_urls":[]}"#
            return (Data(json.utf8), 200)
        }
        if url.contains("/gpoddersync/episode_action/create") {
            let json = #"{"timestamp":1234,"update_urls":[]}"#
            return (Data(json.utf8), 200)
        }

        // Default — 200 with empty body
        return (Data("{}".utf8), 200)
    }
}
